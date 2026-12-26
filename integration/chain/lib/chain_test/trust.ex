# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Trust do
  @moduledoc """
  Step 1: the harness's own verification of the root and the current batch.

  This is the second opinion: nothing here calls the client library. The
  envelope is `{"payload": base64url(bytes), "signatures": [{"keyid", "sig"}]}`.
  A root names its keys and, per role, the key ids and a threshold. Its
  shape decides the rule, never "try both":

    * legacy (a `batch` role, no `intermediate` role): each `sig` an Ed25519
      signature over the raw payload bytes; the batch role signs batches.
    * tiered (an `intermediate` role, no `batch` role): every signature is
      over a prefix naming the document's kind and the payload
      (`precompiled-root\\n`, `precompiled-signing-keys\\n`,
      `precompiled-batch\\n`); keys are Ed25519 (keyid the sha256 of the 32
      raw bytes) or ECDSA P-256 (keyid the sha256 of the 91-byte DER
      SubjectPublicKeyInfo; a DER signature of at most 72 bytes); an
      envelope with more than 16 signature entries is signed by nothing.
      The intermediate role signs the signing key list
      (`<source>/keys/signing.json`), whose active keys sign batches
      (`verify_list/3`).
    * a root with both roles, or neither, verifies under no rule.

  The root used is the harness's own pinned copy (`priv/root.json`), never
  the one the source serves.

  Checks, in order:

    * `root_pin` - the pinned root is byte-identical to the library's
      `priv/precompiled/root.json`.
    * `root_signature` - the pinned root verifies under its own root role.
    * `root_expiry` - the pinned root has not expired.
    * `served_root` - `<source>/root.json` matches the pinned root; a
      different or unavailable served root is a `:miss`, and the pinned root
      is used either way.
    * `signing_keys` - tiered roots only: `<source>/keys/signing.json`
      verifies under the root's intermediate role and its dates hold.
    * `batch_signature` - `<source>/batch.json` (or `batch_path`, e.g.
      `batches/<sequence>.json`, under the source) carries at least one valid
      signature from a key the batch role (tiered: the list) names, and none
      from such a key that fails to verify.
    * `batch_threshold` - the distinct valid signatures meet the batch
      role's threshold (tiered: 1).
    * `batch_format` - the payload is a version-1 batch with a sequence,
      issue and expiry instants, and sha256-named manifests.
    * `batch_expiry` - `expires` is in the future.
    * `batch_freshness` - issued within the last 24 h and not more than
      300 s ahead.
    * `batch_lifetime` - `expires - issued` is positive and at most 24 h, the portal's
      signing policy (the client accepts more; the harness holds the portal
      to what it promises).

  A check whose input could not be trusted is `:not_exercised`.
  """

  alias ChainTest.{HTTP, Result}

  @max_age_us 24 * 3600 * 1_000_000
  @max_future_us 300 * 1_000_000
  @max_lifetime_us 24 * 3600 * 1_000_000
  @timeout_ms 15_000

  @pinned_root Path.expand("../../priv/root.json", __DIR__)
  @library_root Path.expand("../../../../priv/precompiled/root.json", __DIR__)

  @batch_checks ~w(batch_signature batch_threshold batch_format batch_expiry batch_freshness
                   batch_lifetime)

  @prefixes %{
    root: "precompiled-root\n",
    signing_keys: "precompiled-signing-keys\n",
    batch: "precompiled-batch\n",
    offline: "precompiled-offline\n"
  }
  @spki_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @max_signatures 16
  @max_list_bytes 65_536
  @max_list_keys 32
  @list_skew_us 300 * 1_000_000
  @list_ahead_us 35 * 86_400 * 1_000_000
  @list_invalid "signing key list signature invalid"

  # Ed25519 field prime, curve constant d = -121665/121666, and the y of the
  # small-order points (identity, order 2, order 4, order 8 and its negation).
  @ed_p 2 ** 255 - 19
  @ed_d rem(
          (@ed_p - 121_665) *
            :binary.decode_unsigned(:crypto.mod_pow(121_666, @ed_p - 2, @ed_p)),
          @ed_p
        )
  @ed_y8 0x05FC536D880238B13933C6D305ACDFD5F098EFF289F4C345B027B2C28F95E826
  @ed_small_order [1, @ed_p - 1, 0, @ed_y8, @ed_p - @ed_y8]

  @type info :: %{
          required(:sequence) => integer(),
          optional(:issued) => DateTime.t(),
          optional(:expires) => DateTime.t(),
          required(:root_version) => integer(),
          required(:manifests) => %{String.t() => String.t()},
          optional(:documents) => [String.t()]
        }

  @type config :: %{
          required(:source) => String.t(),
          optional(:root_path) => Path.t(),
          optional(:library_root_path) => Path.t(),
          optional(:batch_path) => String.t(),
          optional(:timeout_ms) => pos_integer()
        }

  @doc "The harness's pinned root."
  @spec pinned_root_path() :: Path.t()
  def pinned_root_path(), do: @pinned_root

  @doc "The root the library ships, which the pinned root must equal."
  @spec library_root_path() :: Path.t()
  def library_root_path(), do: @library_root

  @doc "`cfg` with the defaults filled in."
  @spec config(config()) :: map()
  def config(cfg) do
    defaults = %{
      root_path: @pinned_root,
      library_root_path: @library_root,
      batch_path: "batch.json",
      timeout_ms: @timeout_ms
    }

    given = cfg |> Enum.reject(fn {_, v} -> is_nil(v) end) |> Map.new()
    Map.merge(defaults, given)
  end

  @doc """
  Runs every check. The info map is `nil` when the batch could not be
  trusted (pinned root invalid, batch unavailable, threshold not met, or a
  malformed payload); otherwise it is returned even when a date check
  failed, which the results already report.
  """
  @spec check(config()) :: {[Result.t()], info() | nil}
  def check(cfg) do
    cfg = config(cfg)
    source = String.trim_trailing(cfg.source, "/")
    now = DateTime.utc_now()

    pinned = File.read(cfg.root_path)
    pin = root_pin(cfg, pinned)
    {root_results, root} = verify_root(cfg.root_path, pinned, now)
    served = served_root(source, pinned, cfg.timeout_ms)

    {batch_results, info} =
      case {root, shape(root)} do
        {nil, _} ->
          {not_exercised(@batch_checks, "the pinned root did not verify"), nil}

        {root, :tiered} ->
          tiered_batch(source, cfg, root, now)

        {root, :legacy} ->
          batch_check(source <> "/" <> cfg.batch_path, {:legacy, root}, now, cfg.timeout_ms)
      end

    {[pin | root_results] ++ [served | batch_results], info}
  end

  # The list first: without a usable one no batch can verify.
  defp tiered_batch(source, cfg, root, now) do
    url = source <> "/keys/signing.json"

    {fetched, ms} =
      Result.timed(fn -> HTTP.get(url, cfg.timeout_ms, max_bytes: @max_list_bytes) end)

    listed =
      case fetched do
        {:ok, body} -> verify_list(body, root, now)
        {:error, why} -> {:error, "signing key list unavailable: #{why}"}
      end

    case listed do
      {:ok, list} ->
        detail =
          "version #{list.version}, #{map_size(list.keys)} usable signing keys, " <>
            "expires #{iso(list.expires)}"

        {batch, info} =
          batch_check(source <> "/" <> cfg.batch_path, {:tiered, root, list}, now, cfg.timeout_ms)

        {[result("signing_keys", :pass, detail, ms) | batch], info}

      {:error, why} ->
        {[
           result("signing_keys", :fail, "#{url}: #{why}", ms)
           | not_exercised(@batch_checks, "no usable signing key list")
         ], nil}
    end
  end

  @doc """
  The signing key list `body` under `root` (a decoded tiered root) at
  `now`, by the rules a client applies to a list it has no stored list
  for: at most 65,536 bytes and 16 signature entries, signed over
  `precompiled-signing-keys\\n` by the root's intermediate role to its
  threshold (a key another role names is no intermediate key), at most 32
  keys, each of a known type well formed (an unknown type is listed, never
  usable), `issued` at most 300 s ahead, unexpired, and `expires` at most
  35 days after both `now` and `issued`. `keys` is the usable signing keys:
  status `active`, a known type, and named by no role of the root.
  """
  @spec verify_list(binary(), map(), DateTime.t()) :: {:ok, map()} | {:error, String.t()}
  def verify_list(body, root, now) when is_binary(body) and is_map(root) do
    with {:ok, payload} <- signed_list(body, root),
         {:ok, list} <- list_fields(payload),
         :ok <- list_floor(list.version, root),
         :ok <- list_dates(list, now) do
      {:ok, %{list | keys: usable_signing_keys(list.entries, root)}}
    end
  end

  def verify_list(_body, _root, _now), do: {:error, @list_invalid}

  @doc """
  `batch` under the signing key list `list` (both envelope bytes) and
  `root`: the list by `verify_list/3`, then at least one valid signature
  over `precompiled-batch\\n` by a usable signing key (at most 16 entries),
  then the batch format. `{:ok, info}` with the batch's `signers`. Batch
  dates are `check/1`'s results, not judged here.
  """
  @spec verify_batch(binary(), binary(), map(), DateTime.t()) ::
          {:ok, map()} | {:error, String.t()}
  def verify_batch(batch, list, root, now) when is_binary(batch) do
    with {:ok, list} <- verify_list(list, root, now),
         {:ok, payload, sigs} <- parse_envelope(batch),
         :ok <- capped(sigs, "batch signature invalid"),
         [_ | _] = signers <- valid_keyids(sigs, @prefixes.batch <> payload, list.keys),
         {:ok, b} <- batch_fields(payload) do
      {:ok, Map.merge(b, %{root_version: root["version"], signers: signers})}
    else
      [] -> {:error, "batch signature invalid"}
      {:error, why} -> {:error, why}
    end
  end

  defp signed_list(body, root) do
    with true <- byte_size(body) <= @max_list_bytes,
         {:ok, keys, t} <- intermediate_role(root),
         {:ok, payload, sigs} <- parse_envelope(body),
         :ok <- capped(sigs, @list_invalid),
         :ok <- meets(valid_keyids(sigs, @prefixes.signing_keys <> payload, keys), t, "") do
      {:ok, payload}
    else
      _ -> {:error, @list_invalid}
    end
  end

  defp list_fields(payload) do
    with {:ok, %{"version" => v, "keys" => keys} = m} when is_integer(v) and v >= 0 <-
           decode_object(payload),
         true <- is_map(keys) and map_size(keys) <= @max_list_keys,
         {:ok, issued} <- instant(m["issued"]),
         {:ok, expires} <- instant(m["expires"]),
         {:ok, entries} <- list_entries(keys) do
      {:ok,
       %{
         version: v,
         issued: issued,
         expires: expires,
         entries: entries,
         keys: %{},
         payload: payload
       }}
    else
      _ -> {:error, @list_invalid}
    end
  end

  # The root's min_signing_keys_version, 0 when absent.
  defp list_floor(version, root) do
    case Map.get(root, "min_signing_keys_version", 0) do
      min when is_integer(min) and min >= 0 and version >= min ->
        :ok

      min when is_integer(min) and min >= 0 ->
        {:error, "signing key list version #{version} is older than #{min}"}

      bad ->
        {:error, "root min_signing_keys_version is malformed: #{inspect(bad)}"}
    end
  end

  # A known type must name its own key, else the whole list is refused.
  defp list_entries(keys) do
    Enum.reduce_while(keys, {:ok, %{}}, fn {id, entry}, {:ok, acc} ->
      case {entry, key_of(entry, id, [:ed25519, :p256])} do
        {%{"type" => type}, :error} when type in ["ed25519", "ecdsa-p256-sha256"] ->
          {:halt, :error}

        {%{} = e, key} ->
          {:cont, {:ok, Map.put(acc, id, %{key: ok_or_nil(key), status: e["status"]})}}

        _ ->
          {:halt, :error}
      end
    end)
  end

  defp ok_or_nil({:ok, key}), do: key
  defp ok_or_nil(:error), do: nil

  defp list_dates(list, now) do
    cond do
      DateTime.diff(list.issued, now, :microsecond) > @list_skew_us ->
        {:error, "clock: signing key list issued at #{iso(list.issued)} is in the future"}

      DateTime.compare(list.expires, now) != :gt ->
        {:error, "signing key list expired at #{iso(list.expires)}"}

      DateTime.diff(list.expires, now, :microsecond) > @list_ahead_us or
          DateTime.diff(list.expires, list.issued, :microsecond) > @list_ahead_us ->
        {:error, "signing key list expires too far ahead (#{iso(list.expires)})"}

      true ->
        :ok
    end
  end

  defp usable_signing_keys(entries, root) do
    named = MapSet.new(role_keyids_except(root, nil))

    for {id, %{key: key, status: "active"}} <- entries,
        key != nil,
        not MapSet.member?(named, id),
        into: %{},
        do: {id, key}
  end

  defp iso(dt), do: DateTime.to_iso8601(dt)

  @doc """
  Whether a `check/1` outcome is a batch the harness accepts: an info map
  and every check passed, a served root other than the pinned one (only a
  miss) aside.
  """
  @spec accepted?([Result.t()], info() | nil) :: boolean()
  def accepted?(_results, nil), do: false

  def accepted?(results, _info),
    do: Enum.all?(results, &(&1.class == :pass or &1.check == "served_root"))

  @doc "`check/1`'s info when `accepted?/2`, else `nil`."
  @spec verified(config()) :: info() | nil
  def verified(cfg) do
    {results, info} = check(cfg)
    if accepted?(results, info), do: info
  end

  @doc """
  The sha and directory of `name`'s manifest in a verified batch: the
  document `manifests` names, under `manifests`, as the client reads it.
  `nil` when the batch does not name it.
  """
  @spec manifest_sha(info(), String.t()) :: {String.t(), String.t()} | nil
  def manifest_sha(info, name) do
    case info.manifests[name] do
      sha when is_binary(sha) -> {sha, "manifests"}
      _ -> nil
    end
  end

  @doc """
  A root envelope that verifies under its own root role:
  `{:ok, root, payload}`, else `{:error, why}`. Dates are not judged.
  """
  @spec self_verify(binary()) :: {:ok, map(), binary()} | {:error, String.t()}
  def self_verify(body) when is_binary(body) do
    with {:ok, payload, sigs} <- parse_envelope(body),
         {:ok, root} <- decode_object(payload),
         {:ok, era} <- era(root),
         :ok <- root_signed(era, sigs, payload, root, "its own root role") do
      {:ok, root, payload}
    end
  end

  @doc """
  Whether the root envelope `body` may follow `previous` (a decoded root),
  by era: a legacy root after a legacy one and a tiered root after a
  tiered one verify under their own root role and `previous`'s in their own
  flavour (unprefixed, or over `precompiled-root\\n`); the first tiered root
  after a legacy one in both flavours, each to its own threshold (prefixed
  entries under its own role; unprefixed entries under its own role and
  `previous`'s); a legacy root after a tiered one never. Its version is
  higher. `{:ok, root}`, else `{:error, why}`. Dates are not judged.
  """
  @spec follows(binary(), map()) :: {:ok, map()} | {:error, String.t()}
  def follows(body, previous) when is_binary(body) and is_map(previous) do
    with {:ok, root, payload} <- self_verify(body),
         {:ok, _, sigs} <- parse_envelope(body),
         {:ok, before} <- era(previous),
         :ok <- step(before, shape(root), sigs, payload, root, previous),
         :ok <- newer(root, previous) do
      {:ok, root}
    end
  end

  defp step(:legacy, :legacy, sigs, payload, _root, previous),
    do: root_signed(:legacy, sigs, payload, previous, "the previous root role")

  defp step(:tiered, :tiered, sigs, payload, _root, previous),
    do: root_signed(:tiered, sigs, payload, previous, "the previous root role")

  defp step(:legacy, :tiered, sigs, payload, root, previous) do
    with :ok <- root_signed(:legacy, sigs, payload, root, "its own root role, unprefixed") do
      root_signed(:legacy, sigs, payload, previous, "the previous root role")
    end
  end

  defp step(:tiered, :legacy, _sigs, _payload, _root, _previous),
    do: {:error, "a legacy root never follows a tiered one"}

  # Over the root prefix for a tiered root, the raw payload for a legacy one.
  defp root_signed(era, sigs, payload, signer, what) do
    with {:ok, keys, threshold} <- root_role(era, signer),
         :ok <- if(era == :tiered, do: capped(sigs, "more than 16 signatures"), else: :ok) do
      meets(valid_keyids(sigs, root_prefix(era) <> payload, keys), threshold, what)
    end
  end

  defp root_prefix(:tiered), do: @prefixes.root
  defp root_prefix(:legacy), do: ""

  defp root_role(:tiered, root), do: role(root, "root", [:ed25519, :p256])
  defp root_role(:legacy, root), do: role(root, "root", [:ed25519])

  @doc false
  # The root's shape: `:tiered`, `:legacy` or `:shapeless`.
  @spec shape(term()) :: :tiered | :legacy | :shapeless
  def shape(%{"roles" => roles}) when is_map(roles) do
    case {Map.has_key?(roles, "intermediate"), Map.has_key?(roles, "batch")} do
      {true, false} -> :tiered
      {false, true} -> :legacy
      _ -> :shapeless
    end
  end

  def shape(_root), do: :shapeless

  defp era(root) do
    case shape(root) do
      :shapeless -> {:error, "a root with both an intermediate and a batch role, or neither"}
      era -> {:ok, era}
    end
  end

  defp meets(valid, threshold, what) do
    if length(valid) >= threshold,
      do: :ok,
      else: {:error, "#{length(valid)} valid signatures under #{what}, threshold #{threshold}"}
  end

  defp newer(%{"version" => v}, %{"version" => p}) when is_integer(v) and is_integer(p) and v > p,
    do: :ok

  defp newer(_root, _previous), do: {:error, "version is not higher than the previous root's"}

  # root

  defp root_pin(cfg, pinned) do
    case {pinned, File.read(cfg.library_root_path)} do
      {{:ok, same}, {:ok, same}} ->
        result("root_pin", :pass, "#{cfg.root_path} equals #{cfg.library_root_path}")

      {{:ok, _}, {:ok, _}} ->
        result(
          "root_pin",
          :fail,
          "pinned root #{cfg.root_path} differs from the library's #{cfg.library_root_path}"
        )

      {{:error, r}, _} ->
        result("root_pin", :fail, "#{cfg.root_path}: #{:file.format_error(r)}")

      {_, {:error, r}} ->
        result("root_pin", :fail, "#{cfg.library_root_path}: #{:file.format_error(r)}")
    end
  end

  defp verify_root(path, {:error, r}, _now) do
    {[
       result("root_signature", :fail, "#{path}: #{:file.format_error(r)}"),
       result("root_expiry", :not_exercised, "no pinned root")
     ], nil}
  end

  defp verify_root(path, {:ok, body}, now) do
    with {:ok, payload, sigs} <- parse_envelope(body),
         {:ok, root} <- decode_object(payload),
         {:ok, era} <- era(root),
         {:ok, keys, threshold} <- root_role(era, root) do
      valid =
        if era == :tiered and length(sigs) > @max_signatures,
          do: [],
          else: valid_keyids(sigs, root_prefix(era) <> payload, keys)

      if length(valid) >= threshold do
        sig =
          result(
            "root_signature",
            :pass,
            "root version #{inspect(root["version"])} verifies under its own root role " <>
              "(#{length(valid)} of threshold #{threshold})"
          )

        {[sig, root_expiry(root, now)], root}
      else
        {[
           result(
             "root_signature",
             :fail,
             "#{path}: #{length(valid)} valid root-role signatures, threshold #{threshold}"
           ),
           result("root_expiry", :not_exercised, "the pinned root did not verify")
         ], nil}
      end
    else
      {:error, why} ->
        {[
           result("root_signature", :fail, "#{path}: #{why}"),
           result("root_expiry", :not_exercised, "the pinned root did not verify")
         ], nil}
    end
  end

  defp root_expiry(root, now) do
    case instant(root["expires"]) do
      {:ok, exp} ->
        if DateTime.compare(exp, now) == :gt,
          do: result("root_expiry", :pass, "expires #{DateTime.to_iso8601(exp)}"),
          else: result("root_expiry", :fail, "pinned root expired at #{DateTime.to_iso8601(exp)}")

      :error ->
        result(
          "root_expiry",
          :fail,
          "pinned root has no valid expires: #{inspect(root["expires"])}"
        )
    end
  end

  defp served_root(source, pinned, timeout_ms) do
    url = source <> "/root.json"
    {fetched, ms} = Result.timed(fn -> HTTP.get(url, timeout_ms) end)

    {class, detail} =
      case {fetched, pinned} do
        {{:ok, body}, {:ok, pin}} ->
          if same_json?(body, pin),
            do: {:pass, "#{url} matches the pinned root"},
            else: {:miss, "served root differs; pinned root used"}

        {{:ok, _}, {:error, _}} ->
          {:miss, "no pinned root to compare #{url} with"}

        {{:error, why}, _} ->
          {:miss, "served root unavailable (#{why}); pinned root used"}
      end

    result("served_root", class, detail, ms)
  end

  defp same_json?(a, b) do
    case {decode(a), decode(b)} do
      {{:ok, x}, {:ok, x}} -> true
      _ -> false
    end
  end

  # batch

  # `signer`: `{:legacy, root}` (the root's batch role, unprefixed) or
  # `{:tiered, root, list}` (the list's usable keys over the batch prefix,
  # threshold 1, at most 16 entries).
  defp batch_check(url, signer, now, timeout_ms) do
    {fetched, ms} = Result.timed(fn -> HTTP.get(url, timeout_ms) end)

    with {:fetch, {:ok, body}} <- {:fetch, fetched},
         {:envelope, {:ok, payload, sigs}} <- {:envelope, parse_envelope(body)},
         {:role, {:ok, keys, threshold, what}} <- {:role, batch_signers(signer)},
         {:cap, :ok} <- {:cap, batch_cap(signer, sigs)} do
      verdicts = Enum.map(sigs, &verdict(&1, batch_prefix(signer) <> payload, keys))
      sig = signature_result(verdicts, ms, what)
      valid = verdicts |> Enum.flat_map(fn {v, k} -> if v == :valid, do: [k], else: [] end)
      valid = Enum.uniq(valid)
      counted = "#{length(valid)} valid #{what} signatures, threshold #{threshold}"

      if length(valid) >= threshold do
        thr = result("batch_threshold", :pass, counted)
        {rest, info} = batch_payload(payload, root_of(signer), now)
        {[sig, thr | rest], info}
      else
        thr = result("batch_threshold", :fail, counted)
        {[sig, thr | not_exercised(Enum.drop(@batch_checks, 2), "batch threshold not met")], nil}
      end
    else
      {:fetch, {:error, why}} ->
        {[sig | rest], nil} = untrusted("batch unavailable: #{why}", ms)
        {[%{sig | cause: :unavailable} | rest], nil}

      {:envelope, {:error, why}} ->
        untrusted("batch envelope malformed: #{why}", ms)

      {:role, {:error, why}} ->
        untrusted("pinned root has no usable batch role: #{why}", ms)

      {:cap, {:error, why}} ->
        untrusted("batch signed by nothing: #{why}", ms)
    end
  end

  defp batch_signers({:legacy, root}) do
    with {:ok, keys, t} <- role(root, "batch", [:ed25519]), do: {:ok, keys, t, "batch-role"}
  end

  defp batch_signers({:tiered, _root, list}), do: {:ok, list.keys, 1, "signing-key"}

  defp batch_cap({:legacy, _root}, _sigs), do: :ok
  defp batch_cap({:tiered, _, _}, sigs), do: capped(sigs, "more than 16 signature entries")

  defp batch_prefix({:legacy, _root}), do: ""
  defp batch_prefix({:tiered, _, _}), do: @prefixes.batch

  defp root_of({:legacy, root}), do: root
  defp root_of({:tiered, root, _list}), do: root

  defp capped(sigs, why), do: if(length(sigs) > @max_signatures, do: {:error, why}, else: :ok)

  defp untrusted(why, ms) do
    {[result("batch_signature", :fail, why, ms) | not_exercised(tl(@batch_checks), why)], nil}
  end

  defp signature_result([], ms, _what),
    do: result("batch_signature", :fail, "batch carries no signatures", ms)

  defp signature_result(verdicts, ms, what) do
    valid = for {:valid, k} <- verdicts, do: short(k)
    bad = for {:invalid, k} <- verdicts, do: short(k)
    malformed = Enum.count(verdicts, &match?({:malformed, _}, &1))
    notes = signature_notes(verdicts, bad, malformed, what)

    cond do
      valid != [] and bad == [] and malformed == 0 ->
        detail = Enum.join(["valid signature by #{Enum.join(valid, ", ")}" | notes], "; ")
        result("batch_signature", :pass, detail, ms)

      valid == [] ->
        detail = Enum.join(["no valid signature from a #{what} key" | notes], "; ")
        result("batch_signature", :fail, detail, ms)

      true ->
        result("batch_signature", :fail, Enum.join(notes, "; "), ms)
    end
  end

  defp signature_notes(verdicts, bad, malformed, what) do
    unnamed = for {:unnamed, k} <- verdicts, do: short(k)

    named_by =
      if what == "batch-role",
        do: "the batch role",
        else: "the signing key list as an active key"

    Enum.reject(
      [
        bad != [] && "signature by #{Enum.join(bad, ", ")} does not verify",
        unnamed != [] && "signed by #{Enum.join(unnamed, ", ")}: not named by #{named_by}",
        malformed > 0 && "#{malformed} malformed signature entries"
      ],
      &(&1 == false)
    )
  end

  defp batch_payload(payload, root, now) do
    case batch_fields(payload) do
      {:ok, b} ->
        fmt =
          result(
            "batch_format",
            :pass,
            "sequence #{b.sequence}, #{map_size(b.manifests)} manifests"
          )

        info = %{
          sequence: b.sequence,
          issued: b.issued,
          expires: b.expires,
          root_version: root["version"],
          manifests: b.manifests,
          documents: b.documents
        }

        {[fmt, expiry(b, now), freshness(b, now), lifetime(b)], info}

      {:error, why} ->
        {[
           result("batch_format", :fail, "batch payload malformed: #{why}")
           | not_exercised(Enum.drop(@batch_checks, 3), "batch payload malformed")
         ], nil}
    end
  end

  defp batch_fields(payload) do
    with {:ok, m} <- decode_object(payload),
         :ok <- field(m["version"] == 1, "version is not 1"),
         :ok <- field(is_integer(m["sequence"]), "sequence is not an integer"),
         {:ok, issued} <- instant_field(m["issued"], "issued"),
         {:ok, expires} <- instant_field(m["expires"], "expires"),
         :ok <- sha_map(m["manifests"], "manifests"),
         :ok <-
           field(
             not Map.has_key?(m, "manifests_v2"),
             "carries manifests_v2: a portal before the single manifest format"
           ) do
      {:ok,
       %{
         sequence: m["sequence"],
         issued: issued,
         expires: expires,
         manifests: m["manifests"],
         documents: documents(m)
       }}
    end
  end

  # The by-sha documents the batch names, which the client reads besides
  # the manifests: the systems table and the release index's shards and
  # definer sets. One of another shape is left out, as the client ignores it.
  defp documents(m) do
    systems = if sha?(m["systems"]), do: ["systems/by-sha/#{m["systems"]}.json"], else: []

    index =
      case m["release_index"] do
        %{"shards" => shards, "modules" => modules} when is_map(shards) and is_map(modules) ->
          for sha <- Map.values(shards) ++ Map.values(modules),
              sha?(sha),
              uniq: true,
              do: "release-index/by-sha/#{sha}.json"

        _ ->
          []
      end

    systems ++ Enum.sort(index)
  end

  defp sha?(v), do: is_binary(v) and v =~ ~r/\A[0-9a-f]{64}\z/

  defp field(true, _), do: :ok
  defp field(false, why), do: {:error, why}

  defp instant_field(v, name) do
    case instant(v) do
      {:ok, dt} -> {:ok, dt}
      :error -> {:error, "#{name} is not an ISO 8601 instant: #{inspect(v)}"}
    end
  end

  defp sha_map(m, name) when is_map(m) do
    bad =
      Enum.reject(m, fn {k, v} ->
        is_binary(k) and is_binary(v) and v =~ ~r/\A[0-9a-f]{64}\z/
      end)

    case bad do
      [] -> :ok
      [{k, v} | _] -> {:error, "#{name}[#{inspect(k)}] is not a sha256: #{inspect(v)}"}
    end
  end

  defp sha_map(_, name), do: {:error, "#{name} is not an object"}

  defp expiry(b, now) do
    exp = DateTime.to_iso8601(b.expires)

    if DateTime.compare(b.expires, now) == :gt,
      do: result("batch_expiry", :pass, "expires #{exp}"),
      else: result("batch_expiry", :fail, "batch expired at #{exp}")
  end

  defp freshness(b, now) do
    age = DateTime.diff(now, b.issued, :microsecond)
    issued = DateTime.to_iso8601(b.issued)

    cond do
      -age > @max_future_us ->
        result(
          "batch_freshness",
          :fail,
          "batch issued #{issued} is more than 300 s ahead of this clock"
        )

      age > @max_age_us ->
        result("batch_freshness", :fail, "batch issued #{issued}, more than 24 h ago")

      true ->
        result("batch_freshness", :pass, "issued #{issued} (#{div(age, 1_000_000)} s ago)")
    end
  end

  defp lifetime(b) do
    life = DateTime.diff(b.expires, b.issued, :microsecond)
    detail = "issued #{DateTime.to_iso8601(b.issued)}, expires #{DateTime.to_iso8601(b.expires)}"

    cond do
      life <= 0 ->
        result("batch_lifetime", :fail, "expires is not after issued: #{detail}")

      life > @max_lifetime_us ->
        result(
          "batch_lifetime",
          :fail,
          "lifetime #{div(life, 1_000_000)} s is over the portal's 24 h: #{detail}"
        )

      true ->
        result("batch_lifetime", :pass, "#{div(life, 1_000_000)} s: #{detail}")
    end
  end

  # envelope and keys

  @doc """
  One envelope (bytes) under `prefix` (one of the four, or `{:kind,
  "batch"}` and the like) by the key entries `entries` (each with its
  `keyid`) to `threshold`: at most 16 entries, distinct valid keyids.
  `{:ok, payload, signers}`. For the vectors shared with the client.
  """
  @spec verify_envelope(binary(), binary() | {:kind, String.t()}, [map()], pos_integer()) ::
          {:ok, binary(), [String.t()]} | {:error, String.t()}
  def verify_envelope(body, {:kind, kind}, entries, threshold) do
    case Enum.find(@prefixes, fn {k, _} -> Atom.to_string(k) == kind end) do
      {_, prefix} -> verify_envelope(body, prefix, entries, threshold)
      nil -> {:error, "unknown kind #{inspect(kind)}"}
    end
  end

  def verify_envelope(body, prefix, entries, threshold)
      when is_binary(body) and is_list(entries) and is_integer(threshold) and threshold > 0 do
    keys =
      for %{"keyid" => id} = e <- entries,
          is_binary(id),
          {:ok, key} <- [key_of(e, id, [:ed25519, :p256])],
          into: %{},
          do: {id, key}

    with true <- prefix in Map.values(@prefixes) || {:error, "unknown prefix"},
         {:ok, payload, sigs} <- parse_envelope(body),
         :ok <- capped(sigs, "more than 16 signatures"),
         signers = valid_keyids(sigs, prefix <> payload, keys),
         :ok <- meets(signers, threshold, "the given keys") do
      {:ok, payload, signers}
    end
  end

  defp parse_envelope(body) do
    with {:ok, %{"payload" => p, "signatures" => sigs}} when is_binary(p) and is_list(sigs) <-
           decode(body),
         {:ok, payload} <- b64(p) do
      {:ok, payload, sigs}
    else
      {:ok, _} -> {:error, "not an envelope object with payload and signatures"}
      :error -> {:error, "payload is not base64url"}
      {:error, why} -> {:error, why}
    end
  end

  # {:ok, %{keyid => key}, threshold}: only keys of `types` whose id names
  # their public bytes.
  defp role(root, name, types) do
    case get_in_map(root, ["roles", name]) do
      %{"keyids" => ids, "threshold" => t} when is_list(ids) and is_integer(t) and t > 0 ->
        keys = root["keys"]

        resolved =
          for id <- ids,
              is_binary(id),
              is_map(keys),
              {:ok, key} <- [key_of(keys[id], id, types)],
              into: %{},
              do: {id, key}

        {:ok, resolved, t}

      _ ->
        {:error, "role #{name} missing or malformed"}
    end
  end

  # A key another role names is no intermediate key.
  defp intermediate_role(root) do
    with {:ok, keys, t} <- role(root, "intermediate", [:ed25519, :p256]) do
      {:ok, Map.drop(keys, role_keyids_except(root, "intermediate")), t}
    end
  end

  defp role_keyids_except(root, except) do
    case get_in_map(root, ["roles"]) do
      roles when is_map(roles) ->
        for {name, %{"keyids" => ids}} <- roles,
            name != except,
            is_list(ids),
            id <- ids,
            is_binary(id),
            do: id

      _ ->
        []
    end
  end

  # Ed25519: 32 raw bytes, keyid their sha256. P-256: the 91-byte DER
  # SubjectPublicKeyInfo with the fixed header and an uncompressed point,
  # keyid its sha256.
  defp key_of(%{"type" => "ed25519", "public" => pub}, id, types) when is_binary(pub) do
    with true <- :ed25519 in types,
         {:ok, raw} <- b64(pub),
         32 <- byte_size(raw),
         ^id <- sha256_hex(raw),
         true <- ed25519_point?(raw) do
      {:ok, {:ed25519, raw}}
    else
      _ -> :error
    end
  end

  defp key_of(%{"type" => "ecdsa-p256-sha256", "public" => pub}, id, types) when is_binary(pub) do
    with true <- :p256 in types,
         {:ok, <<@spki_header::binary, 4, _::binary-size(64)>> = der} <- b64(pub),
         ^id <- sha256_hex(der) do
      {:ok, {:p256, binary_part(der, 26, 65)}}
    else
      _ -> :error
    end
  end

  defp key_of(_entry, _id, _types), do: :error

  # Canonical y, a point on the curve, not of small order.
  defp ed25519_point?(<<n::little-size(256)>>) do
    y = Bitwise.band(n, 2 ** 255 - 1)
    y < @ed_p and y not in @ed_small_order and ed25519_x?(y)
  end

  # x^2 = (y^2 - 1) / (d y^2 + 1) must be a square mod p (Euler's criterion).
  defp ed25519_x?(y) do
    y2 = rem(y * y, @ed_p)
    den = rem(@ed_d * y2 + 1, @ed_p)
    x2 = rem(Integer.mod(y2 - 1, @ed_p) * ed_pow(den, @ed_p - 2), @ed_p)
    den != 0 and (x2 == 0 or ed_pow(x2, div(@ed_p - 1, 2)) == 1)
  end

  defp ed_pow(base, exp), do: :binary.decode_unsigned(:crypto.mod_pow(base, exp, @ed_p))

  defp get_in_map(m, [k | rest]) when is_map(m), do: get_in_map(m[k], rest)
  defp get_in_map(v, []), do: v
  defp get_in_map(_, _), do: nil

  # `message` is what was signed: the kind's prefix (none for a legacy
  # root) and the payload.
  defp valid_keyids(sigs, message, keys) do
    for({:valid, k} <- Enum.map(sigs, &verdict(&1, message, keys)), do: k) |> Enum.uniq()
  end

  defp verdict(%{"keyid" => kid, "sig" => sig}, message, keys)
       when is_binary(kid) and is_binary(sig) do
    case keys do
      %{^kid => key} ->
        with {:ok, raw} <- b64(sig),
             true <- signature_ok?(key, message, raw) do
          {:valid, kid}
        else
          _ -> {:invalid, kid}
        end

      _ ->
        {:unnamed, kid}
    end
  end

  defp verdict(_, _, _), do: {:malformed, nil}

  defp signature_ok?({:ed25519, pub}, message, sig) when byte_size(sig) == 64,
    do: :crypto.verify(:eddsa, :none, message, sig, [pub, :ed25519])

  # Any DER length up to 72 bytes: a short r or s gives 70 or 71.
  defp signature_ok?({:p256, point}, message, sig) when byte_size(sig) in 8..72 do
    :crypto.verify(:ecdsa, :sha256, message, sig, [point, :secp256r1])
  rescue
    _ -> false
  end

  defp signature_ok?(_key, _message, _sig), do: false

  defp b64(s), do: Base.url_decode64(s, padding: false)

  defp sha256_hex(bin), do: Base.encode16(:crypto.hash(:sha256, bin), case: :lower)

  defp short(kid), do: String.slice(kid, 0, 12)

  defp decode(bin) do
    case JSON.decode(bin) do
      {:ok, v} -> {:ok, v}
      {:error, _} -> {:error, "not JSON"}
    end
  end

  defp decode_object(bin) do
    case decode(bin) do
      {:ok, m} when is_map(m) -> {:ok, m}
      {:ok, _} -> {:error, "not a JSON object"}
      error -> error
    end
  end

  defp instant(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  defp instant(_), do: :error

  defp not_exercised(checks, why), do: Enum.map(checks, &result(&1, :not_exercised, why))

  defp result(check, class, detail, ms \\ 0),
    do: %Result{step: :trust, check: check, class: class, detail: detail, ms: ms}
end
