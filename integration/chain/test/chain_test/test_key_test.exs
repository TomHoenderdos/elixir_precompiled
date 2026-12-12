# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.TestKeyTest do
  # Not async: one test counts the chain_layer2-* dirs in the system tmp dir.
  use ExUnit.Case, async: false

  alias ChainTest.{Layer2Fixture, Mirror, TestKey, Trust}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    snap = Layer2Fixture.snapshot(tmp)
    {:ok, l2} = TestKey.prepare(snap, Layer2Fixture.fixture_dir(tmp))
    on_exit(fn -> TestKey.cleanup(l2) end)
    %{snap: snap, l2: l2}
  end

  defp decode(envelope) do
    %{"payload" => p, "signatures" => sigs} = JSON.decode!(envelope)
    payload = Base.url_decode64!(p, padding: false)

    decoded =
      case JSON.decode(payload) do
        {:ok, doc} -> doc
        {:error, _} -> nil
      end

    {decoded, payload, sigs}
  end

  defp role(root, name), do: root["roles"][name]

  # Whether `envelope` carries a valid signature by every key id in `ids`,
  # each key taken from `root`'s keys.
  @prefixes %{root: "precompiled-root\n", signing_keys: "precompiled-signing-keys\n", none: ""}

  # Whether `envelope` carries a valid signature over `kind`'s prefix by
  # every key id in `ids`, each key taken from `root`'s keys.
  defp signed_by?(envelope, root, ids, kind \\ :root) do
    {_, payload, sigs} = decode(envelope)
    message = @prefixes[kind] <> payload

    Enum.all?(ids, fn id ->
      %{"type" => type, "public" => pub} = root["keys"][id]
      pub = Base.url_decode64!(pub, padding: false)

      Enum.any?(sigs, fn %{"keyid" => k, "sig" => s} ->
        sig = Base.url_decode64!(s, padding: false)

        k == id and
          case type do
            "ed25519" ->
              :crypto.verify(:eddsa, :none, message, sig, [pub, :ed25519])

            "ecdsa-p256-sha256" ->
              <<_::binary-size(26), point::binary>> = pub
              :crypto.verify(:ecdsa, :sha256, message, sig, [point, :secp256r1])
          end
      end)
    end)
  end

  test "everything lies in one private tmp dir; cleanup removes it",
       %{l2: l2, snap: snap, tmp_dir: tmp} do
    assert String.starts_with?(l2.dir, Path.expand(System.tmp_dir!()))
    assert {:ok, %File.Stat{mode: mode}} = File.stat(l2.dir)
    assert Bitwise.band(mode, 0o777) == 0o700
    assert l2.snapshot.dir == Path.join(l2.dir, "snapshot")
    assert Path.dirname(l2.roots.v1) == Path.join(l2.dir, "trust")
    refute String.starts_with?(snap.dir, l2.dir)

    other = TestKey.prepare(snap, Layer2Fixture.fixture_dir(tmp)) |> elem(1)
    TestKey.cleanup(other)
    refute File.exists?(other.dir)
  end

  test "no private key is kept anywhere but in the signing closure", %{l2: l2} do
    assert is_function(l2.snapshot.test.sign, 3)
    shown = inspect(l2, limit: :infinity, printable_limit: :infinity)
    # Every key's public id is public; the closure shows no bytes.
    assert shown =~ "#Function<"

    written =
      for path <- Path.wildcard(Path.join(l2.dir, "**"), match_dot: true),
          File.regular?(path),
          do: Path.relative_to(path, l2.dir)

    for path <- written do
      assert String.starts_with?(path, "trust/root-") or String.starts_with?(path, "snapshot/"),
             path
    end
  end

  test "the test-signed batch is the real payload, verified by the harness under the test root",
       %{l2: l2, snap: snap} do
    {_, real_payload, _} = decode(File.read!(Path.join(snap.dir, "batch.json")))

    {_, payload, [%{"keyid" => kid}]} =
      decode(File.read!(Path.join(l2.snapshot.dir, "batch.json")))

    assert payload == real_payload

    {root, _, _} = decode(File.read!(l2.roots.v1))
    assert kid == TestKey.keyid(l2.snapshot.test, :s1)
    assert role(root, "batch") == nil
    assert root["version"] == 1

    {:ok, mirror} = Mirror.start(l2.snapshot.dir)

    try do
      {results, info} =
        Trust.check(%{source: mirror.url, root_path: l2.roots.v1, library_root_path: l2.roots.v1})

      assert Trust.accepted?(results, info)
      assert info.sequence == snap.sequence
      assert info.manifests == snap.info.manifests

      # The real root does not accept it.
      {results, info} = Trust.check(%{source: mirror.url})
      refute Trust.accepted?(results, info)
    after
      Mirror.stop(mirror)
    end

    assert File.read!(Path.join(l2.snapshot.dir, "root.json")) == File.read!(l2.roots.v1)

    for rel <- [
          "manifests/jason.json" | Enum.map(snap.deps["jason"].file_shas, &"files/#{&1}")
        ],
        do:
          assert(
            File.read!(Path.join(l2.snapshot.dir, rel)) == File.read!(Path.join(snap.dir, rel))
          )
  end

  test "the layer-2 snapshot keeps the real one's deps, has no older batch, and its info names root v1",
       %{l2: l2, snap: snap} do
    assert l2.snapshot.deps == snap.deps
    assert l2.snapshot.sequence == snap.sequence
    assert l2.snapshot.info.root_version == 1
    assert {:missing, _} = l2.snapshot.previous
    assert {:missing, _} = l2.snapshot.old
  end

  test "the threshold-2 root names two intermediate keys and needs both", %{l2: l2} do
    {root, _, _} = decode(File.read!(l2.roots.threshold_2))
    assert %{"keyids" => [a, b], "threshold" => 2} = role(root, "intermediate")
    assert a != b
    refute Map.has_key?(root["roles"], "batch")

    test = l2.snapshot.test
    assert signed_by?(TestKey.list!(test, :l1_pair), root, [a, b], :signing_keys)
    twice = TestKey.list!(test, :l1_twice)
    assert [%{"keyid" => k}, %{"keyid" => k}] = elem(decode(twice), 2)
    assert k == TestKey.keyid(test, :i1)

    assert [%{"keyid" => s}, %{"keyid" => s}] =
             elem(decode(TestKey.envelope(test, "x", [:s1, :s1])), 2)
  end

  test "rotated v2 chains from v1 and names i2; unchained v2 does not chain", %{l2: l2} do
    test = l2.snapshot.test
    {rotated, _, _} = decode(test.rotated_v2)
    {unchained, _, _} = decode(test.unchained_v2)

    assert rotated["version"] == 2 and unchained["version"] == 2
    assert {:ok, _} = Trust.follows(test.rotated_v2, l2.root_v1)
    assert role(rotated, "intermediate")["keyids"] == [TestKey.keyid(test, :i2)]
    refute role(rotated, "intermediate") == role(l2.root_v1, "intermediate")

    assert {:ok, _, _} = Trust.self_verify(test.unchained_v2)
    assert {:error, _} = Trust.follows(test.unchained_v2, l2.root_v1)
    refute signed_by?(test.unchained_v2, l2.root_v1, role(l2.root_v1, "root")["keyids"])
  end

  test "the outside key is named by no test root or list", %{l2: l2} do
    test = l2.snapshot.test
    {_, _, [%{"keyid" => kid}]} = decode(TestKey.envelope(test, "x", [:outside]))
    assert kid in test.keyids

    for path <- Map.values(l2.roots) do
      {root, _, _} = decode(File.read!(path))
      refute Map.has_key?(root["keys"], kid)
    end

    for name <- TestKey.list_names() do
      refute TestKey.list!(test, name) |> TestKey.payload!() |> String.contains?(kid)
    end

    assert_raise ArgumentError, fn -> TestKey.envelope(test, "x", [:root]) end
    assert_raise ArgumentError, fn -> TestKey.envelope(test, "x", [:i1]) end
    assert_raise ArgumentError, fn -> TestKey.list!(test, :l_unknown) end
  end

  test "the test lists verify under the test root's intermediate key with the list prefix",
       %{l2: l2} do
    test = TestKey.test!(l2.snapshot)

    for name <- [:l1, :l2, :l3] do
      bytes = TestKey.list!(test, name)

      assert {:ok, _list} = Trust.verify_list(bytes, l2.root_v1, DateTime.utc_now()),
             inspect(name)
    end

    assert {:error, _} =
             Trust.verify_list(TestKey.list!(test, :l_i2), l2.root_v1, DateTime.utc_now())
  end

  test "the test batch verifies under :l1 with the batch prefix and not with the list prefix",
       %{l2: l2} do
    test = TestKey.test!(l2.snapshot)
    batch = File.read!(Path.join(l2.dir, "snapshot/batch.json"))
    list = TestKey.list!(test, :l1)
    now = DateTime.utc_now()
    assert {:ok, _} = Trust.verify_batch(batch, list, l2.root_v1, now)

    payload = TestKey.payload!(batch)

    for kind <- [:signing_keys, :none, :root] do
      other = TestKey.envelope(test, payload, [:s1], kind)
      assert {:error, _} = Trust.verify_batch(other, list, l2.root_v1, now), inspect(kind)
    end
  end

  test "the test root v1 is tiered: a root key, an intermediate key, no batch role", %{l2: l2} do
    {root, _, _} = decode(File.read!(l2.roots.v1))
    assert root == l2.root_v1
    assert Map.keys(root["roles"]) |> Enum.sort() == ["intermediate", "root"]
    [i1] = role(root, "intermediate")["keyids"]
    assert root["keys"][i1]["type"] == "ecdsa-p256-sha256"
    assert {:ok, _, _} = Trust.self_verify(File.read!(l2.roots.v1))

    assert File.read!(Path.join(l2.snapshot.dir, "keys/signing.json")) ==
             TestKey.list!(l2.snapshot.test, :l1)
  end

  test "every named list is what its name says", %{l2: l2} do
    test = TestKey.test!(l2.snapshot)
    now = DateTime.utc_now()

    payload = fn name ->
      name |> then(&TestKey.list!(test, &1)) |> TestKey.payload!() |> JSON.decode!()
    end

    keyid = &TestKey.keyid(test, &1)
    status = fn name -> Map.new(payload.(name)["keys"], fn {k, v} -> {k, v["status"]} end) end

    assert Enum.sort(TestKey.list_names()) ==
             Enum.sort(
               [:l1, :l2, :l3, :l2_conflict, :l_expired, :l_far, :l_root_key, :l_big] ++
                 [:l_i2, :l_i1_high, :l_i2_recovered, :l_seventeen, :l1_pair, :l1_twice]
             )

    assert status.(:l1) == %{keyid.(:s1) => "active"}
    assert status.(:l2) == %{keyid.(:s1) => "active", keyid.(:s2) => "active"}
    assert status.(:l3) == %{keyid.(:s1) => "revoked", keyid.(:s2) => "active"}
    assert payload.(:l2_conflict)["version"] == 2 and payload.(:l2_conflict) != payload.(:l2)

    assert {:error, "signing key list expired at " <> _} =
             Trust.verify_list(TestKey.list!(test, :l_expired), l2.root_v1, now)

    assert {:error, "signing key list expires too far ahead" <> _} =
             Trust.verify_list(TestKey.list!(test, :l_far), l2.root_v1, now)

    assert {:ok, %{keys: usable}} =
             Trust.verify_list(TestKey.list!(test, :l_root_key), l2.root_v1, now)

    assert Map.keys(usable) == [keyid.(:s1)]

    assert status.(:l_root_key)[keyid.(:root)] == "active" and
             status.(:l_root_key)[keyid.(:i1)] == "active"

    assert byte_size(TestKey.list!(test, :l_big)) > 65_536
    assert {:error, _} = Trust.verify_list(TestKey.list!(test, :l_big), l2.root_v1, now)

    assert {:ok, %{version: 1_000_000}} =
             Trust.verify_list(TestKey.list!(test, :l_i1_high), l2.root_v1, now)

    assert status.(:l_i1_high) == %{keyid.(:s3) => "active"}

    {recovery, _, _} = decode(test.roots.recovery_v2)

    assert {:ok, %{version: 1_000_001}} =
             Trust.verify_list(TestKey.list!(test, :l_i2_recovered), recovery, now)

    assert status.(:l_i2_recovered) == %{keyid.(:s1) => "active"}

    seventeen = JSON.decode!(TestKey.list!(test, :l_seventeen))
    assert length(seventeen["signatures"]) == 17

    assert TestKey.payload!(TestKey.list!(test, :l_seventeen)) ==
             TestKey.payload!(TestKey.list!(test, :l1))

    assert {:error, _} = Trust.verify_list(TestKey.list!(test, :l_seventeen), l2.root_v1, now)

    {t2, _, _} = decode(File.read!(l2.roots.threshold_2))
    assert {:ok, _} = Trust.verify_list(TestKey.list!(test, :l1_pair), t2, now)
    assert {:error, _} = Trust.verify_list(TestKey.list!(test, :l1_twice), t2, now)
    assert {:error, _} = Trust.verify_list(TestKey.list!(test, :l1), t2, now)
  end

  test "test!/1 refuses a snapshot signed with the real root", %{snap: snap, l2: l2} do
    assert_raise ArgumentError, fn -> TestKey.test!(snap) end
    assert TestKey.test!(l2.snapshot) == l2.snapshot.test
  end

  test "a snapshot without a batch is refused and leaves nothing", %{snap: snap, tmp_dir: tmp} do
    empty = Path.join(tmp, "empty")
    File.mkdir_p!(empty)
    before = Path.wildcard(Path.join(System.tmp_dir!(), "chain_layer2-*"))
    assert {:error, _} = TestKey.prepare(%{snap | dir: empty}, Layer2Fixture.fixture_dir(tmp))
    assert Path.wildcard(Path.join(System.tmp_dir!(), "chain_layer2-*")) -- before == []
  end

  test "every chained test root carries issued and the chains are what the cases need", %{
    l2: l2
  } do
    test = TestKey.test!(l2.snapshot)
    payload = fn json -> json |> TestKey.payload!() |> JSON.decode!() end

    for name <- TestKey.root_chain_names() do
      assert Map.has_key?(payload.(test.roots[name]), "issued"), inspect(name)
    end

    {:ok, v1, _} = Trust.self_verify(File.read!(l2.roots.v1))
    assert {:ok, _} = Trust.follows(test.roots.chain_v2, v1)
    refute match?({:ok, _}, Trust.follows(test.roots.chain_v3, v1))
    assert payload.(test.roots.long_v2)["expires"] > payload.(test.roots.long_v2)["issued"]
    assert File.exists?(Path.join(l2.snapshot.dir, "roots/3.json"))
  end

  test "the intermediate rotation roots: each follows its predecessor, names what it says",
       %{l2: l2} do
    test = l2.snapshot.test
    now = DateTime.utc_now()
    root = fn name -> elem(decode(test.roots[name]), 0) end
    ids = fn names -> Enum.map(names, &TestKey.keyid(test, &1)) |> Enum.sort() end
    inter = fn name -> Enum.sort(role(root.(name), "intermediate")["keyids"]) end
    list = &TestKey.list!(test, &1)

    assert {:ok, _} = Trust.follows(test.roots.i_both_v2, l2.root_v1)
    assert inter.(:i_both_v2) == ids.([:i1, :i2])
    assert {:ok, _} = Trust.verify_list(list.(:l1), root.(:i_both_v2), now)
    assert {:ok, _} = Trust.verify_list(list.(:l_i2), root.(:i_both_v2), now)

    assert {:ok, _} = Trust.follows(test.roots.i2_only_v3, root.(:i_both_v2))
    assert root.(:i2_only_v3)["version"] == 3
    assert root.(:i2_only_v3)["min_signing_keys_version"] == 2
    assert inter.(:i2_only_v3) == ids.([:i2])
    assert {:ok, _} = Trust.verify_list(list.(:l_i2), root.(:i2_only_v3), now)
    assert {:error, _} = Trust.verify_list(list.(:l1), root.(:i2_only_v3), now)

    assert {:ok, _} = Trust.follows(test.roots.i2_only_v2, l2.root_v1)
    assert {:error, _} = Trust.verify_list(list.(:l1), root.(:i2_only_v2), now)

    assert {:ok, _} = Trust.follows(test.roots.recovery_v2, l2.root_v1)
    assert root.(:recovery_v2)["min_signing_keys_version"] == 1_000_001
    assert {:error, _} = Trust.verify_list(list.(:l_i1_high), root.(:recovery_v2), now)
    assert {:error, why} = Trust.verify_list(list.(:l_i2), root.(:recovery_v2), now)
    assert why =~ "older than"
  end

  test "unprefixed_v2 is the root key's signature without the root prefix: never a root",
       %{l2: l2} do
    test = l2.snapshot.test
    [root_key] = role(l2.root_v1, "root")["keyids"]
    {v2, _, _} = decode(test.roots.unprefixed_v2)

    assert signed_by?(test.roots.unprefixed_v2, l2.root_v1, [root_key], :none)
    refute signed_by?(test.roots.unprefixed_v2, l2.root_v1, [root_key], :root)
    assert {:error, _} = Trust.self_verify(test.roots.unprefixed_v2)
    assert {:error, _} = Trust.follows(test.roots.unprefixed_v2, l2.root_v1)
    assert role(v2, "intermediate")["keyids"] == [TestKey.keyid(test, :i2)]
  end

  test "shared_v2 names v1's state dir; shared_v3 follows v2 and never v1", %{l2: l2} do
    test = l2.snapshot.test
    {v2, _, _} = decode(test.roots.shared_v2)
    {v3, _, _} = decode(test.roots.shared_v3)
    root_key = TestKey.keyid(test, :root)
    new_key = TestKey.keyid(test, :r_new)

    assert root_key < new_key
    assert Enum.sort(role(v2, "root")["keyids"]) == [root_key, new_key]
    assert role(v3, "root")["keyids"] == [new_key]
    assert role(v3, "intermediate")["keyids"] == [TestKey.keyid(test, :i2)]

    assert {:ok, _} = Trust.follows(test.roots.shared_v2, l2.root_v1)
    assert {:ok, _} = Trust.follows(test.roots.shared_v3, v2)
    assert {:error, _} = Trust.follows(test.roots.shared_v3, l2.root_v1)

    assert File.read!(l2.roots.shared_v2) == test.roots.shared_v2
    source = "http://127.0.0.1:1"

    assert ChainTest.Conformance.Setup.state_dir("/h", source, l2.roots.v1) ==
             ChainTest.Conformance.Setup.state_dir("/h", source, l2.roots.shared_v2)
  end

  test ":root_batch_signer signs once each with the root key and i1, over the batch prefix",
       %{l2: l2} do
    test = l2.snapshot.test
    envelope = TestKey.envelope(test, "x", [:root_batch_signer])
    assert [%{"keyid" => a}, %{"keyid" => b}] = elem(decode(envelope), 2)
    assert [a, b] == [TestKey.keyid(test, :root), TestKey.keyid(test, :i1)]
    assert :root_batch_signer in TestKey.signer_names()

    # Under the list that marks both keys active, neither counts.
    list = TestKey.list!(test, :l_root_key)
    batch = TestKey.envelope(test, test.payload, [:root_batch_signer])

    assert {:error, "batch signature invalid"} =
             Trust.verify_batch(batch, list, l2.root_v1, DateTime.utc_now())

    assert {:ok, _} =
             Trust.verify_batch(
               TestKey.envelope(test, test.payload, [:s1]),
               list,
               l2.root_v1,
               DateTime.utc_now()
             )
  end

  test "keychange: v3 adds r_new at the shipped root, v4 keeps only r_new", %{l2: l2} do
    test = l2.snapshot.test
    root = fn name -> elem(decode(test.roots[name]), 0) end
    keyid = &TestKey.keyid(test, &1)

    assert {:ok, _} = Trust.follows(test.roots.keychange_v2, l2.root_v1)
    assert {:ok, _} = Trust.follows(test.roots.keychange_v3, root.(:keychange_v2))
    assert {:ok, _} = Trust.follows(test.roots.keychange_v4, root.(:keychange_v3))
    assert {:error, _} = Trust.follows(test.roots.keychange_v4, root.(:keychange_v2))
    assert role(root.(:keychange_v4), "root")["keyids"] == [keyid.(:r_new)]
    assert role(root.(:keychange_v4), "intermediate")["keyids"] == [keyid.(:i2)]
    assert File.read!(l2.roots.keychange_v3) == test.roots.keychange_v3
    assert File.exists?(Path.join(l2.snapshot.dir, "roots/4.json"))

    assert ChainTest.Conformance.Setup.state_dir("/h", "http://x", l2.roots.v1) ==
             ChainTest.Conformance.Setup.state_dir("/h", "http://x", l2.roots.keychange_v3)
  end
end
