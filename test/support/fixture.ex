# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Fixture do
  @moduledoc false
  # A fake signed precompiled source: keys, root, batch, manifests and files
  # kept in an Agent that Precompiled.TestServer serves under /precompiled.

  alias Precompiled.TestKeys
  alias Precompiled.Trust.Envelope

  @spec start_link() :: {:ok, pid()} | {:error, term()}
  def start_link(), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  @doc """
  A source of the tiered shape: an Ed25519 root key, a P-256 intermediate
  key and a P-256 signing key (`key`), the root (`root_version`, default 1;
  `root_expires`; `offline_key: true` adds an offline role) signed over the
  root prefix, and a signing key list version 1 naming `key` active, served
  at keys/signing.json.
  """
  @spec new(String.t(), keyword()) :: map()
  def new(tmp_dir, opts \\ []) do
    root_key = TestKeys.new(:ed25519)
    intermediate = TestKeys.new(:p256)
    signing = TestKeys.new(:p256)
    offline_key = if Keyword.get(opts, :offline_key, false), do: TestKeys.new(:ed25519)
    expires = Keyword.get(opts, :root_expires, "2030-01-01T00:00:00Z")
    version = Keyword.get(opts, :root_version, 1)
    reset()
    put(:intermediate, intermediate)
    root = root_payload(root_key.keyid, root_key.public, expires, version, offline_key)
    root_env = sign(root, [root_key], :root)
    root_path = Path.join(tmp_dir, "root.json")
    File.write!(root_path, :json.encode(root_env))
    put(:root, root_env)

    fixture = %{
      key: signing,
      root_key: root_key,
      intermediate: intermediate,
      root_env: root_env,
      root_path: root_path,
      offline_key: offline_key
    }

    Map.put(fixture, :list_env, publish_signing_keys(fixture, [{signing, "active"}], version: 1))
  end

  @doc """
  Serves a signing key list the fixture's intermediate key signed
  (`signers:` overrides) at keys/signing.json and returns its bytes.
  `keys`: `[{key, status}]`; opts `version`, `issued`, `expires`
  (DateTimes), `extra` (fields merged into the payload).
  """
  @spec publish_signing_keys(map(), [{map(), String.t()}], keyword()) :: binary()
  def publish_signing_keys(fixture, keys, opts \\ []) do
    body = signing_keys(fixture, keys, opts)
    put(:signing_keys, body)
    body
  end

  @doc "A signing key list's envelope bytes, as `publish_signing_keys/3` builds them, not served."
  @spec signing_keys(map(), [{map(), String.t()}], keyword()) :: binary()
  def signing_keys(fixture, keys, opts \\ []) do
    now = DateTime.utc_now()

    TestKeys.list_envelope(
      %{
        version: Keyword.get(opts, :version, 1),
        issued: Keyword.get(opts, :issued, DateTime.add(now, -60)),
        expires: Keyword.get(opts, :expires, DateTime.add(now, 30 * 86_400)),
        keys: keys,
        extra: Keyword.get(opts, :extra, %{})
      },
      Keyword.get(opts, :signers, [fixture.intermediate])
    )
  end

  @doc "keys/signing.json answers 404 from now on."
  @spec withdraw_signing_keys(map()) :: :ok
  def withdraw_signing_keys(_fixture), do: put(:signing_keys, nil)

  @doc """
  The payload bytes of a root of the tiered shape: `keyid`/`public` (an
  Ed25519 key) is the one root key, the intermediate role names the
  fixture's intermediate key (`opts[:intermediate]`, a TestKeys key,
  overrides it), and `offline_key`, when given, is the one key of an
  `offline` role. From version 2 it carries an `issued` a year before
  `expires`.
  """
  @spec root_payload(String.t(), binary(), String.t(), pos_integer(), map() | nil, keyword()) ::
          binary()
  def root_payload(keyid, public, expires, version, offline_key \\ nil, opts \\ []) do
    root_key = %{keyid: keyid, entry: %{"type" => "ed25519", "public" => b64(public)}}
    intermediate = Keyword.get(opts, :intermediate) || get(:intermediate) || TestKeys.new(:p256)
    offline = if offline_key, do: [key(offline_key)], else: []
    split_root_payload([root_key], [intermediate], offline, expires, version, opts)
  end

  defp issued_for(expires) do
    case DateTime.from_iso8601(expires) do
      {:ok, dt, _} -> dt |> DateTime.add(-365, :day) |> DateTime.to_iso8601()
      _ -> expires
    end
  end

  @doc "An ISO 8601 instant a year from now: the expiry of a root that must chain (version 2 and up)."
  @spec in_a_year() :: String.t()
  def in_a_year(),
    do:
      DateTime.utc_now()
      |> DateTime.add(365, :day)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

  @doc """
  A root of the tiered shape: `root`, `intermediate` and `offline` key lists
  (TestKeys keys, or `%{keyid, public}` Ed25519 maps; `offline` may be
  `[]`), threshold 1 each, and from version 2 an `issued` a year before
  `expires` (`opts[:issued]` overrides it; `opts[:min]` sets
  `min_signing_keys_version`).
  """
  @spec split_root_payload([map()], [map()], [map()], String.t(), pos_integer(), keyword()) ::
          binary()
  def split_root_payload(root, intermediate, offline, expires, version, opts \\ []) do
    [root, intermediate, offline] =
      Enum.map([root, intermediate, offline], &Enum.map(&1, fn k -> key(k) end))

    role = &%{"keyids" => Enum.map(&1, fn k -> k.keyid end), "threshold" => 1}
    roles = %{"root" => role.(root), "intermediate" => role.(intermediate)}
    roles = if offline == [], do: roles, else: Map.put(roles, "offline", role.(offline))

    doc = %{
      "version" => version,
      "expires" => expires,
      "keys" => Map.new(root ++ intermediate ++ offline, &{&1.keyid, &1.entry}),
      "roles" => roles
    }

    doc =
      if version >= 2,
        do: Map.put(doc, "issued", Keyword.get(opts, :issued, issued_for(expires))),
        else: doc

    doc = if m = opts[:min], do: Map.put(doc, "min_signing_keys_version", m), else: doc
    :json.encode(doc) |> IO.iodata_to_binary()
  end

  # A TestKeys key, or an Ed25519 `%{keyid, public, private}` map made into one.
  defp key(%{entry: _} = k), do: k

  defp key(%{keyid: id, public: pub} = k),
    do:
      k
      |> Map.put_new(:type, "ed25519")
      |> Map.put(:entry, %{"type" => "ed25519", "public" => b64(pub)})
      |> Map.put(:keyid, id)

  # A bundle's offline.json: `packages` (name => manifest sha) signed by
  # `opts[:signers]`, the fixture's offline key by default. `opts[:extra]`
  # adds fields to the document.
  @spec offline_document(map(), map(), keyword()) :: binary()
  def offline_document(fixture, packages, opts \\ []) do
    fixture
    |> offline_payload(packages, opts)
    |> sign(Keyword.get(opts, :signers) || [fixture.offline_key], :offline)
    |> :json.encode()
    |> IO.iodata_to_binary()
  end

  @doc "The payload bytes `offline_document/3` signs (opts `sequence`, `extra`)."
  @spec offline_payload(map(), map(), keyword()) :: binary()
  def offline_payload(_fixture, packages, opts \\ []) do
    %{
      "version" => 1,
      "kind" => "offline",
      "sequence" => Keyword.get(opts, :sequence, 1),
      "issued" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "manifests" => packages
    }
    |> Map.merge(Keyword.get(opts, :extra, %{}))
    |> :json.encode()
    |> IO.iodata_to_binary()
  end

  @spec serve_root(map(), map()) :: map()
  def serve_root(fixture, root_env), do: put(:root, root_env) && fixture

  @doc "Serves each envelope of `roots` (version => envelope map) at /precompiled/roots/<version>.json."
  @spec serve_roots(map(), %{pos_integer() => map()}) :: map()
  def serve_roots(fixture, roots), do: put(:roots, roots) && fixture

  # Rotates the served root to a freshly generated root key, co-signed by
  # the fixture's original root key so it chains from whatever root the
  # caller already trusts. The intermediate role stays the fixture's
  # (`opts[:intermediate]` overrides it). Returns the new root key, in case
  # a test needs it for a further rotation.
  @spec rotate_root(map(), keyword()) :: map()
  def rotate_root(fixture, opts) do
    version = Keyword.fetch!(opts, :version)
    expires = Keyword.get(opts, :expires, in_a_year())
    k2 = TestKeys.new(:ed25519)
    root = root_payload(k2.keyid, k2.public, expires, version, nil, opts)
    serve_root(fixture, sign(root, [fixture.root_key, k2], :root))
    k2
  end

  # Stores each package as a manifest document (`"format": 3` unless it
  # names its own, or as given with `raw: true`) under :manifests, named by
  # the batch's "manifests" map. `merge: true` names every manifest
  # published so far in the batch, so a second `publish/3` call adds
  # packages beside an earlier call's.
  @spec publish(map(), map(), keyword()) :: map()
  def publish(fixture, packages, opts \\ []) do
    raw? = Keyword.get(opts, :raw, false)

    hashes =
      Map.new(packages, fn {name, manifest} ->
        doc = if raw?, do: manifest, else: Map.put_new(manifest, "format", 3)
        bytes = doc |> :json.encode() |> IO.iodata_to_binary()
        put_in_map(:manifests, name, bytes)
        {name, sha(bytes)}
      end)

    named = if Keyword.get(opts, :merge, false), do: published_hashes(), else: hashes
    maps = %{"manifests" => named}

    payload =
      %{
        "version" => 1,
        "sequence" => Keyword.get(opts, :sequence, 1),
        "issued" => Keyword.get(opts, :issued, DateTime.utc_now() |> DateTime.to_iso8601()),
        "expires" =>
          Keyword.get(
            opts,
            :expires,
            DateTime.utc_now() |> DateTime.add(7 * 86_400, :second) |> DateTime.to_iso8601()
          )
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.merge(maps)
      |> Map.merge(Keyword.get(opts, :batch_extra, %{}))
      |> :json.encode()
      |> IO.iodata_to_binary()

    put(:batch, sign(payload, Keyword.get(opts, :signers, [fixture.key]), :batch))
    fixture
  end

  # The source has no batch to serve: batch.json answers 503.
  @doc """
  A hand-built Match ctx in which Mix loads every lock entry from Hex as
  locked (0.9.1's closure source rule), unless it names its own
  `:dep_sources`, and, unless it names its own `:env_closure` (nil
  included), loads the package's closure as a Mix project does: the deps
  each lock entry declares that the lock holds, transitively, from the
  ctx's `lock_entry` for the package itself (Env.closure/2 over that tree).
  """
  @spec from_hex(map()) :: map()
  def from_hex(ctx) do
    ctx =
      if Map.get(ctx, :dep_sources) == nil,
        do: Map.put(ctx, :dep_sources, Map.get(ctx, :lock, %{})),
        else: ctx

    if Map.has_key?(ctx, :env_closure),
      do: ctx,
      else: Map.put(ctx, :env_closure, lock_closure(ctx))
  end

  defp lock_closure(%{name: name, lock: lock, lock_entry: entry}) when is_map(lock) do
    app = String.to_atom(name)

    tree =
      lock
      |> Map.new(fn {dep, e} -> {dep, lock_children(e, lock)} end)
      |> Map.put(app, lock_children(entry, lock))

    Precompiled.Env.closure(tree, app)
  end

  defp lock_closure(_ctx), do: nil

  defp lock_children({:hex, _, _, _, _, declared, _, _}, lock) when is_list(declared),
    do: for({dep, _req, _opts} <- declared, Map.has_key?(lock, dep), do: dep)

  defp lock_children(_entry, _lock), do: []

  @doc """
  The OTP release a build made on this VM records as its compiler's
  (`build.otp_compiler`): this VM's own (`Precompiled.OtpFloor`).
  """
  @spec otp_compiler() :: String.t()
  def otp_compiler(), do: Precompiled.OtpFloor.running_otp() || raise("OTP_VERSION unreadable")

  @spec withdraw_batch() :: :ok
  def withdraw_batch(), do: put(:batch, nil)

  @spec file(map(), binary()) :: String.t()
  def file(_fixture, bytes) do
    s = sha(bytes)
    put_in_map(:files, s, bytes)
    s
  end

  # A systems document served at systems/by-sha/<sha>.json: under its own
  # sha, or under `sha` when given (bytes that do not hash to their name).
  @spec systems(binary(), String.t() | nil) :: String.t()
  def systems(bytes, sha \\ nil) do
    s = sha || sha(bytes)
    put_in_map(:systems, s, bytes)
    s
  end

  # 0.10.0 (S10 round 5): a release index for a batch's `release_index`.
  # `read` is `%{package => [[version, outer checksum]]}` (the read releases,
  # each with the outer checksum of the tarball the portal read, sharded as
  # the portal shards them), `definers` is `%{module => %{package =>
  # [version]}}`.
  # Each document is served at release-index/by-sha/<sha>.json; returns the
  # batch's `release_index` object.
  @spec release_index(map(), map()) :: map()
  def release_index(read, definers) do
    shards =
      read
      |> Enum.group_by(fn {pkg, _} -> Precompiled.Check.release_shard(pkg) end)
      |> Map.new(fn {shard, pkgs} ->
        {shard, release_doc(%{"format" => 1, "shard" => shard, "read" => Map.new(pkgs)})}
      end)

    modules =
      Map.new(definers, fn {module, set} ->
        {module, release_doc(%{"format" => 1, "module" => module, "definers" => set})}
      end)

    %{"format" => 1, "shards" => shards, "modules" => modules}
  end

  defp release_doc(doc) do
    bytes = doc |> :json.encode() |> IO.iodata_to_binary()
    s = sha(bytes)
    put_in_map(:release_docs, s, bytes)
    s
  end

  @spec tamper_manifest(map(), String.t()) :: :ok
  def tamper_manifest(_fixture, name) do
    if Agent.get(__MODULE__, &get_in(&1, [:manifests, name])) == nil,
      do: raise(ArgumentError, "no manifest #{name} to tamper")

    Agent.update(__MODULE__, fn st ->
      update_in(st, [:manifests, name], fn <<c, rest::binary>> -> <<c + 1, rest::binary>> end)
    end)
  end

  @doc """
  An envelope map over `payload`, each of `keys` signing over the prefix of
  `kind` (`:root`, `:signing_keys`, `:batch`, `:offline`).
  """
  @spec sign(iodata(), [map()], atom()) :: map()
  def sign(payload, keys, kind) do
    keys = Enum.map(keys, &key/1)
    TestKeys.envelope(IO.iodata_to_binary(payload), Envelope.prefix(kind), keys)
  end

  @spec record(map()) :: :ok
  def record(req),
    do: Agent.update(__MODULE__, &Map.update(&1, :requests, [req], fn l -> [req | l] end))

  @spec requests() :: [map()]
  def requests(), do: Agent.get(__MODULE__, &(Map.get(&1, :requests, []) |> Enum.reverse()))

  @spec clear_requests() :: :ok
  def clear_requests(), do: Agent.update(__MODULE__, &Map.put(&1, :requests, []))

  @spec requests_to(String.t()) :: non_neg_integer()
  def requests_to(path), do: Enum.count(requests(), &(&1.path == path))

  # The answers `path` gives, one per request, before it serves as usual:
  # a status, or {status, headers}. [502] is a server that fails once.
  @spec fail_next(String.t(), [pos_integer() | {pos_integer(), [{String.t(), String.t()}]}]) ::
          :ok
  def fail_next(path, answers) do
    Agent.update(__MODULE__, fn state ->
      Map.update(state, :failures, %{path => answers}, &Map.put(&1, path, answers))
    end)
  end

  @spec take_failure(String.t()) :: {pos_integer(), [{String.t(), String.t()}]} | nil
  def take_failure(path) do
    Agent.get_and_update(__MODULE__, fn state ->
      case get_in(state, [:failures, path]) do
        [{status, headers} | rest] -> {{status, headers}, put_in(state, [:failures, path], rest)}
        [status | rest] -> {{status, []}, put_in(state, [:failures, path], rest)}
        _ -> {nil, state}
      end
    end)
  end

  # Miss reports POSTed to the fixture server, oldest first, and the answer
  # it gives them.
  @default_report_response {201, ~s({"id":"5b2c6f0e-8d1a-4c39-9a57-2f0f3f0f9b11"})}

  @spec report_posts() :: [map()]
  def report_posts(), do: get(:report_posts) || []

  @spec record_report_post(map()) :: :ok
  def record_report_post(post), do: put(:report_posts, report_posts() ++ [post])

  @spec set_report_response({pos_integer(), binary()} | nil) :: :ok
  def set_report_response(response), do: put(:report_response, response)

  @spec report_response() :: {pos_integer(), binary()}
  def report_response(), do: get(:report_response) || @default_report_response

  @spec clear_reports() :: :ok
  def clear_reports() do
    put(:report_posts, [])
    put(:report_response, nil)
  end

  # false: root and batch are served without an ETag and never as 304, as
  # the production portal did until it learned If-None-Match.
  @spec set_etags(boolean()) :: :ok
  def set_etags(on?), do: put(:etags, on?)

  # Every file and manifest the listener on `port` serves has its first
  # byte flipped: a CDN serving wrong bytes. nil turns it off.
  @spec corrupt_port(pos_integer() | nil) :: :ok
  def corrupt_port(port), do: put(:corrupt_port, port)

  @spec get(atom()) :: term()
  def get(key), do: Agent.get(__MODULE__, &Map.get(&1, key))

  @spec sha(binary()) :: String.t()
  def sha(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  @spec b64(binary()) :: String.t()
  def b64(bin), do: Base.url_encode64(bin, padding: false)

  @spec base_url() :: String.t()
  def base_url(), do: "http://127.0.0.1:#{Precompiled.TestServer.port()}/precompiled"

  @spec reset() :: :ok
  defp reset(),
    do:
      Agent.update(__MODULE__, fn _ ->
        %{manifests: %{}, files: %{}, systems: %{}, release_docs: %{}}
      end)

  @spec put(atom(), term()) :: :ok
  defp put(k, v), do: Agent.update(__MODULE__, &Map.put(&1, k, v))

  @spec put_in_map(atom(), term(), term()) :: :ok
  def put_in_map(k, key, v), do: Agent.update(__MODULE__, &put_in(&1, [k, key], v))

  defp published_hashes() do
    Agent.get(__MODULE__, &Map.get(&1, :manifests, %{}))
    |> Map.new(fn {name, bytes} -> {name, sha(bytes)} end)
  end
end
