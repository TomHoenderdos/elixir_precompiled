# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.TestKey do
  @moduledoc """
  Layer 2: a portal of our own, signed with throwaway keys, so a
  conformance case can show the client inputs only a key holder could make
  (a compromised portal) and check how it handles them.

  `prepare/1` generates the keys in memory, once per run, and never writes
  one anywhere: Ed25519 root keys, P-256 intermediate keys `i1` and `i2`,
  P-256 signing keys `s1`, `s2` and `s3`, and the Ed25519 key `outside` no
  test root or list names. Their private halves live only inside the
  `sign` closure in the layer-2 snapshot (`inspect/1` shows a function, not
  its bytes); every public key, root document and list may be seen.
  Everything it writes goes under one private (`0700`) directory in the
  system tmp dir, which `cleanup/1` removes:

      trust/root-v1.json            the test root, version 1, tiered: root key
                                    `root`, intermediate key `i1`, threshold 1
      trust/root-threshold-2.json   another test root: root key `t2_root`,
                                    intermediate keys `i1` and `i2`, threshold 2
      trust/root-v1-expired.json    the test root v1's keys, expired a month ago
      trust/root-root-threshold-2.json
                                    a test root whose root role needs 2 of
                                    `ra`, `rb`, `rc`; intermediate key `i1`
      trust/root-shared-v2.json     `shared_v2` (below) as a shipped root: a
                                    later client release
      trust/root-keychange-v3.json  `keychange_v3` (below) as a shipped root
      snapshot/                     the real snapshot's manifests and files
                                    (hard links, or copies), `root.json` the
                                    test root v1, `keys/signing.json` the list
                                    `:l1`, and `batch.json` (and
                                    `batches/<n>.json`) the real batch's payload,
                                    byte for byte, signed by `s1` instead
      snapshot/roots/{1,2,3,4}.json the test root v1, `chain_v2`, `chain_v3` and
                                    `keychange_v4`
      snapshot/forged/<kind>.json   the manifests `ChainTest.Mirror.Forge` serves,
                                    with the extra files they name under `files/`

  Every test root is of the tiered shape (an `intermediate` role, no `batch`
  role) and signed over `precompiled-root\\n`; a list over
  `precompiled-signing-keys\\n`, a batch over `precompiled-batch\\n`.

  It also holds two version-2 roots, as JSON envelopes: `rotated_v2` (root
  key `rotated_root`, intermediate key `i2`, signed by `root` and
  `rotated_root`: a rotation the client must adopt) and `unchained_v2`
  (root key `unchained`, intermediate key `i2`, signed by that key alone:
  not by v1's root key, T7).

  `roots` holds the test roots a root-chain transform serves
  (`root_chain_names/0`, `ChainTest.Mirror.TestRoots`), each a version 2 or
  3 with `issued`: `rotated_v2`, `unchained_v2`, `expired_v2` (expired a
  month ago, signed by `root`), `long_v2` (signed by `root`, living 100
  years), `chain_v2` (root key `c2_root`, intermediate `i1`, signed by
  `root` and `c2_root`), `chain_v2_expired` (the same, expired), `chain_v3`
  (root key `c3_root`, intermediate `i2`, signed by `c2_root` and `c3_root`
  only), and `t12_one` and `t12_two` (a v2 under the root role `ra`, `rb`,
  `rc` with threshold 2, signed by `ra` alone, or by `ra` and `rb`). The
  intermediate rotation, each signed by `root`: `i_both_v2` (names `i1` and
  `i2`), `i2_only_v3` (names `i2`, `min_signing_keys_version` 2),
  `i2_only_v2` (a v2 naming `i2` only), `recovery_v2` (names `i2`,
  `min_signing_keys_version` 1,000,001) and `unprefixed_v2` (names `i2`,
  signed without the root prefix, T24). Two client releases sharing one
  home: `shared_v2` (root keys `root` and `r_new`, whose key id is above
  `root`'s, so both releases name the same state dir; intermediate `i1`;
  signed by both) and `shared_v3` (root key `r_new` only, intermediate
  `i2`, signed by `r_new` alone: it follows v2, never v1). A root key change
  at a shipped root: `keychange_v2` (root key `root`, `i1`), `keychange_v3`
  (`root` and `r_new`, `i1`, signed by both) and `keychange_v4` (`r_new`
  only, `i2`, signed by `r_new` alone). Every v2 and v3 but `chain_v2`,
  `i_both_v2`, `shared_v2`, `keychange_v2` and `keychange_v3` names `i2`, so
  only a client that adopted it verifies the list `:l_i2`. The snapshot's `root.json` stays v1, so a
  client walks only in a case that serves a newer root.

  `lists` holds the signing key lists (`list_names/0`, `list!/2`), each
  signed by `i1` unless named otherwise, issued an hour before the
  snapshot's batch and living 30 days unless named otherwise:

      :l1           version 1, s1 active
      :l2           version 2, s1 and s2 active
      :l3           version 3, s2 active, s1 revoked
      :l2_conflict  version 2, another payload than :l2
      :l_expired    version 4, s1 active, expired an hour ago
      :l_far        version 4, s1 active, expiring 36 days from now
      :l_root_key   version 4, `root`, `i1` and s1 active
      :l_big        version 4, s1 active, over 65,536 bytes
      :l_i2         version 4, s1 active, signed by `i2`
      :l_i1_high    version 1,000,000, s3 active
      :l_i2_recovered
                    version 1,000,001, s1 active, signed by `i2`
      :l_seventeen  :l1 with 16 junk signature entries added
      :l1_pair      :l1's payload signed by `i1` and `i2`
      :l1_twice     :l1's payload signed by `i1` twice

  Signers of a batch (`envelope/3`'s): `:s1`, `:s2`, `:s3`, `:outside` (a
  key no test list names, T2) and `:root_batch_signer` (one signature each
  by `root` and `i1` over the batch prefix, T21).

  The test-signed copy is checked by the harness's own `ChainTest.Trust`
  against the test root before any case uses it: the layer-2 control case
  (L2-T0) then shows that the client, pinned to the test root, accepts it
  as it does the real one.
  """

  alias ChainTest.{Mirror, Trust}
  alias ChainTest.Mirror.Forge

  @roots %{
    v1: "root-v1.json",
    threshold_2: "root-threshold-2.json",
    v1_expired: "root-v1-expired.json",
    root_threshold_2: "root-root-threshold-2.json",
    shared_v2: "root-shared-v2.json",
    keychange_v3: "root-keychange-v3.json"
  }
  @signers [:s1, :s2, :s3, :outside, :root_batch_signer]
  # A batch signer that stands for several keys, each signing once.
  @composite %{root_batch_signer: [:root, :i1]}
  @p256 [:i1, :i2, :s1, :s2, :s3]
  @ed25519 [
    :root,
    :rotated_root,
    :unchained,
    :t2_root,
    :c2_root,
    :c3_root,
    :ra,
    :rb,
    :rc,
    :outside
  ]
  @key_names @ed25519 ++ @p256
  @chain_roots [
    :rotated_v2,
    :unchained_v2,
    :expired_v2,
    :long_v2,
    :chain_v2,
    :chain_v2_expired,
    :chain_v3,
    :t12_one,
    :t12_two,
    :i_both_v2,
    :i2_only_v3,
    :i2_only_v2,
    :recovery_v2,
    :unprefixed_v2,
    :shared_v2,
    :shared_v3,
    :keychange_v2,
    :keychange_v3,
    :keychange_v4
  ]
  @lists [
    :l1,
    :l2,
    :l3,
    :l2_conflict,
    :l_expired,
    :l_far,
    :l_root_key,
    :l_big,
    :l_i2,
    :l_i1_high,
    :l_i2_recovered,
    :l_seventeen,
    :l1_pair,
    :l1_twice
  ]
  @prefixes %{
    root: "precompiled-root\n",
    signing_keys: "precompiled-signing-keys\n",
    batch: "precompiled-batch\n",
    offline: "precompiled-offline\n",
    none: ""
  }
  @spki_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")

  @typedoc "A signature's kind: the prefix it is made over (`:none`: the raw payload)."
  @type kind :: :root | :signing_keys | :batch | :offline | :none

  @typedoc "What a test-key case needs in memory: the signing closure, the roots and lists."
  @type test :: %{
          sign: (atom(), kind(), binary() -> map()),
          payload: binary(),
          rotated_v2: String.t(),
          unchained_v2: String.t(),
          roots: %{atom() => String.t()},
          lists: %{atom() => String.t()},
          named: %{atom() => String.t()},
          keyids: [String.t()]
        }

  @type t :: %{
          dir: Path.t(),
          snapshot: map(),
          roots: %{atom() => Path.t()},
          root_v1: map(),
          keyids: [String.t()]
        }

  @doc "The test roots a case may pin the client to (`client_config: %{root: {:test_root, name}}`)."
  @spec root_names() :: [atom()]
  def root_names(), do: Map.keys(@roots) |> Enum.sort()

  @doc "The test roots a root-chain transform may serve (`ChainTest.Mirror.TestRoots`)."
  @spec root_chain_names() :: [atom()]
  def root_chain_names(), do: @chain_roots

  @doc "The keys a test batch may be signed by."
  @spec signer_names() :: [atom()]
  def signer_names(), do: @signers

  @doc "The test signing key lists a transform or setup may serve (`list!/2`)."
  @spec list_names() :: [atom()]
  def list_names(), do: @lists

  @doc "The envelope bytes of the test signing key list `name`."
  @spec list!(test(), atom()) :: binary()
  def list!(%{lists: lists}, name) do
    case Map.fetch(lists, name) do
      {:ok, bytes} -> bytes
      :error -> raise ArgumentError, "no test signing key list #{inspect(name)}"
    end
  end

  @doc "The keyid of the test key `name`."
  @spec keyid(test(), atom()) :: String.t()
  def keyid(%{named: named}, name), do: Map.fetch!(named, name)

  @doc """
  Builds the layer-2 material for `snap` (a `ChainTest.Snapshot`; the
  fixture at `fixture_dir` names P5-path's dep, `ChainTest.Mirror.Forge`) and checks
  its batch with the harness's own trust checks against the test root; on
  any error nothing is left behind.
  """
  @spec prepare(map(), Path.t()) :: {:ok, t()} | {:error, String.t()}
  def prepare(snap, fixture_dir) do
    base = private_dir()

    try do
      with {:ok, l2} <- build(base, snap, fixture_dir),
           :ok <- verify(l2, snap) do
        {:ok, l2}
      else
        {:error, why} ->
          File.rm_rf(base)
          {:error, why}
      end
    rescue
      e ->
        File.rm_rf(base)
        {:error, "cannot prepare the test-key snapshot: " <> Exception.message(e)}
    end
  end

  @doc "Removes everything `prepare/1` wrote."
  @spec cleanup(t() | nil) :: :ok
  def cleanup(%{dir: dir}) do
    File.rm_rf(dir)
    :ok
  end

  def cleanup(_), do: :ok

  @doc """
  The envelope JSON over `payload`, one signature per signer in `signers`
  (repeats kept), each over `kind`'s prefix and the payload. A batch
  (`:batch`, the default) is signed only by `signer_names/0`; any other
  kind by any test key.
  """
  @spec envelope(test(), binary(), [atom()], kind()) :: String.t()
  def envelope(%{sign: sign}, payload, signers, kind \\ :batch)
      when is_binary(payload) and is_list(signers) do
    if kind == :batch and Enum.any?(signers, &(&1 not in @signers)),
      do: raise(ArgumentError, "no test batch signer among #{inspect(signers)}")

    JSON.encode!(%{
      "payload" => Base.url_encode64(payload, padding: false),
      "signatures" =>
        signers
        |> Enum.flat_map(&Map.get(@composite, &1, [&1]))
        |> Enum.map(&sign.(&1, kind, payload))
    })
  end

  @doc "The test material of a layer-2 snapshot; raises on a snapshot signed with the real root."
  @spec test!(map()) :: test()
  def test!(%{test: %{sign: sign} = test}) when is_function(sign, 3), do: test

  def test!(_snap),
    do: raise(ArgumentError, "a test-key transform or setup needs the layer-2 snapshot")

  @doc "The raw payload bytes of a signed envelope; raises when `bytes` is none."
  @spec payload!(binary()) :: binary()
  def payload!(bytes) do
    with {:ok, %{"payload" => p}} when is_binary(p) <- JSON.decode(bytes),
         {:ok, payload} <- Base.url_decode64(p, padding: false) do
      payload
    else
      _ -> raise ArgumentError, "not a signed envelope"
    end
  end

  # building

  defp private_dir() do
    rand = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join(Path.expand(System.tmp_dir!()), "chain_layer2-" <> rand)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    dir
  end

  defp build(base, snap, fixture_dir) do
    keys = Map.new(@key_names, &{&1, if(&1 in @p256, do: p256(), else: ed25519())})
    # Above `root`'s key id, so a root role of both keeps v1's state dir.
    keys = Map.put(keys, :r_new, ed25519_above(keyid(keys.root)))

    sign = signer(keys)
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    iso = &DateTime.to_iso8601/1
    expires = iso.(DateTime.add(now, 365, :day))
    past = iso.(DateTime.add(now, -30, :day))
    long = iso.(DateTime.add(now, 100 * 365, :day))
    issued_past = DateTime.add(now, -395, :day)

    v1 = root_doc(keys, 1, expires, [:root], [:i1], [:root], [])

    t2 =
      root_doc(keys, 1, expires, [:t2_root], [:i1, :i2], [:t2_root], intermediate_threshold: 2)

    v1_expired = root_doc(keys, 1, past, [:root], [:i1], [:root], [])

    root_t2 =
      root_doc(keys, 1, expires, [:ra, :rb, :rc], [:i1], [:ra, :rb], root_threshold: 2)

    rotated = root_doc(keys, 2, expires, [:rotated_root], [:i2], [:root, :rotated_root], [])
    unchained = root_doc(keys, 2, expires, [:unchained], [:i2], [:unchained], [])

    chain_roots = %{
      rotated_v2: rotated,
      unchained_v2: unchained,
      expired_v2:
        root_doc(keys, 2, past, [:rotated_root], [:i2], [:root, :rotated_root],
          issued: issued_past
        ),
      long_v2: root_doc(keys, 2, long, [:rotated_root], [:i2], [:root, :rotated_root], []),
      chain_v2: root_doc(keys, 2, expires, [:c2_root], [:i1], [:root, :c2_root], []),
      chain_v2_expired:
        root_doc(keys, 2, past, [:c2_root], [:i1], [:root, :c2_root], issued: issued_past),
      chain_v3: root_doc(keys, 3, expires, [:c3_root], [:i2], [:c2_root, :c3_root], []),
      t12_one: root_doc(keys, 2, expires, [:ra, :rb, :rc], [:i2], [:ra], root_threshold: 2),
      t12_two: root_doc(keys, 2, expires, [:ra, :rb, :rc], [:i2], [:ra, :rb], root_threshold: 2),
      i_both_v2: root_doc(keys, 2, expires, [:root], [:i1, :i2], [:root], []),
      i2_only_v3: root_doc(keys, 3, expires, [:root], [:i2], [:root], min: 2),
      i2_only_v2: root_doc(keys, 2, expires, [:root], [:i2], [:root], []),
      recovery_v2: root_doc(keys, 2, expires, [:root], [:i2], [:root], min: 1_000_001),
      unprefixed_v2: root_doc(keys, 2, expires, [:root], [:i2], [:root], prefix: :none),
      shared_v2: root_doc(keys, 2, expires, [:root, :r_new], [:i1], [:root, :r_new], []),
      shared_v3: root_doc(keys, 3, expires, [:r_new], [:i2], [:r_new], []),
      keychange_v2: root_doc(keys, 2, expires, [:root], [:i1], [:root], []),
      keychange_v3: root_doc(keys, 3, expires, [:root, :r_new], [:i1], [:root, :r_new], []),
      keychange_v4: root_doc(keys, 4, expires, [:r_new], [:i2], [:r_new], [])
    }

    trust = Path.join(base, "trust")
    dir = Path.join(base, "snapshot")
    mkdir!(trust)
    mkdir!(dir)

    roots = Map.new(@roots, fn {name, file} -> {name, Path.join(trust, file)} end)
    File.write!(roots.v1, v1)
    File.write!(roots.threshold_2, t2)
    File.write!(roots.v1_expired, v1_expired)
    File.write!(roots.root_threshold_2, root_t2)
    File.write!(roots.shared_v2, chain_roots.shared_v2)
    File.write!(roots.keychange_v3, chain_roots.keychange_v3)

    case File.read(Path.join(snap.dir, "batch.json")) do
      {:ok, batch} ->
        payload = payload!(batch)
        signed = envelope(%{sign: sign}, payload, [:s1])
        lists = lists(keys, sign, anchor(payload, now), now)

        copy_tree!(snap.dir, dir, ["manifests", "files", "systems", "release-index"])
        File.write!(Path.join(dir, "root.json"), v1)
        File.write!(Path.join(dir, "batch.json"), signed)
        mkdir!(Path.join(dir, "batches"))
        File.write!(Path.join(dir, "batches/#{snap.sequence}.json"), signed)
        mkdir!(Path.join(dir, "roots"))
        File.write!(Path.join(dir, "roots/1.json"), v1)
        File.write!(Path.join(dir, "roots/2.json"), chain_roots.chain_v2)
        File.write!(Path.join(dir, "roots/3.json"), chain_roots.chain_v3)
        # A route for a v4 walk; only a TestRoots case serves it.
        File.write!(Path.join(dir, "roots/4.json"), chain_roots.keychange_v4)
        mkdir!(Path.join(dir, "keys"))
        File.write!(Path.join(dir, "keys/signing.json"), lists.l1)

        named = Map.new(keys, fn {name, key} -> {name, keyid(key)} end)
        keyids = named |> Map.values() |> Enum.sort()

        test = %{
          sign: sign,
          payload: payload,
          rotated_v2: rotated,
          unchained_v2: unchained,
          roots: chain_roots,
          lists: lists,
          named: named,
          keyids: keyids
        }

        l2_snap =
          Map.merge(snap, %{
            dir: dir,
            info: %{snap.info | root_version: 1},
            previous: {:missing, "a test-key snapshot holds no older batch"},
            old: {:missing, "a test-key snapshot holds no older batch"},
            test: test
          })

        :ok = Forge.prepare(l2_snap, fixture_dir)

        {:ok,
         %{
           dir: base,
           snapshot: l2_snap,
           roots: roots,
           root_v1: v1 |> payload!() |> JSON.decode!(),
           keyids: keyids
         }}

      {:error, why} ->
        {:error, "#{snap.dir}/batch.json: #{:file.format_error(why)}"}
    end
  end

  defp ed25519() do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    %{type: "ed25519", public: pub, private: priv}
  end

  defp ed25519_above(keyid) do
    key = ed25519()
    if keyid(key) > keyid, do: key, else: ed25519_above(keyid)
  end

  defp p256() do
    {point, priv} = :crypto.generate_key(:ecdh, :secp256r1)
    %{type: "ecdsa-p256-sha256", public: @spki_header <> point, private: priv}
  end

  # The lists' clock: an hour before the snapshot batch's issue, so a case
  # whose client clock is set relative to that batch never sees a list
  # issued ahead of it.
  defp anchor(payload, now) do
    with {:ok, %{"issued" => issued}} <- JSON.decode(payload),
         {:ok, at, _} <- DateTime.from_iso8601(to_string(issued)) do
      at |> DateTime.truncate(:second) |> DateTime.add(-3600, :second)
    else
      _ -> DateTime.add(now, -3600, :second)
    end
  end

  defp lists(keys, sign, t0, now) do
    e0 = DateTime.add(t0, 30, :day)
    payload = &list_payload(keys, &1, &2, &3, &4, &5)
    env = fn p, by -> envelope(%{sign: sign}, p, by, :signing_keys) end

    l1 = payload.(1, t0, e0, [s1: "active"], %{})
    l2 = payload.(2, t0, e0, [s1: "active", s2: "active"], %{})
    expired = DateTime.add(now, -3600, :second)
    one = [s1: "active"]

    %{
      l1: env.(l1, [:i1]),
      l2: env.(l2, [:i1]),
      l3: env.(payload.(3, t0, e0, [s1: "revoked", s2: "active"], %{}), [:i1]),
      l2_conflict:
        env.(payload.(2, DateTime.add(t0, 60, :second), e0, [s1: "active", s2: "active"], %{}), [
          :i1
        ]),
      l_expired: env.(payload.(4, DateTime.add(expired, -30, :day), expired, one, %{}), [:i1]),
      l_far: env.(payload.(4, t0, DateTime.add(now, 36, :day), one, %{}), [:i1]),
      l_root_key:
        env.(payload.(4, t0, e0, [root: "active", i1: "active", s1: "active"], %{}), [:i1]),
      l_big: env.(payload.(4, t0, e0, one, %{"padding" => String.duplicate("x", 66_000)}), [:i1]),
      l_i2: env.(payload.(4, t0, e0, one, %{}), [:i2]),
      l_i1_high: env.(payload.(1_000_000, t0, e0, [s3: "active"], %{}), [:i1]),
      l_i2_recovered: env.(payload.(1_000_001, t0, e0, one, %{}), [:i2]),
      l_seventeen: with_junk(env.(l1, [:i1]), 16),
      l1_pair: env.(l1, [:i1, :i2]),
      l1_twice: env.(l1, [:i1, :i1])
    }
  end

  defp list_payload(keys, version, issued, expires, statuses, extra) do
    %{
      "version" => version,
      "issued" => DateTime.to_iso8601(issued),
      "expires" => DateTime.to_iso8601(expires),
      "keys" =>
        Map.new(statuses, fn {name, status} ->
          key = keys[name]
          {keyid(key), Map.put(entry(key), "status", status)}
        end)
    }
    |> Map.merge(extra)
    |> JSON.encode!()
  end

  # `n` signature entries no key made, after the real ones.
  defp with_junk(envelope, n) do
    env = JSON.decode!(envelope)

    junk =
      for _ <- 1..n,
          do: %{
            "keyid" => Base.encode16(:crypto.strong_rand_bytes(32), case: :lower),
            "sig" => Base.url_encode64(:crypto.strong_rand_bytes(64), padding: false)
          }

    JSON.encode!(%{env | "signatures" => env["signatures"] ++ junk})
  end

  # The only place a private key is used: captured here, never returned.
  defp signer(keys) do
    fn name, kind, payload when is_binary(payload) ->
      case {Map.fetch(keys, name), Map.fetch(@prefixes, kind)} do
        {{:ok, key}, {:ok, prefix}} ->
          sig = raw_sign(key, prefix <> payload)
          %{"keyid" => keyid(key), "sig" => Base.url_encode64(sig, padding: false)}

        _ ->
          raise ArgumentError, "no test key #{inspect(name)} for kind #{inspect(kind)}"
      end
    end
  end

  defp raw_sign(%{type: "ed25519", private: priv}, message),
    do: :crypto.sign(:eddsa, :none, message, [priv, :ed25519])

  defp raw_sign(%{type: "ecdsa-p256-sha256", private: priv}, message),
    do: :crypto.sign(:ecdsa, :sha256, message, [priv, :secp256r1])

  defp entry(%{type: type, public: pub}),
    do: %{"type" => type, "public" => Base.url_encode64(pub, padding: false)}

  # A tiered root: roles `root` and `intermediate`, signed over the root
  # prefix. `opts`: `root_threshold`, `intermediate_threshold` (1), `issued`
  # (a DateTime, or nil for none; by default now from version 2, none for
  # version 1), `min` (`min_signing_keys_version`, none by default),
  # `prefix` (`:none`: signed over the raw payload).
  defp root_doc(keys, version, expires, root_role, intermediate, signed_by, opts) do
    named = Enum.uniq(root_role ++ intermediate)
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    role = &%{"keyids" => Enum.map(&1, fn name -> keyid(keys[name]) end), "threshold" => &2}

    doc = %{
      "version" => version,
      "expires" => expires,
      "keys" => Map.new(named, &{keyid(keys[&1]), entry(keys[&1])}),
      "roles" => %{
        "root" => role.(root_role, Keyword.get(opts, :root_threshold, 1)),
        "intermediate" => role.(intermediate, Keyword.get(opts, :intermediate_threshold, 1))
      }
    }

    # Client 1.0 needs `issued` on every root after version 1.
    doc =
      case Keyword.get(opts, :issued, if(version >= 2, do: now)) do
        nil -> doc
        %DateTime{} = at -> Map.put(doc, "issued", DateTime.to_iso8601(at))
      end

    doc =
      case Keyword.fetch(opts, :min) do
        {:ok, min} -> Map.put(doc, "min_signing_keys_version", min)
        :error -> doc
      end

    payload = JSON.encode!(doc)
    prefix = Map.fetch!(@prefixes, Keyword.get(opts, :prefix, :root))

    sigs =
      for name <- signed_by do
        key = keys[name]
        sig = raw_sign(key, prefix <> payload)
        %{"keyid" => keyid(key), "sig" => Base.url_encode64(sig, padding: false)}
      end

    JSON.encode!(%{"payload" => Base.url_encode64(payload, padding: false), "signatures" => sigs})
  end

  defp keyid(%{public: pub}), do: Base.encode16(:crypto.hash(:sha256, pub), case: :lower)

  defp mkdir!(dir) do
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
  end

  # The routed subtrees of the real snapshot, regular files only, each a
  # hard link where the file system allows one.
  defp copy_tree!(from, to, subdirs) do
    for sub <- subdirs,
        src = Path.join(from, sub),
        File.dir?(src),
        path <- Path.wildcard(Path.join(src, "**"), match_dot: true),
        {:ok, %File.Stat{type: :regular}} <- [File.lstat(path)] do
      dest = Path.join(to, Path.relative_to(path, from))
      mkdir!(Path.dirname(dest))

      case File.ln(path, dest) do
        :ok -> :ok
        {:error, _} -> File.cp!(path, dest)
      end
    end

    :ok
  end

  # The test-signed batch must be what the harness itself accepts under the
  # test root, and name exactly the real batch's manifests.
  defp verify(l2, snap) do
    case Mirror.start(l2.snapshot.dir) do
      {:ok, mirror} ->
        try do
          Trust.check(%{
            source: mirror.url,
            root_path: l2.roots.v1,
            library_root_path: l2.roots.v1
          })
          |> verdict(snap)
        after
          Mirror.stop(mirror)
        end

      {:error, why} ->
        {:error, "cannot serve the test-key snapshot: #{inspect(why)}"}
    end
  end

  @same [:sequence, :manifests]

  defp verdict({results, info}, snap) do
    served? = Enum.any?(results, &(&1.check == "served_root" and &1.class == :pass))

    cond do
      not (Trust.accepted?(results, info) and served?) ->
        bad = Enum.find(results, &(&1.class != :pass))

        {:error,
         "the harness rejects the test-signed batch: " <>
           if(bad, do: "#{bad.check}: #{bad.detail}", else: "no batch")}

      Map.take(info, @same) != Map.take(snap.info, @same) ->
        {:error, "the test-signed batch names other manifests than the snapshot's"}

      true ->
        :ok
    end
  end
end
