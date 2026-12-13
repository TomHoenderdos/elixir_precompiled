# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Trust do
  @moduledoc false
  # The trust chain's top: a root document shipped with this library names the
  # intermediate keys that sign the signing key list (Trust.SigningKeys); the
  # list names the keys allowed to sign batches; a batch names every manifest
  # by hash. Each travels in an envelope signed over the prefix of its kind
  # (Trust.Envelope); an unprefixed signature never counts. Roots are read
  # only in the tiered shape. Sequence numbers only go up.
  #
  # Every entry point here parses attacker-reachable input (a shipped file, a
  # cached file, or whatever a server hands back), so every helper is written
  # to return an error tuple instead of raising, and the public functions that
  # touch the network or disk also carry a function-level `rescue` as a second
  # line of defense. A raise caught there is reported as this library
  # crashing (`"trust check crashed: "`), never as the input being refused.
  #
  # A batch read from a bundle (`bundle: true`) is bounded by its own expiry
  # instead of the 24 h staleness rule. A bundle's `offline.json`
  # (`verify_offline/3`) has no expiry at all, and on that path the root's
  # expiry is not checked either (`offline: true`).

  alias Precompiled.Output
  alias Precompiled.Trust.{Envelope, SigningKeys}

  # The refusals a wrong clock explains, each built from its prefix here so
  # clock_refusal?/1 cannot drift from the text.
  @root_expired "expired at "
  @clock_before "clock is before "
  @issued_ahead "clock: batch issued at "
  @root_issued_ahead "clock: root issued at "
  @stale "batch stale: issued "
  @batch_expired "batch expired at "
  @list_issued_ahead "clock: signing key list issued at "
  @list_expired "signing key list expired at "
  @list_too_far "signing key list expires too far ahead ("

  # A batch or offline document signed before the single manifest format.
  @retired_batch "batch is from a portal before the single manifest format"
  @retired_offline "offline document is from a signer before the single manifest format"

  # The most roots/{N}.json one update_root/4 fetches.
  @max_walk 64

  @doc false
  # True for a refusal the clock explains: an expired batch, root or signing
  # key list, a batch, root or list issued in the future, a list that expires
  # too far ahead, a batch issued more than 24 h ago, a clock before this
  # library's build. A device whose clock is not NTP-synchronized names
  # the clock for these.
  @spec clock_refusal?(String.t()) :: boolean()
  def clock_refusal?(why) when is_binary(why) do
    String.starts_with?(why, [
      @clock_before,
      @issued_ahead,
      @root_issued_ahead,
      @stale,
      @batch_expired,
      @list_issued_ahead,
      @list_expired,
      @list_too_far
    ]) or
      String.starts_with?(why, "cached root " <> @root_expired) or
      (String.starts_with?(why, "root document at ") and
         String.contains?(why, " " <> @root_expired))
  end

  def clock_refusal?(_why), do: false

  @type root :: map()

  @max_root_bytes 65_536
  @max_root_keys 32

  @doc """
  The keys and threshold for a role, or `{%{}, nil}` when `root` doesn't name
  that role with a usable shape: a positive integer threshold and a proper
  list of string keyids. Keys of both types (`Precompiled.Trust.Envelope`);
  a key that is not listed or not well-formed is left out. Total: never
  raises, whatever `root` is.
  """
  @spec root_keys(root(), String.t()) :: {%{String.t() => Envelope.key()}, pos_integer() | nil}
  def root_keys(root, role) when is_map(root) do
    case root["roles"] do
      %{^role => %{"keyids" => ids, "threshold" => t}} when is_integer(t) and t > 0 ->
        if strings?(ids), do: {Envelope.resolve(root["keys"], ids), t}, else: {%{}, nil}

      _ ->
        {%{}, nil}
    end
  end

  def root_keys(_root, _role), do: {%{}, nil}

  defp strings?([]), do: true
  defp strings?([id | rest]) when is_binary(id), do: strings?(rest)
  defp strings?(_), do: false

  # Prefixed signatures only: an unprefixed entry never verifies here.
  defp verify_root(env, keys, t) when is_integer(t),
    do: Envelope.verify(env, Envelope.prefix(:root), keys, t)

  defp verify_root(_env, _keys, _t), do: {:error, :below_threshold}

  # The tiered shape: an intermediate role and no batch role. A root of the
  # legacy shape (a batch role, no intermediate role) or of neither is never
  # read, as the shipped anchor or as a step: legacy roots are signed by the
  # unprefixed rule, which this client never counts.
  defp tiered?(%{"roles" => roles}) when is_map(roles),
    do: Map.has_key?(roles, "intermediate") and not Map.has_key?(roles, "batch")

  defp tiered?(_root), do: false

  defp root_limits?(root) do
    keys = if is_map(root["keys"]), do: map_size(root["keys"]), else: 0
    keys <= @max_root_keys and min_ok?(root)
  end

  defp min_ok?(%{"min_signing_keys_version" => n}), do: is_integer(n) and n >= 0
  defp min_ok?(_root), do: true

  # A map decoded from JSON always encodes; anything else counts as too large.
  defp encoded_size(env) do
    IO.iodata_length(:json.encode(env))
  rescue
    _ -> @max_root_bytes + 1
  end

  @doc false
  # The highest min_signing_keys_version of the shipped root and every root
  # adopted after it: a later root may raise it, and nothing lowers it here.
  @spec min_signing_keys_version(map()) :: non_neg_integer()
  def min_signing_keys_version(config) do
    shipped = shipped_root(config)
    {_root, adopted} = fold_chain(shipped, read_chain(state_dir(config, shipped)))

    [shipped | Enum.flat_map(adopted, &payload_root/1)]
    |> Enum.map(&min_version/1)
    |> Enum.max()
  end

  defp payload_root(env) do
    with {:ok, p} <- Envelope.decode_payload(env),
         {:ok, %{} = r} <- safe_decode(p),
         do: [r],
         else: (_ -> [])
  end

  defp min_version(%{"min_signing_keys_version" => n}) when is_integer(n) and n >= 0, do: n
  defp min_version(_root), do: 0

  @doc """
  Where the batch sequence and adopted roots live for this source: under
  `config.home`, named by the source URL and the smallest keyid of the
  shipped root's root role, so two sources (or two trust anchors) never
  share replay state.
  Always keyed by the SHIPPED root, so a rotation keeps the same dir.
  `config[:state_key]`, when set, names it instead of the source URL: the
  sources that share one key (a device's network source and its bundles)
  share one sequence floor.
  """
  @spec state_dir(map(), root()) :: Path.t()
  def state_dir(config, shipped_root) do
    key = Map.get(config, :state_key) || config.source
    hash = sha256_hex(key <> "|" <> smallest_root_keyid(shipped_root))
    Path.join(config.home, binary_part(hash, 0, 16))
  end

  # The smallest keyid of the root role: list order is not part of what a
  # root means, so it must not move the state dir. A one-key root gives the
  # same name as the first-keyid rule before it.
  defp smallest_root_keyid(%{"roles" => %{"root" => %{"keyids" => ids}}}) when is_list(ids),
    do: ids |> Enum.filter(&is_binary/1) |> Enum.min(fn -> "" end)

  defp smallest_root_keyid(_), do: ""

  # The shipped file was verified by `load_root/1`; here it only names the
  # dir and seeds the chain fold.
  defp shipped_root(config) do
    {:ok, payload} = Envelope.decode_payload(shipped_envelope(config))
    {:ok, root} = safe_decode(payload)
    root
  end

  defp shipped_envelope(config) do
    {:ok, body} = File.read(config.root_path)
    {:ok, env} = safe_decode(body)
    env
  end

  @doc false
  @spec state_dir(map()) :: Path.t()
  def state_dir(config), do: state_dir(config, shipped_root(config))

  defp sha256_hex(bin), do: Base.encode16(:crypto.hash(:sha256, bin), case: :lower)

  @doc """
  The root in use: the shipped root, advanced along the adopted chain in
  `roots.json`. The shipped root must verify under its own root role; each
  chain entry must also verify under the previous root's root role and have
  a higher version, and the first one that fails ends the chain. As in TUF,
  only the root in use (the last one) must be unexpired: an expired
  intermediate root does not end the chain, and a release keeps working
  past its shipped root's expiry once a newer root has been adopted.

  With `offline: true`, for verifying a bundle's `offline.json` and nothing
  else, the root in use is returned even when it has expired: an offline
  document is valid indefinitely, so the clock must not end it. The chain
  and every signature are checked as always.

  The version this ends on can never drop below one `update_root/3` already
  recorded: a stored `root_version` higher than the folded root's version
  means `roots.json` lost the entries that led there (deleted, truncated, or
  rolled back), and that is reported rather than silently accepted.
  """
  @spec load_root(map(), keyword()) :: {:ok, root()} | {:error, String.t()}
  def load_root(config, opts \\ []) do
    with {:ok, shipped} <-
           read_shipped(config.root_path, if(offline?(opts), do: nil, else: now(config))) do
      dir = state_dir(config, shipped)
      {root, adopted} = fold_chain(shipped, read_chain(dir))

      case if(Keyword.get(opts, :regression, true), do: version_regression(dir, root), else: :ok) do
        :ok -> if offline?(opts), do: {:ok, root}, else: expiry_outcome(config, root, adopted)
        error -> error
      end
    end
  rescue
    e -> crashed(Exception.message(e))
  end

  defp expiry_outcome(config, root, adopted) do
    case check_expiry(expires_of(root), now(config)) do
      :ok ->
        {:ok, root}

      :error when adopted == [] ->
        {:error, "root document at #{config.root_path} #{@root_expired}#{expires_of(root)}"}

      :error ->
        {:error, "cached root #{@root_expired}#{expires_of(root)}"}
    end
  end

  defp version_regression(dir, %{"version" => v}) when is_integer(v) do
    path = Path.join(dir, "root_version")
    stored = read_counter(path, "root version")

    if v < stored,
      do:
        {:error,
         "root version #{v} is older than #{stored}, the version this home already adopted " <>
           "(#{path}): the roots in between are missing and could not be fetched again"},
      else: :ok
  end

  defp version_regression(_dir, _root), do: :ok

  # The shipped root's dates are judged like a served root's (root_dates/2):
  # `now` is nil on the offline path, where no clock is read.
  defp read_shipped(path, now) do
    with {:ok, body} <- File.read(path),
         {:ok, env} <- safe_decode(body),
         {:ok, payload} <- self_verify(env),
         {:ok, %{} = root} <- safe_decode(payload) do
      case root_dates(root, now) do
        :ok ->
          {:ok, root}

        {:error, {:ahead, issued}} ->
          {:error, "#{@root_issued_ahead}#{issued} is in the future (root document at #{path})"}

        {:error, :dates} ->
          {:error,
           "root document at #{path} is invalid: no issued time, or a lifetime over 400 days"}
      end
    else
      _ -> {:error, "root document at #{path} is invalid"}
    end
  end

  defp read_chain(dir) do
    with {:ok, body} <- File.read(Path.join(dir, "roots.json")),
         {:ok, envs} when is_list(envs) <- safe_decode(body) do
      envs
    else
      _ -> []
    end
  end

  # {root in use, envelopes adopted on the way there}. As in TUF, a step's
  # expiry does not end the chain: v2 expiring after v3 was adopted must not
  # strand a client on v1. Only the root the fold ends on must be unexpired,
  # which load_root/1 checks.
  # Entries are taken in version order; one that does not chain from the
  # root reached so far is passed over, never an end. A client whose shipped
  # root lies inside a chain another client adopted folds on from it, and an
  # entry planted or forked beside the chain blocks nothing.
  defp fold_chain(shipped, envs) do
    {root, adopted} =
      envs
      |> in_version_order()
      |> Enum.reduce({shipped, []}, fn env, {current, adopted} ->
        case chain_step(env, current, nil) do
          {:ok, next} -> {next, [env | adopted]}
          _refused -> {current, adopted}
        end
      end)

    {root, Enum.reverse(adopted)}
  end

  # Readable versions only, ascending; equal versions keep their order.
  defp in_version_order(envs) do
    envs
    |> Enum.flat_map(fn env ->
      case is_map(env) && claimed_version(env) do
        {:ok, v} -> [{v, env}]
        _ -> []
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  # A root may follow `current` when it verifies under its own root role and
  # under current's, is newer, and its dates hold (root_dates/2). `now` is
  # nil where no clock is read: the fold of roots already adopted, and the
  # offline path.
  # `{:ahead, issued}` when the clock alone refuses it: issued more than
  # 300 s ahead of `now`, and every other rule holds.
  defp chain_step(env, current, now) do
    {keys, t} = root_keys(current, "root")

    with {:ok, payload} <- self_verify(env),
         {:ok, %{} = root} <- safe_decode(payload),
         true <- tiered?(current),
         true <- newer?(root, current),
         {:ok, ^payload, _signers} <- verify_root(env, keys, t) do
      case root_dates(root, now) do
        :ok -> {:ok, root}
        {:error, {:ahead, issued}} -> {:ahead, issued}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  defp offline?(opts), do: Keyword.get(opts, :offline, false) == true

  # A root of the tiered shape, within the limits (32 keys, 65,536 bytes, a
  # well-formed min_signing_keys_version), signed over the root prefix to
  # its own root role's threshold.
  defp self_verify(env) do
    with true <- is_map(env) and encoded_size(env) <= @max_root_bytes,
         {:ok, payload} <- Envelope.decode_payload(env),
         {:ok, %{} = root} <- safe_decode(payload),
         true <- tiered?(root) and root_limits?(root),
         {keys, t} = root_keys(root, "root"),
         {:ok, ^payload, _signers} <- verify_root(env, keys, t) do
      {:ok, payload}
    else
      _ -> {:error, "root signature invalid"}
    end
  end

  defp expires_of(%{"expires" => e}) when is_binary(e), do: e
  defp expires_of(_), do: nil

  # Judged on now/1, the clock batches are judged on, so a clock offset
  # moves root and batch expiry together.
  defp check_expiry(exp, now) when is_binary(exp) do
    case DateTime.from_iso8601(exp) do
      {:ok, dt, _} -> if DateTime.compare(dt, now) == :gt, do: :ok, else: :error
      _ -> :error
    end
  end

  defp check_expiry(_, _now), do: :error

  defp newer?(root, trusted) do
    with %{"version" => rv} when is_integer(rv) <- root,
         %{"version" => tv} when is_integer(tv) <- trusted do
      rv > tv
    else
      _ -> false
    end
  end

  @doc """
  Adopt the source's served root when it chains from `root` (the root in
  use), walking `roots/{v+1}.json` upward first when it claims to be more
  than one version ahead (at most 64 steps). Every step must chain; only
  the root reached last must be unexpired. Adopted roots are added to
  `roots.json`, which keeps every root already on file (a client that
  ships an older root may need it), and the version reached is recorded
  as the floor
  `load_root/1` will not go back below. A gap on the wire is reported in
  one line. Anything else keeps `root`.

  With `offline: true`, for a bundle's `root.json` read to verify its
  `offline.json`, a root that chains is adopted even when it has expired
  (see `load_root/2`), and nothing is walked: a bundle holds only its
  `root.json`. The online path then chains from it to a newer, unexpired
  root before it judges expiry (`Precompiled.Check`).
  """
  @spec update_root(
          map(),
          root(),
          (String.t() -> {:ok, binary()} | {:error, term()}),
          keyword()
        ) :: {:ok, root()}
  def update_root(config, root, fetch, opts \\ []) do
    case fetch.(config.source <> "/root.json") do
      {:ok, body} ->
        # Fetched is checked, adopted or not: the next check is due an
        # interval from now (see root_check_due?/1). That includes a 2xx
        # root.json that does not chain from the root in use. Safe: a batch
        # signed under a root this client has not adopted fails its
        # signature, and Check then fetches the root again regardless.
        # A bundle's root.json is not the online source's: it never stands
        # in for the online check.
        if not offline?(opts) and Map.get(config, :root_check_stamp, true),
          do:
            _ =
              write_atomic(state_dir(config), "root_checked", Integer.to_string(unix_now(config)))

        adopt_served(config, root, body, fetch, opts)

      _ ->
        {:ok, root}
    end
  rescue
    _ -> {:ok, root}
  end

  # The served root, reached from `root` in one step, or, when it claims to
  # be more than one version ahead (a root-key rotation since `root`), by
  # walking `roots/{v+1}.json` upward first. Every step must chain (TUF
  # 5.3); only the root the walk ends on must be unexpired. A bundle
  # (`offline?`) holds only its root.json: no walk, and no clock.
  defp adopt_served(config, root, body, fetch, opts) do
    offline? = offline?(opts)
    on_ahead = Keyword.get(opts, :on_ahead, fn _issued -> :ok end)

    with {:ok, env} when is_map(env) <- safe_decode(body),
         {:ok, served} <- claimed_version(env) do
      {last, steps} =
        if offline?, do: {root, []}, else: walk(config, root, served, fetch, on_ahead)

      {last, steps} = final_step(config, env, last, steps, offline?, on_ahead)
      if not offline?, do: report_gap(served, last, root)
      persist(config, root, last, steps, offline?)
    else
      _ -> {:ok, root}
    end
  end

  # The version a served root claims, read before it is verified: it only
  # plans the walk.
  defp claimed_version(env) do
    with {:ok, payload} <- Envelope.decode_payload(env),
         {:ok, %{"version" => v}} when is_integer(v) <- safe_decode(payload) do
      {:ok, v}
    else
      _ -> :error
    end
  end

  defp walk(config, %{"version" => current} = root, served, fetch, on_ahead)
       when is_integer(current) do
    last_to_try = min(served - 1, current + @max_walk)
    now = now(config)

    Enum.reduce_while((current + 1)..last_to_try//1, {root, []}, fn v, {at, steps} ->
      with {:ok, body} <- fetch.(config.source <> "/roots/#{v}.json"),
           {:ok, env} when is_map(env) <- safe_decode(body),
           {:ok, %{"version" => ^v} = next} <- chain_step(env, at, now) do
        {:cont, {next, steps ++ [env]}}
      else
        {:ahead, issued} ->
          on_ahead.(issued)
          {:halt, {at, steps}}

        _ ->
          {:halt, {at, steps}}
      end
    end)
  end

  defp walk(_config, root, _served, _fetch, _on_ahead), do: {root, []}

  # `on_ahead` hears of a root refused only for the clock: the caller may
  # name the clock when what that root would have authorized then fails.
  defp final_step(config, env, last, steps, offline?, on_ahead) do
    case chain_step(env, last, if(offline?, do: nil, else: now(config))) do
      {:ok, next} ->
        {next, steps ++ [env]}

      {:ahead, issued} ->
        on_ahead.(issued)
        {last, steps}

      :error ->
        {last, steps}
    end
  end

  # The new steps, and every root on file that chained for some client of
  # this home: a newer one that chains from the shipped root, a step or a
  # root already kept; an older one (a client that ships an older root
  # needs it) that verifies under its own root role and that a kept root,
  # or the shipped root, chains from. The shipped envelope is written too
  # when it links such an older root to the newer ones. Anything else on
  # file is dropped. Once each by the whole envelope, in version order.
  defp merge_chain(shipped_env, on_file, steps) do
    [shipped] = root_of(shipped_env)
    steps = Enum.uniq(steps)
    on_file = on_file |> Enum.uniq() |> Kernel.--(steps) |> in_version_order()
    {older, newer} = Enum.split_with(on_file, &(not newer_claim?(&1, shipped)))
    forward = keep_forward(newer, [shipped | Enum.flat_map(steps, &root_of/1)])
    later = forward ++ steps ++ [shipped_env]
    backward = keep_backward(Enum.reverse(older), shipped, later)
    in_version_order(backward ++ link(shipped_env, shipped, backward) ++ forward ++ steps)
  end

  # The shipped envelope, when an older root kept on file leads to it and
  # it is not on file already: without it a client on that older chain
  # cannot fold past a root-key change at the shipped root.
  defp link(shipped_env, shipped, backward) do
    roots = Enum.flat_map(backward, &root_of/1)

    if shipped not in roots and Enum.any?(roots, &chained(shipped_env, &1)),
      do: [shipped_env],
      else: []
  end

  # Ascending: one pass suffices, as a root chains only from a lower version.
  defp keep_forward(envs, anchors) do
    {kept, _anchors} =
      Enum.reduce(envs, {[], anchors}, fn env, {kept, anchors} ->
        case Enum.find_value(anchors, &chained(env, &1)) do
          nil -> {kept, anchors}
          root -> {[env | kept], [root | anchors]}
        end
      end)

    Enum.reverse(kept)
  end

  # Descending from the shipped root's version.
  defp keep_backward(envs, shipped, later) do
    Enum.reduce(envs, {[], later}, fn env, {kept, later} ->
      with [root] <- root_of(env),
           {:ok, _} <- self_verify(env),
           true <- root == shipped or Enum.any?(later, &chained(&1, root)) do
        {[env | kept], [env | later]}
      else
        _ -> {kept, later}
      end
    end)
    |> elem(0)
  end

  defp newer_claim?(env, %{"version" => cv}) when is_integer(cv) do
    match?({:ok, v} when v > cv, claimed_version(env))
  end

  defp newer_claim?(_env, _shipped), do: false

  defp chained(env, from) do
    case chain_step(env, from, nil) do
      {:ok, root} -> root
      _ -> nil
    end
  end

  defp root_of(env) do
    with {:ok, payload} <- Envelope.decode_payload(env),
         {:ok, %{} = root} <- safe_decode(payload) do
      [root]
    else
      _ -> []
    end
  end

  # Roots are contiguous on the wire: a served root more than one version
  # past where the walk stopped means a missing or broken roots/{N}.json,
  # unless the walk stopped at its step limit. That line promises nothing:
  # the steps are adopted only when the root at the limit is unexpired
  # (persist/5).
  defp report_gap(served, %{"version" => v}, %{"version" => from})
       when is_integer(v) and is_integer(from) and served > v + 1 do
    if v == from + @max_walk,
      do:
        Output.warning(
          "precompiled: the source serves root version #{served}; the root walk reached " <>
            "its limit of #{@max_walk} steps at root version #{v}"
        ),
      else:
        Output.warning(
          "precompiled: the source serves root version #{served}, but roots/#{v + 1}.json is " <>
            "missing or does not follow root version #{v}; staying on root version #{v}"
        )
  end

  defp report_gap(_served, _last, _from), do: :ok

  # Every step is adopted, or none: the root the steps end on must be
  # unexpired (the offline path judges no expiry).
  defp persist(_config, root, _last, [], _offline?), do: {:ok, root}

  defp persist(config, root, last, steps, offline?) do
    with :ok <- if(offline?, do: :ok, else: check_expiry(expires_of(last), now(config))),
         dir = state_dir(config),
         chain = merge_chain(shipped_envelope(config), read_chain(dir), steps),
         :ok <- write_atomic(dir, "roots.json", :json.encode(chain)) do
      write_root_version(dir, last["version"])
      {:ok, last}
    else
      _ -> {:ok, root}
    end
  end

  @doc """
  Whether the served root should be fetched this run: never stamped, the
  stamp `:root_check_seconds` (default an hour) old or older, or a stamp in
  the future (a clock set back). A batch that fails to verify fetches the
  root regardless (see `Precompiled.Check`).
  """
  @spec root_check_due?(map()) :: boolean()
  def root_check_due?(config) do
    interval = Map.get(config, :root_check_seconds, 3600)
    now = unix_now(config)

    with {:ok, s} <- File.read(Path.join(state_dir(config), "root_checked")),
         {n, ""} <- Integer.parse(String.trim(s)) do
      n > now or now - n >= interval
    else
      _ -> true
    end
  rescue
    _ -> true
  end

  defp unix_now(config), do: DateTime.to_unix(now(config))

  # Keeps the higher of what was already stored and the newly adopted
  # version, like `write_state/4`. A failure here must not unwind the root
  # this call already adopted and is about to return, so it is only logged.
  defp write_root_version(dir, version) do
    stored = read_counter(Path.join(dir, "root_version"), "root version")

    case write_atomic(dir, "root_version", Integer.to_string(max(stored, version))) do
      :ok ->
        :ok

      {:error, reason} ->
        Output.warning(
          "precompiled: could not write root version state " <>
            "#{Path.join(dir, "root_version")}: #{inspect(reason)}"
        )
    end
  end

  # A unique temp name per writer: two runs sharing one home never trip
  # over each other's half-written file.
  defp write_atomic(dir, name, data),
    do: Precompiled.FileUtil.write_atomic(Path.join(dir, name), data)

  # The newest batch is signed every 15 minutes; one older than this is
  # refused whatever its `expires`, which bounds a replayed or frozen batch,
  # and a client with no sequence state yet, to a day.
  @max_age_seconds 24 * 3600
  @max_future_skew_seconds 300
  @max_lifetime_seconds 30 * 86_400
  @max_root_lifetime_seconds 400 * 86_400
  # A clock earlier than the moment this library was compiled is wrong; the
  # freshness checks cannot be trusted on it.
  @clock_floor DateTime.utc_now() |> DateTime.truncate(:second)

  @doc false
  @spec clock_floor() :: DateTime.t()
  def clock_floor(), do: @clock_floor

  @doc false
  # UTC arithmetic, with the UTC-only database named: DateTime.add/3
  # otherwise asks the configured one, and a project's
  # `config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase` names a
  # dependency that is not compiled yet when this runs.
  @spec now(map()) :: DateTime.t()
  def now(config) do
    DateTime.add(
      DateTime.utc_now(),
      Map.get(config, :clock_offset_seconds, 0),
      :second,
      Calendar.UTCOnlyTimeZoneDatabase
    )
  end

  # Every root after version 1 carries `issued`, lives more than 0 and at
  # most 400 days, and, where a clock is read (`now` not nil), is not issued
  # more than 300 s ahead of it. Version 1 never had `issued` and needs none:
  # it is only ever a shipped anchor, never a chain step (a step must be
  # newer than the root before it).
  defp root_dates(%{"version" => 1} = root, _now) when not is_map_key(root, "issued"), do: :ok

  defp root_dates(root, now) do
    with {:ok, issued} <- safe_parse_iso8601(root["issued"]),
         {:ok, expires} <- safe_parse_iso8601(root["expires"]),
         true <- DateTime.diff(expires, issued, :second) in 1..@max_root_lifetime_seconds do
      if now != nil and DateTime.diff(issued, now, :second) > @max_future_skew_seconds,
        do: {:error, {:ahead, root["issued"]}},
        else: :ok
    else
      _ -> {:error, :dates}
    end
  end

  # :source_unreachable is set when the source could not be reached and
  # this is the cached batch.
  @type batch :: %{
          optional(:source_unreachable) => true,
          optional(:offline) => true,
          required(:sequence) => integer(),
          required(:manifests) => %{String.t() => String.t()},
          required(:content) => [String.t()] | nil,
          required(:systems) => String.t() | nil,
          optional(:release_index) => release_index() | nil,
          optional(:otp_compiler_floors) => %{String.t() => term()} | nil
        }

  @typedoc """
  0.10.0 (S10 round 5): the batch's module index per release. `shards`:
  each of 256 shards (`"00"` to `"ff"`, the first byte of the SHA-256 of a
  package name) to the sha of its document of read releases; `modules`:
  each probed module to the sha of its definer set (Fetch.release_doc/2).
  """
  @type release_index :: %{
          shards: %{String.t() => String.t()},
          modules: %{String.t() => String.t()}
        }

  @type conditional_fetch ::
          (String.t(), String.t() | nil ->
             {:ok, binary(), String.t() | nil} | :not_modified | {:error, term()})

  @floor_file "batch_floor"

  @doc """
  The current batch, verified under the usable signing keys of `list` (a
  stored signing key list the root in use verified), asking the source
  only whether it changed: the last
  verified batch and its ETag are kept in the state dir and the ETag is sent
  as `If-None-Match`. A 304 says only that the source still serves those
  bytes: they go through the same signature, freshness, clock and sequence
  checks as fresh ones, every run, so a batch older than a day is refused
  however often the source answers 304. New bytes replace the cache only
  once they verify. Offline, the cached batch is checked the same way and
  no request is made.

  When the source cannot be reached (`{:error, {:unreachable, why}}` from
  `fetch`: a transport error, timeout, 5xx or the run deadline), the cached
  batch is used under the same rule as offline and one line says so. A
  response the source did give and that is refused (bad signature, an
  older sequence, malformed bytes, a 4xx) never falls back to the cache.
  """
  @spec fetch_batch_cached(map(), root(), SigningKeys.t(), conditional_fetch()) ::
          {:ok, batch()} | {:error, String.t()}
  def fetch_batch_cached(config, root, list, fetch) do
    dir = state_dir(config)
    _ = Process.delete({__MODULE__, :unreadable_floor, Path.join(dir, @floor_file)})
    keys = SigningKeys.usable_signing_keys(list, root)
    cached = read_cached_batch(dir)
    offline? = Map.get(config, :offline, false)

    cond do
      offline? and cached == nil ->
        {:error, "batch unavailable: offline, no cached batch"}

      offline? ->
        verify_batch(config, keys, cached.body, dir)

      true ->
        online_batch(config, keys, fetch, cached, dir)
    end
  rescue
    e -> crashed(Exception.message(e))
  end

  @crashed "trust check crashed: "

  @doc false
  # What a function-level rescue here returns. Every refusal is a returned
  # error and every helper that reads untrusted bytes is total, so a raise
  # is this library failing, not the document: it is named as such and
  # never as a refusal (a misleading "malformed"). Check makes it every
  # dependency's MISS.
  @spec crashed(String.t()) :: {:error, String.t()}
  def crashed(why) when is_binary(why), do: {:error, @crashed <> why}

  @doc false
  @spec crashed?(term()) :: boolean()
  def crashed?(why) when is_binary(why), do: String.starts_with?(why, @crashed)
  def crashed?(_why), do: false

  defp online_batch(config, keys, fetch, cached, dir) do
    case fetch.(config.source <> "/batch.json", cached && cached.etag) do
      :not_modified when cached != nil ->
        verify_batch(config, keys, cached.body, dir)

      {:ok, body, etag} when is_binary(body) ->
        with {:ok, batch} <- verify_batch(config, keys, body, dir) do
          cache_batch(dir, body, etag, batch.sequence, keys)
          {:ok, batch}
        end

      {:error, {:unreachable, why}} when cached != nil ->
        from_cache(config, keys, cached.body, dir, why)

      # The reason stays in the line: "redirect to another host refused"
      # says more than "batch unavailable" alone.
      {:error, {:unreachable, why}} when is_binary(why) ->
        {:error, "batch unavailable: #{why}"}

      {:error, why} when is_binary(why) ->
        {:error, "batch unavailable: #{why}"}

      _ ->
        {:error, "batch unavailable"}
    end
  end

  defp from_cache(config, keys, body, dir, why) do
    case verify_batch(config, keys, body, dir) do
      {:ok, batch} ->
        Output.warning(
          "precompiled: source unreachable (#{why}); using the cached batch " <>
            "(sequence #{batch.sequence})"
        )

        {:ok, Map.put(batch, :source_unreachable, true)}

      {:error, cached_why} ->
        {:error, "batch unavailable: #{why} (cached batch: #{cached_why})"}
    end
  end

  # Same cap as a batch off the network.
  @max_cached_batch_bytes 8_388_608
  @max_etag_bytes 512

  # The cached body (nil when absent, unreadable or over the cap) and its
  # ETag. The ETag file names the sha256 of the body it belongs to: an ETag
  # whose body was replaced (a crash between the two writes, or two runs
  # racing) is never sent, so a 304 can only ever vouch for the bytes it
  # was issued for. Whether the body is any good is verify_batch/4's job.
  defp read_cached_batch(dir) do
    case read_capped(Path.join(dir, "batch.json"), @max_cached_batch_bytes) do
      {:ok, body} -> %{body: body, etag: cached_etag(dir, body)}
      _ -> nil
    end
  end

  defp cached_etag(dir, body) do
    with {:ok, line} <- read_capped(Path.join(dir, "batch.etag"), @max_etag_bytes + 80),
         [sha, etag] <- String.split(line, " ", parts: 2),
         true <- sha == sha256_hex(body),
         true <- etag?(etag) do
      etag
    else
      _ -> nil
    end
  end

  # An ETag is sent back as a header: printable ASCII only, bounded.
  defp etag?(etag) when is_binary(etag) do
    etag != "" and byte_size(etag) <= @max_etag_bytes and
      String.match?(etag, ~r/\A[\x21-\x7e]+\z/)
  end

  defp etag?(_), do: false

  defp read_capped(path, max) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= max <- File.stat(path),
         {:ok, body} <- File.read(path),
         true <- byte_size(body) <= max do
      {:ok, body}
    else
      _ -> :error
    end
  end

  @doc false
  # The body first, then its ETag, each written atomically. An old ETag
  # left next to a new body names the old body's sha and is ignored.
  # A concurrent run that already verified a newer sequence under the same
  # signing keys `keys` (the floor, re-read right before the write, is past
  # this batch's) keeps its batch: this one would only be refused as older
  # by the next run.
  @spec cache_batch(Path.t(), binary(), String.t() | nil, integer(), map()) :: :ok
  def cache_batch(dir, body, etag, seq, keys) do
    if floor(dir, keys) > seq,
      do: :ok,
      else: write_cache(dir, body, etag)
  end

  defp write_cache(dir, body, etag) do
    case write_atomic(dir, "batch.json", body) do
      :ok when is_binary(etag) ->
        if etag?(etag),
          do: write_atomic(dir, "batch.etag", sha256_hex(body) <> " " <> etag),
          else: File.rm(Path.join(dir, "batch.etag"))

      :ok ->
        File.rm(Path.join(dir, "batch.etag"))

      {:error, reason} ->
        Output.warning("precompiled: could not cache the batch in #{dir}: #{inspect(reason)}")
    end

    :ok
  end

  defp verify_batch(config, keys, body, dir) do
    with {:ok, payload, signers} <- batch_envelope(body, keys),
         {:ok, decoded} <- safe_decode(payload) |> or_error("batch malformed"),
         {:ok, seq, issued, exp, manifests, extra} <- batch_fields(decoded),
         now = now(config),
         :ok <- sane_clock(now),
         {:ok, issued_at} <- parse_instant(issued),
         {:ok, expires_at} <- parse_instant(exp),
         :ok <- not_from_future(issued_at, now),
         :ok <- lifetime(issued_at, expires_at),
         :ok <- fresh(issued_at, now, Map.get(config, :bundle, false)),
         :ok <- not_expired(expires_at, now),
         :ok <- monotonic(dir, seq, keys),
         :ok <- issued_floor(dir, issued_at, now),
         :ok <- write_state(dir, seq, keys, signers, issued_at) do
      {:ok, Map.merge(%{sequence: seq, manifests: manifests}, extra)}
    end
  end

  # At least one usable signing key of the list signed it over the batch
  # prefix. More than 16 entries sign nothing.
  defp batch_envelope(body, keys) do
    case Envelope.verify(body, Envelope.prefix(:batch), keys, 1) do
      {:ok, payload, signers} -> {:ok, payload, signers}
      _ -> {:error, "batch signature invalid"}
    end
  end

  defp sane_clock(now) do
    if DateTime.compare(now, @clock_floor) == :lt,
      do:
        {:error,
         "#{@clock_before}#{DateTime.to_iso8601(@clock_floor)}, when this library was built"},
      else: :ok
  end

  defp parse_instant(s) do
    case safe_parse_iso8601(s) do
      {:ok, dt} -> {:ok, dt}
      :error -> {:error, "batch malformed"}
    end
  end

  defp not_from_future(issued, now) do
    if DateTime.diff(issued, now, :second) > @max_future_skew_seconds,
      do: {:error, "#{@issued_ahead}#{DateTime.to_iso8601(issued)} is in the future"},
      else: :ok
  end

  defp lifetime(issued, expires) do
    if DateTime.diff(expires, issued, :second) > @max_lifetime_seconds,
      do:
        {:error,
         "batch lifetime over 30 days (issued #{DateTime.to_iso8601(issued)}, expires #{DateTime.to_iso8601(expires)})"},
      else: :ok
  end

  # A bundle's batch is bounded by its own expiry (checked next), not by
  # the 24 h rule: a bundle on a USB stick must outlive its first day.
  defp fresh(_issued, _now, true), do: :ok

  defp fresh(issued, now, _bundle?) do
    if DateTime.diff(now, issued, :second) > @max_age_seconds,
      do: {:error, "#{@stale}#{DateTime.to_iso8601(issued)}, more than 24 h ago"},
      else: :ok
  end

  # 16 hex of the sha256 of the sorted keyids, `|`, the threshold: the
  # offline role a floor belongs to.
  defp keys_tag(keys, t) do
    ids = keys |> Map.keys() |> Enum.sort() |> Enum.join(",")
    binary_part(sha256_hex(ids <> "|" <> to_string(t)), 0, 16)
  end

  @doc false
  # The batch floor: the sequence, the keyids whose valid signatures set it
  # and the newest `issued` seen, in one file written atomically. Without
  # that file, the two-file state of earlier 1.0 builds: `state` and
  # `state_keys` (or a 0.x `state_role`).
  @spec read_floor(Path.t()) :: %{
          sequence: non_neg_integer(),
          keys: [String.t()] | :any | :none,
          issued: DateTime.t() | nil
        }
  def read_floor(dir) do
    path = Path.join(dir, @floor_file)

    case File.read(path) do
      {:ok, body} ->
        case parse_floor(body) do
          {:ok, floor} ->
            floor

          :error ->
            warn_once(
              {__MODULE__, :unreadable_floor, path},
              "precompiled: batch floor state #{path} is unreadable; using the older state files"
            )

            legacy_floor(dir)
        end

      {:error, _} ->
        legacy_floor(dir)
    end
  end

  # One run (fetch_batch_cached/4) reads the floor several times.
  defp warn_once(key, message) do
    if Process.put(key, true) == nil, do: Output.warning(message)
    :ok
  end

  defp parse_floor(body) do
    with {:ok, %{"sequence" => seq, "keys" => keys} = map} when is_integer(seq) and seq >= 0 <-
           safe_decode(body),
         true <- is_list(keys) and Enum.all?(keys, &is_binary/1),
         {:ok, issued} <- floor_issued(Map.get(map, "issued")) do
      {:ok, %{sequence: seq, keys: keys, issued: issued}}
    else
      _ -> :error
    end
  end

  defp floor_issued(nil), do: {:ok, nil}

  defp floor_issued(s) do
    case safe_parse_iso8601(s) do
      {:ok, dt} -> {:ok, dt}
      :error -> :error
    end
  end

  defp legacy_floor(dir) do
    seq = read_counter(Path.join(dir, "state"), "sequence")

    keys =
      case File.read(Path.join(dir, "state_keys")) do
        {:ok, text} -> String.split(text, "\n", trim: true)
        _ -> if File.exists?(Path.join(dir, "state_role")), do: :none, else: :any
      end

    %{sequence: seq, keys: keys, issued: nil}
  end

  @doc false
  # The batch sequence floor. It binds while one of the keys whose valid
  # signatures set it is a usable signing key: a floor that a stolen key
  # pushed up dies with that key's revocation. A 0.x `state_role` floor
  # binds nothing; a sequence of unknown provenance binds.
  @spec floor(Path.t(), map()) :: non_neg_integer()
  def floor(dir, keys), do: binding(read_floor(dir), keys)

  defp binding(%{keys: :any, sequence: seq}, _keys), do: seq
  defp binding(%{keys: :none}, _keys), do: 0

  defp binding(%{keys: ids, sequence: seq}, keys),
    do: if(Enum.any?(ids, &Map.has_key?(keys, &1)), do: seq, else: 0)

  @doc false
  # The issued floor never resets, whatever the keys: a batch issued more
  # than 300 s before the newest one seen is a replay. A stolen key can push
  # it at most 300 s past the clock (not_from_future/2). One more than 300 s
  # ahead of `now` was stored while the clock ran ahead: it does not apply
  # until real time reaches it (the 24 h rule and the sequence floor decide
  # meanwhile), and it is kept, so a device that boots with an old clock
  # does not lose it.
  @spec issued_floor(Path.t(), DateTime.t(), DateTime.t()) :: :ok | {:error, String.t()}
  def issued_floor(dir, issued, now) do
    case read_floor(dir) do
      %{issued: %DateTime{} = newest} ->
        if DateTime.diff(newest, now, :second) <= @max_future_skew_seconds and
             DateTime.diff(newest, issued, :second) > @max_future_skew_seconds,
           do:
             {:error,
              "batch issued at #{DateTime.to_iso8601(issued)} is older than the newest seen " <>
                DateTime.to_iso8601(newest)},
           else: :ok

      _ ->
        :ok
    end
  end

  @doc false
  # The floor is re-read right before the write and never lowered within
  # its keys: a run sharing this home that adopted a newer sequence since
  # monotonic/3 looked keeps it, and its keys. The issued floor only rises.
  @spec write_state(Path.t(), integer(), map(), [String.t()], DateTime.t() | nil) ::
          :ok | {:error, String.t()}
  def write_state(dir, seq, keys, signers, issued \\ nil) do
    stored = read_floor(dir)

    if binding(stored, keys) > seq,
      do: :ok,
      else: write_floor(dir, seq, signers, newest(stored.issued, issued))
  end

  defp newest(nil, b), do: b
  defp newest(a, nil), do: a
  defp newest(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)

  defp write_floor(dir, seq, signers, issued) do
    fields = %{"sequence" => seq, "keys" => signers |> Enum.uniq() |> Enum.sort()}

    body =
      :json.encode(
        if issued, do: Map.put(fields, "issued", DateTime.to_iso8601(issued)), else: fields
      )

    case write_atomic(dir, @floor_file, body) do
      :ok -> :ok
      {:error, reason} -> {:error, "state dir unwritable: #{inspect(reason)}"}
    end
  end

  # A counter file and the `<name>_role` file next to it that names the role
  # that set it: the counter, when that role is `tag` or none is recorded,
  # else 0. The offline floor only.
  defp scoped_floor(dir, name, label, tag) do
    stored = read_counter(Path.join(dir, name), label)

    case File.read(Path.join(dir, name <> "_role")) do
      {:ok, role} -> if String.trim(role) == tag, do: stored, else: 0
      _ -> stored
    end
  end

  # The counter first, then its role; never lowered within one role.
  defp write_scoped(dir, name, label, seq, tag) do
    stored = scoped_floor(dir, name, label, tag)

    with :ok <- write_atomic(dir, name, Integer.to_string(max(stored, seq))),
         :ok <- write_atomic(dir, name <> "_role", tag) do
      :ok
    else
      {:error, reason} -> {:error, "state dir unwritable: #{inspect(reason)}"}
    end
  end

  # "manifests" names the manifest documents (`Precompiled.Manifest`), each
  # by a package name and a lowercase sha256, as the offline document's;
  # the sequence is positive. "content", "systems", "release_index" and
  # "otp_compiler_floors" are
  # optional; any other key is ignored, except "manifests_v2": a portal
  # before the single manifest format signed that map beside a "manifests"
  # that names documents of the retired shape, so such a batch is refused
  # whole rather than read.
  defp batch_fields(%{"manifests_v2" => _}), do: {:error, @retired_batch}

  defp batch_fields(
         %{
           "version" => 1,
           "sequence" => seq,
           "issued" => issued,
           "expires" => exp,
           "manifests" => manifests
         } = decoded
       )
       when is_integer(seq) and seq > 0 and is_binary(issued) and is_binary(exp) and
              is_map(manifests) do
    if plain_entries?(manifests),
      do: {:ok, seq, issued, exp, manifests, batch_extra(decoded)},
      else: {:error, "batch malformed"}
  end

  defp batch_fields(_), do: {:error, "batch malformed"}

  defp batch_extra(decoded) do
    %{
      content: content(Map.get(decoded, "content")),
      systems: systems(Map.get(decoded, "systems")),
      release_index: release_index(Map.get(decoded, "release_index")),
      otp_compiler_floors: otp_compiler_floors(Map.get(decoded, "otp_compiler_floors"))
    }
  end

  # Content origins the portal signs into the batch: where files and
  # by-sha manifests may also come from. Anything not https is dropped
  # (http on loopback only through the project's own :content config); a
  # field of the wrong shape is ignored rather than refusing the batch.
  defp content(list) when is_list(list),
    do: for(o <- list, https_origin?(o), do: String.trim_trailing(o, "/"))

  defp content(_), do: nil

  # The sha256 of the systems document (Fetch.systems/2). A value of any
  # other shape is ignored rather than refusing the batch: the table only
  # widens matching, and a batch without one still installs exact builds.
  defp systems(sha) when is_binary(sha), do: if(sha =~ ~r/\A[0-9a-f]{64}\z/, do: sha)
  defp systems(_), do: nil

  # 0.10.0: the release index (release_index/0). One of any other shape is
  # ignored: a declared probe item then misses, as with none.
  defp release_index(%{"format" => 1, "shards" => shards, "modules" => modules})
       when is_map(shards) and is_map(modules) do
    sha? = &(is_binary(&1) and &1 =~ ~r/\A[0-9a-f]{64}\z/)

    if Enum.all?(shards, fn {k, v} -> is_binary(k) and k =~ ~r/\A[0-9a-f]{2}\z/ and sha?.(v) end) and
         Enum.all?(modules, fn {k, v} -> is_binary(k) and sha?.(v) end),
       do: %{shards: shards, modules: modules}
  end

  defp release_index(_), do: nil

  # The compiler boundaries the batch signs, OTP major => release,
  # `{"otp", "compiler"}` or a list of those: kept by string key as they
  # are, for Precompiled.OtpFloor.floors/1 to read (it adds only what it
  # can, and never removes a boundary). Of any other shape, none.
  defp otp_compiler_floors(floors) when is_map(floors),
    do: for({k, v} <- floors, is_binary(k), into: %{}, do: {k, v})

  defp otp_compiler_floors(_), do: nil

  defp https_origin?(o) when is_binary(o) do
    match?(%URI{scheme: "https", host: h} when is_binary(h) and h != "", URI.parse(o))
  rescue
    _ -> false
  end

  defp https_origin?(_), do: false

  @doc """
  A bundle's offline document (`offline.json`): manifest maps signed by the
  root's `offline` role, with no expiry, for a device that stays offline
  (`PRECOMPILED_API.md`, "Offline bundles"). The caller reads it only from
  a `file://` source the user named.

  Its keys come from the `offline` role of `root` alone, with a threshold
  above zero and each keyid counted once. A key that any other role of the
  root also names (the online root and batch key) never counts for it, so
  a batch signature can never pass as an offline one. No clock is read: not
  for the document, which has no expiry, and not for the root. The document
  is held to its own sequence floor, `offline_state` in the state dir, apart
  from the batch sequence, and the floor is raised to its sequence. Like
  the batch floor, it belongs to the offline role that set it: a root that
  replaces the offline role starts a new count.

  Returns the batch shape, with `content: nil`, `systems: nil` and
  `offline: true`.

  Refused outright when `config.source` is not a `file://` URL: a bundle's
  `offline.json` is honoured only from a source the user named as a bundle,
  never from a network server that could otherwise use it to dodge the 24 h
  batch staleness check.
  """
  @spec verify_offline(map(), root(), binary()) :: {:ok, batch()} | {:error, String.t()}
  def verify_offline(config, root, body) do
    if file_source?(config) do
      case offline_keys(root) do
        {keys, t} when map_size(keys) > 0 and is_integer(t) -> offline_doc(config, keys, t, body)
        _ -> {:error, "root has no offline role"}
      end
    else
      {:error, "offline documents are only read from a file:// source"}
    end
  rescue
    e -> crashed(Exception.message(e))
  end

  defp file_source?(%{source: source}) when is_binary(source),
    do: String.starts_with?(source, "file://")

  defp file_source?(_config), do: false

  defp offline_keys(root) do
    case root_keys(root, "offline") do
      {keys, t} when is_integer(t) -> {Map.drop(keys, other_role_keyids(root)), t}
      none -> none
    end
  end

  # Every keyid a role other than `offline` names, whatever its shape.
  defp other_role_keyids(%{"roles" => roles}) when is_map(roles) do
    for {name, %{"keyids" => ids}} when name != "offline" <- roles,
        id <- proper_strings(ids),
        do: id
  end

  defp other_role_keyids(_root), do: []

  # The string elements of a list, stopping at an improper tail.
  defp proper_strings([id | rest]) when is_binary(id), do: [id | proper_strings(rest)]
  defp proper_strings([_ | rest]), do: proper_strings(rest)
  defp proper_strings(_), do: []

  defp offline_doc(config, keys, t, body) do
    with {:ok, payload} <- offline_envelope(body, keys, t),
         {:ok, seq, manifests} <- offline_fields(safe_decode(payload)),
         {:ok, dir} <- trusted_dir(config),
         :ok <- offline_floor(dir, seq, keys_tag(keys, t)) do
      {:ok,
       %{
         sequence: seq,
         manifests: manifests,
         content: nil,
         systems: nil,
         offline: true
       }}
    end
  end

  defp offline_envelope(body, keys, t) do
    case Envelope.verify(body, Envelope.prefix(:offline), keys, t) do
      {:ok, payload, _signers} -> {:ok, payload}
      _ -> {:error, "offline document signature invalid"}
    end
  end

  # `state_dir/1` reads the shipped root off disk to seed the state dir's
  # name; an unreadable `root_path` raises there (a bad match on
  # `File.read/1`) rather than returning an error tuple, so it is reported
  # under its own message instead of falling into the function-level
  # `rescue`'s generic "offline document malformed".
  defp trusted_dir(config) do
    {:ok, state_dir(config)}
  rescue
    _ -> {:error, "cannot read trusted root"}
  end

  # An offline document a signer before the single manifest format wrote:
  # refused whole, as such a batch is (`batch_fields/1`).
  defp offline_fields({:ok, %{"manifests_v2" => _}}), do: {:error, @retired_offline}

  defp offline_fields(
         {:ok,
          %{
            "version" => 1,
            "kind" => "offline",
            "sequence" => seq,
            "manifests" => manifests
          }}
       )
       when is_integer(seq) and seq > 0 and is_map(manifests) do
    if plain_entries?(manifests),
      do: {:ok, seq, manifests},
      else: {:error, "offline document malformed"}
  end

  defp offline_fields(_), do: {:error, "offline document malformed"}

  # A Hex package name and a lowercase sha256, as the signer writes them:
  # nothing else is ever turned into a path or a lookup.
  defp plain_entries?(map) do
    Enum.all?(map, fn {name, sha} ->
      is_binary(name) and is_binary(sha) and name =~ ~r/\A[a-z][a-z0-9_]*\z/ and
        sha =~ ~r/\A[0-9a-f]{64}\z/
    end)
  end

  # Checked against the floor, then the floor is raised; like write_state/4
  # it is re-read right before the write, never lowered, and belongs to the
  # offline role that set it (`tag`, of the keys that count for it): a root
  # that replaces the offline role, after a leak, starts a new count, so a
  # floor the replaced key pushed up never freezes the new key's documents.
  # A floor with no recorded role (written before 1.0) binds every role.
  defp offline_floor(dir, seq, tag) do
    floor = scoped_floor(dir, "offline_state", "offline sequence", tag)

    if seq < floor,
      do: {:error, "offline sequence #{seq} is below #{floor}"},
      else: write_scoped(dir, "offline_state", "offline sequence", seq, tag)
  end

  defp or_error({:ok, _} = ok, _), do: ok
  defp or_error(_, msg), do: {:error, msg}

  defp not_expired(expires_at, now) do
    if DateTime.compare(expires_at, now) == :gt,
      do: :ok,
      else: {:error, "#{@batch_expired}#{DateTime.to_iso8601(expires_at)}"}
  end

  defp safe_parse_iso8601(exp) when is_binary(exp) do
    case DateTime.from_iso8601(exp) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  defp safe_parse_iso8601(_), do: :error

  defp monotonic(dir, seq, keys) do
    stored = floor(dir, keys)
    if seq >= stored, do: :ok, else: {:error, "batch sequence #{seq} is older than #{stored}"}
  end

  # A counter file (`state`'s sequence, `root_version`'s version) that
  # exists but fails to parse is corrupt rather than merely absent: warn
  # once and treat it as 0 either way.
  defp read_counter(path, label) do
    case File.read(path) do
      {:ok, s} ->
        case s |> String.trim() |> Integer.parse() do
          {n, _} ->
            n

          :error ->
            Output.warning("precompiled: #{label} state #{path} is unreadable; treating it as 0")
            0
        end

      _ ->
        0
    end
  end

  defp safe_decode(bin) when is_binary(bin) do
    {:ok, :json.decode(bin)}
  rescue
    _ -> :error
  end
end
