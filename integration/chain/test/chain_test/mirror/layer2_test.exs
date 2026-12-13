# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Mirror.Layer2Test do
  use ExUnit.Case, async: true

  alias ChainTest.Conformance.Setup
  alias ChainTest.Conformance.Setup.{AdoptedRoot, ScopedFloor, SharedHome, StoredList}
  alias ChainTest.{Layer2Fixture, Synthetic, TestKey, Trust}
  alias ChainTest.Mirror.{Forge, KmsShaped, TestBatch, TestKeyList, TestRoots, Transform}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    snap = Layer2Fixture.snapshot(tmp)
    {:ok, l2} = TestKey.prepare(snap, Layer2Fixture.fixture_dir(tmp))
    on_exit(fn -> TestKey.cleanup(l2) end)
    batch = File.read!(Path.join(l2.snapshot.dir, "batch.json"))
    %{snap: snap, l2: l2, s: l2.snapshot, batch: batch}
  end

  defp args(s, args), do: Map.put(args, :case, %{mirror: 1, second_url: nil, snapshot: s})

  defp decode(envelope) do
    %{"payload" => p, "signatures" => sigs} = JSON.decode!(envelope)
    {JSON.decode!(Base.url_decode64!(p, padding: false)), Enum.map(sigs, & &1["keyid"])}
  end

  defp instant(s), do: s |> DateTime.from_iso8601() |> elem(1)

  describe "TestBatch" do
    test "re-signs the test batch by the signers it names, repeats kept", %{s: s, batch: batch} do
      {real, [batch_key]} = decode(batch)

      {200, out} = TestBatch.transform("batch.json", batch, args(s, %{signers: [:outside]}))
      {payload, [kid]} = decode(out)
      assert payload == real
      refute kid == batch_key

      {200, out} = TestBatch.transform("batch.json", batch, args(s, %{signers: [:s2, :s2]}))
      assert {_, [a, a]} = decode(out)
      assert a == TestKey.keyid(s.test, :s2)
    end

    test "prefix: the batch signed over another kind's prefix, or none", %{
      s: s,
      l2: l2,
      batch: batch
    } do
      list = TestKey.list!(s.test, :l1)
      now = DateTime.utc_now()

      {200, out} = TestBatch.transform("batch.json", batch, args(s, %{prefix: :batch}))
      assert {:ok, _} = Trust.verify_batch(out, list, l2.root_v1, now)

      for prefix <- [:signing_keys, :none] do
        {200, out} = TestBatch.transform("batch.json", batch, args(s, %{prefix: prefix}))

        assert {:error, "batch signature invalid"} =
                 Trust.verify_batch(out, list, l2.root_v1, now)
      end
    end

    test "list: keys/signing.json is the named list; without it unchanged", %{s: s} do
      assert {200, TestKey.list!(s.test, :l_i2)} ==
               TestBatch.transform("keys/signing.json", "l1", args(s, %{list: :l_i2}))

      assert {200, "l1"} ==
               TestBatch.transform("keys/signing.json", "l1", args(s, %{root: :rotated}))
    end

    test "issued_ahead moves the issue to now plus that, the lifetime kept", %{s: s, batch: batch} do
      {real, _} = decode(batch)
      life = DateTime.diff(instant(real["expires"]), instant(real["issued"]))
      before = DateTime.utc_now()

      {200, out} = TestBatch.transform("batch.json", batch, args(s, %{issued_ahead: 3600}))
      {payload, _} = decode(out)
      issued = instant(payload["issued"])
      assert DateTime.diff(issued, before) in 3600..3602
      assert DateTime.diff(instant(payload["expires"]), issued) == life
      assert Map.drop(payload, ["issued", "expires"]) == Map.drop(real, ["issued", "expires"])
    end

    test "lifetime sets expires that long after the batch's own issue", %{s: s, batch: batch} do
      {real, _} = decode(batch)

      {200, out} =
        TestBatch.transform("batch.json", batch, args(s, %{lifetime: 3650 * 86_400}))

      {payload, _} = decode(out)
      assert payload["issued"] == real["issued"]

      assert DateTime.diff(instant(payload["expires"]), instant(payload["issued"])) ==
               3650 * 86_400
    end

    test "root: :unchained or :rotated serves that v2; :withheld a 404; others unchanged",
         %{s: s} do
      assert {200, s.test.rotated_v2} ==
               TestBatch.transform("root.json", "v1", args(s, %{root: :rotated}))

      assert {200, s.test.unchained_v2} ==
               TestBatch.transform("root.json", "v1", args(s, %{root: :unchained}))

      assert {404, ""} == TestBatch.transform("root.json", "v1", args(s, %{root: :withheld}))
      assert {200, "v1"} == TestBatch.transform("root.json", "v1", args(s, %{signers: [:s1]}))

      assert {200, "m"} ==
               TestBatch.transform("manifests/jason.json", "m", args(s, %{root: :withheld}))
    end

    test "raises on a snapshot signed with the real root", %{snap: snap, batch: batch} do
      assert_raise ArgumentError, fn ->
        TestBatch.transform("batch.json", batch, args(snap, %{signers: [:outside]}))
      end
    end

    test "args" do
      for good <- [
            %{signers: [:outside]},
            %{signers: [:s1, :s1]},
            %{issued_ahead: 300},
            %{lifetime: 3600},
            %{root: :withheld},
            %{root: :unchained, list: :l_i2},
            %{prefix: :none, signers: [:s2]}
          ],
          do: assert(Transform.valid?({TestBatch, good}), inspect(good))

      for bad <- [
            %{},
            %{signers: []},
            %{signers: [:root]},
            %{signers: [:i1]},
            %{prefix: :root},
            %{list: :l9},
            %{issued_ahead: "1h"},
            %{lifetime: 0},
            %{root: :served_twice},
            %{typo: 1}
          ],
          do: refute(Transform.valid?({TestBatch, bad}), inspect(bad))

      assert TestBatch.test_root_only?()
    end
  end

  describe "Forge" do
    defp forged(s, kind), do: s.dir |> Path.join("forged/#{kind}.json") |> File.read!()

    defp forged_builds(s, kind) do
      %{"versions" => %{"1.4.5" => %{"builds" => builds}}} = JSON.decode!(forged(s, kind))
      builds
    end

    defp entries(build), do: build["ebin"] ++ build["priv"]

    test "every kind is prepared; the batch names the forged manifest, signed by the test signing key",
         %{s: s, batch: batch} do
      batch_key = TestKey.keyid(s.test, :s1)
      {real, _} = decode(batch)

      for kind <- Forge.kinds() do
        {200, out} = Forge.transform("batch.json", batch, args(s, %{forge: kind}))
        {payload, [^batch_key]} = decode(out)

        named =
          Map.new(Forge.forged(s, kind), fn {name, rel} ->
            {name, Synthetic.sha(File.read!(Path.join(s.dir, rel)))}
          end)

        names = Map.keys(named)

        expected =
          case kind do
            :path_dep -> ["chain_path_dep"]
            :unlocked_package -> ["chain_absent"]
            _ -> ["jason"]
          end

        assert Enum.sort(names) == expected, "#{kind}"
        assert Map.take(payload["manifests"], names) == named, "#{kind}"

        assert Map.drop(payload["manifests"], names) == Map.drop(real["manifests"], names)
        assert Map.drop(payload, ["manifests"]) == Map.drop(real, ["manifests"])
      end
    end

    test "jason's manifest is the forged one; a dep the batch newly names is served from disk",
         %{s: s} do
      assert {200, forged(s, :dotdot)} ==
               Forge.transform("manifests/jason.json", "real", args(s, %{forge: :dotdot}))

      assert {200, "real"} ==
               Forge.transform("manifests/jason.json", "real", args(s, %{forge: :path_dep}))

      assert File.read!(Path.join(s.dir, "manifests/chain_absent.json")) ==
               forged(s, :unlocked_package)
    end

    test "P5: the fixture's path dep gets a build at its own identity, so only the git/path rule can stop it",
         %{s: s, tmp_dir: tmp} do
      rel = Map.fetch!(Forge.forged(s, :path_dep), "chain_path_dep")
      assert rel == "manifests/chain_path_dep.json"
      doc = JSON.decode!(File.read!(Path.join(s.dir, rel)))
      assert %{"format" => 3, "versions" => %{"0.1.0" => %{"builds" => [build]}}} = doc
      assert build["target"] == "pure_elixir"
      assert build["build"]["elixir"] == System.version()
      assert build["build"]["otp"] == System.otp_release()
      assert build["build"]["dep_env"] == "prod"

      mix_exs = Path.join(Layer2Fixture.fixture_dir(tmp), "deps_local/chain_path_dep/mix.exs")
      assert build["build"]["package_checksum"] == Synthetic.sha(File.read!(mix_exs))

      assert [%{"path" => "ebin/chain_path_dep.app", "sha256" => sha}] = build["ebin"]
      app = File.read!(Path.join(s.dir, "files/#{sha}"))
      assert app =~ "{application,chain_path_dep," and app =~ ~s("0.1.0")
    end

    test "forging never writes over a file that exists (hard links into the real snapshot)",
         %{snap: snap, s: s} do
      real = Path.join(snap.dir, "manifests/jason.json")
      before = File.read!(real)

      # A second prepare over the same layer-2 snapshot finds every file in place.
      assert :ok = Forge.prepare(s, Layer2Fixture.fixture_dir(Path.dirname(snap.dir)))
      assert File.read!(real) == before

      for {_n, %{file_shas: shas}} <- snap.deps,
          sha <- shas,
          do: assert(Synthetic.sha(File.read!(Path.join(snap.dir, "files/#{sha}"))) == sha)
    end

    test "path, mode and app-dir forgeries", %{s: s} do
      for {kind, path} <- [
            dotdot: "ebin/../../chain_forged.beam",
            absolute: "/tmp/chain_forged.beam",
            outside_dirs: "lib/chain_forged.beam",
            escape_app_dir: "ebin/../../chain_fixture/ebin/chain_fixture.app",
            project_app: "ebin/chain_fixture.app"
          ],
          build <- forged_builds(s, kind) do
        assert Enum.any?(entries(build), &(&1["path"] == path)), "#{kind}"
      end

      app = fn build -> Enum.find(build["ebin"], &(&1["path"] == "ebin/jason.app")) end

      for {kind, mode} <- [setuid: 0o104755, mode_777: 0o100777],
          {real, build} <- Enum.zip(forged_builds(s, :package_checksum), forged_builds(s, kind)) do
        assert %{"mode" => ^mode} = app.(build)
        # Each build keeps its own .app bytes.
        assert app.(build)["sha256"] == app.(real)["sha256"]
      end
    end

    test "lock forgeries", %{s: s} do
      for build <- forged_builds(s, :package_checksum),
          do: assert(build["build"]["package_checksum"] == String.duplicate("0", 64))

      for build <- forged_builds(s, :deps_lock) do
        assert %{"version" => _, "checksum" => checksum} =
                 build["build"]["deps"]["nerves_system_rpi4"]

        assert checksum == String.duplicate("0", 64)
      end
    end

    test "a forged .app is a served file naming another app or version", %{s: s} do
      for {kind, want} <- [app_name: ~r/\{application,chain_forged,/, app_version: ~r/"9\.9\.9"/],
          build <- forged_builds(s, kind) do
        app = Enum.find(build["ebin"], &(&1["path"] == "ebin/jason.app"))
        bytes = File.read!(Path.join(s.dir, "files/#{app["sha256"]}"))
        assert Synthetic.sha(bytes) == app["sha256"] and byte_size(bytes) == app["size"]
        assert bytes =~ want
        assert {:ok, _, _} = :erl_scan.string(String.to_charlist(bytes))
      end
    end

    test "path collisions", %{s: s} do
      for build <- forged_builds(s, :duplicate) do
        paths = Enum.map(entries(build), & &1["path"])
        assert paths -- Enum.uniq(paths) == ["ebin/Elixir.Jason.beam"]
      end

      for build <- forged_builds(s, :case_variant),
          do: assert("ebin/elixir.jason.beam" in Enum.map(entries(build), & &1["path"]))

      for build <- forged_builds(s, :unicode_variant) do
        paths = Enum.map(build["priv"], & &1["path"])
        assert "priv/café" in paths and "priv/café" in paths
        [a, b] = Enum.filter(build["priv"], &String.starts_with?(&1["path"], "priv/caf"))
        refute a["sha256"] == b["sha256"]
      end
    end

    test "every file a selectable forged build names is served, not a foreign build's", %{s: s} do
      [foreign, _own] = forged_builds(s, :dotdot)
      assert foreign["target"] == "nerves_system_other"
      refute File.regular?(Path.join(s.dir, "files/#{hd(foreign["ebin"])["sha256"]}"))

      for kind <- Forge.kinds() -- [:path_dep],
          build <- forged_builds(s, kind),
          build["target"] == "pure_elixir",
          %{"sha256" => sha} <- entries(build),
          do: assert(File.regular?(Path.join(s.dir, "files/#{sha}")), "#{kind}: #{sha}")
    end

    test "args and the real root", %{snap: snap, batch: batch} do
      for kind <- Forge.kinds(), do: assert(Transform.valid?({Forge, %{forge: kind}}))
      refute Transform.valid?({Forge, %{forge: :nope}})
      refute Transform.valid?({Forge, %{forge: :dotdot, extra: 1}})
      assert Forge.test_root_only?()

      assert_raise ArgumentError, fn ->
        Forge.transform("batch.json", batch, args(snap, %{forge: :dotdot}))
      end
    end
  end

  describe "AdoptedRoot" do
    test "writes the rotated v2 as the adopted chain and its version, in the case's state dir",
         %{s: s, l2: l2, tmp_dir: tmp} do
      home = Path.join(tmp, "home")
      File.mkdir_p!(home)
      ctx = %{source: "http://127.0.0.1:1", root: l2.roots.v1, mirrors: []}
      assert :ok = Setup.run({AdoptedRoot, %{}}, home, Map.put(s, :case, ctx))

      {:ok, dir} = Setup.state_dir(home, ctx.source, ctx.root)
      assert [env] = JSON.decode!(File.read!(Path.join(dir, "roots.json")))
      assert env == JSON.decode!(s.test.rotated_v2)
      assert File.read!(Path.join(dir, "root_version")) == "2"
      refute File.exists?(Path.join(dir, "state"))
    end

    test "args and the real root", %{snap: snap, tmp_dir: tmp} do
      assert Setup.valid?({AdoptedRoot, %{}})
      refute Setup.valid?({AdoptedRoot, %{version: 3}})
      assert AdoptedRoot.test_root_only?()
      ctx = %{source: "http://127.0.0.1:1", root: "/nonexistent", mirrors: []}
      assert {:error, _} = Setup.run({AdoptedRoot, %{}}, tmp, Map.put(snap, :case, ctx))
    end
  end

  describe "TestRoots" do
    test "root.json is the named test root; roots/N what the case names, else a 404", %{
      s: s,
      batch: batch
    } do
      a =
        args(s, %{
          root: :chain_v3,
          roots: %{2 => :chain_v2, 3 => :withheld},
          list: :l_i2,
          signers: [:s2]
        })

      assert {200, s.test.roots.chain_v3} == TestRoots.transform("root.json", "v1", a)
      assert {200, s.test.roots.chain_v2} == TestRoots.transform("roots/2.json", "x", a)
      assert {404, ""} == TestRoots.transform("roots/3.json", "x", a)
      assert {404, ""} == TestRoots.transform("roots/1.json", "x", a)
      assert {200, "m"} == TestRoots.transform("manifests/jason.json", "m", a)

      assert {200, TestKey.list!(s.test, :l_i2)} ==
               TestRoots.transform("keys/signing.json", "l1", a)

      {200, out} = TestRoots.transform("batch.json", batch, a)
      {payload, [kid]} = decode(out)
      assert payload == elem(decode(batch), 0)
      assert kid == TestKey.keyid(s.test, :s2)

      {v3, _} = decode(s.test.roots.chain_v3)
      assert v3["roles"]["intermediate"]["keyids"] == [TestKey.keyid(s.test, :i2)]

      {200, out} = TestRoots.transform("batch.json", batch, args(s, %{root: :chain_v3}))
      assert {_, [kid]} = decode(out)
      assert kid == TestKey.keyid(s.test, :s1)

      assert {200, "l1"} ==
               TestRoots.transform("keys/signing.json", "l1", args(s, %{root: :chain_v3}))
    end

    test "args", %{snap: snap} do
      for good <- [
            %{root: :long_v2},
            %{root: :chain_v3, roots: %{2 => :chain_v2, 3 => :withheld}},
            %{root: :t12_two, signers: [:s2]},
            %{root: :rotated_v2, list: :l_i2}
          ],
          do: assert(Transform.valid?({TestRoots, good}), inspect(good))

      for bad <- [
            %{},
            %{root: :v1},
            %{root: :long_v2, roots: %{1 => :chain_v2}},
            %{root: :long_v2, roots: %{2 => :nope}},
            %{root: :long_v2, signers: []},
            %{root: :long_v2, signers: [:root]},
            %{root: :long_v2, list: :l9},
            %{root: :long_v2, typo: 1}
          ],
          do: refute(Transform.valid?({TestRoots, bad}), inspect(bad))

      assert TestRoots.test_root_only?()

      assert_raise ArgumentError, fn ->
        TestRoots.transform("root.json", "v1", args(snap, %{root: :long_v2}))
      end
    end
  end

  describe "ScopedFloor" do
    test "a floor far above the snapshot, set by the signing key s1", %{
      s: s,
      l2: l2,
      tmp_dir: tmp
    } do
      home = Path.join(tmp, "home")
      File.mkdir_p!(home)
      ctx = %{source: "http://127.0.0.1:1", root: l2.roots.v1, mirrors: []}
      assert :ok = Setup.run({ScopedFloor, %{}}, home, Map.put(s, :case, ctx))

      {:ok, dir} = Setup.state_dir(home, ctx.source, ctx.root)
      assert File.read!(Path.join(dir, "state")) == "1000000000000"
      assert File.read!(Path.join(dir, "state_keys")) == TestKey.keyid(s.test, :s1)
      refute File.exists?(Path.join(dir, "state_role"))
    end

    test "issued_after: the one-file floor with a newest issued seen", %{
      s: s,
      l2: l2,
      tmp_dir: tmp
    } do
      home = Path.join(tmp, "home")
      File.mkdir_p!(home)
      ctx = %{source: "http://127.0.0.1:1", root: l2.roots.v1, mirrors: []}
      assert :ok = Setup.run({ScopedFloor, %{issued_after: 600}}, home, Map.put(s, :case, ctx))

      {:ok, dir} = Setup.state_dir(home, ctx.source, ctx.root)
      refute File.exists?(Path.join(dir, "state"))
      floor = JSON.decode!(File.read!(Path.join(dir, "batch_floor")))
      assert floor["sequence"] == 1_000_000_000_000
      assert floor["keys"] == [TestKey.keyid(s.test, :s1)]
      {:ok, issued} = ChainTest.Snapshot.issued(s)
      {:ok, newest, 0} = DateTime.from_iso8601(floor["issued"])
      assert DateTime.diff(newest, issued) == 600
    end

    test "args and a missing root", %{snap: snap, tmp_dir: tmp} do
      assert Setup.valid?({ScopedFloor, %{}})
      assert Setup.valid?({ScopedFloor, %{keys: [:s1], issued_after: 200}})
      refute Setup.valid?({ScopedFloor, %{issued_after: "600"}})
      refute Setup.valid?({ScopedFloor, %{floor: 3}})
      assert ScopedFloor.test_root_only?()
      ctx = %{source: "http://127.0.0.1:1", root: "/nonexistent", mirrors: []}
      assert {:error, _} = Setup.run({ScopedFloor, %{}}, tmp, Map.put(snap, :case, ctx))
    end
  end

  describe "TestKeyList" do
    test "serves the named list at keys/signing.json, or at batch.json", %{s: s, batch: batch} do
      l3 = TestKey.list!(s.test, :l3)
      a = args(s, %{list: :l3})
      assert {200, l3} == TestKeyList.transform("keys/signing.json", "l1", a)
      assert {200, batch} == TestKeyList.transform("batch.json", batch, a)
      assert {200, "r"} == TestKeyList.transform("root.json", "r", a)

      a = args(s, %{list: :l1, at: "batch.json"})
      assert {200, TestKey.list!(s.test, :l1)} == TestKeyList.transform("batch.json", batch, a)
      assert {200, "l1"} == TestKeyList.transform("keys/signing.json", "l1", a)
    end

    test "signers: batch.json re-signed by them, the payload kept", %{s: s, batch: batch} do
      {200, out} =
        TestKeyList.transform("batch.json", batch, args(s, %{list: :l3, signers: [:s2]}))

      {payload, [kid]} = decode(out)
      assert payload == elem(decode(batch), 0)
      assert kid == TestKey.keyid(s.test, :s2)
    end

    test "args and the real root", %{snap: snap} do
      for good <- [
            %{list: :l1},
            %{list: :l1, at: "batch.json"},
            %{list: :l3, signers: [:s2]},
            %{list: :l2, at: "keys/signing.json", signers: [:s1, :s2]}
          ],
          do: assert(Transform.valid?({TestKeyList, good}), inspect(good))

      for bad <- [
            %{},
            %{list: :l9},
            %{list: :l1, at: "root.json"},
            %{list: :l1, at: "batch.json", signers: [:s1]},
            %{list: :l1, signers: []},
            %{list: :l1, signers: [:i1]},
            %{list: :l1, typo: 1}
          ],
          do: refute(Transform.valid?({TestKeyList, bad}), inspect(bad))

      assert TestKeyList.test_root_only?()

      assert_raise ArgumentError, fn ->
        TestKeyList.transform("keys/signing.json", "l1", args(snap, %{list: :l1}))
      end
    end
  end

  describe "StoredList" do
    setup %{l2: l2, tmp_dir: tmp} do
      home = Path.join(tmp, "home")
      File.mkdir_p!(home)
      ctx = %{source: "http://127.0.0.1:1", root: l2.roots.v1, mirrors: []}
      {:ok, dir} = Setup.state_dir(home, ctx.source, ctx.root)
      %{home: home, ctx: ctx, dir: dir}
    end

    test "a warm home: the list stored as a run would leave it, no floor", %{s: s} = c do
      assert :ok = Setup.run({StoredList, %{list: :l2}}, c.home, Map.put(s, :case, c.ctx))
      assert File.read!(Path.join(c.dir, "signing_keys.json")) == TestKey.list!(s.test, :l2)
      refute File.exists?(Path.join(c.dir, "state"))
      refute File.exists?(Path.join(c.dir, "state_keys"))
    end

    test "signers: the snapshot's sequence and their keyids as the floor", %{s: s} = c do
      args = %{list: :l2, signers: [:s2, :s1, :s2]}
      assert :ok = Setup.run({StoredList, args}, c.home, Map.put(s, :case, c.ctx))
      assert File.read!(Path.join(c.dir, "state")) == Integer.to_string(s.sequence)
      ids = Enum.sort([TestKey.keyid(s.test, :s1), TestKey.keyid(s.test, :s2)])
      assert File.read!(Path.join(c.dir, "state_keys")) == Enum.join(ids, "\n")
    end

    test "args and the real root", %{snap: snap, tmp_dir: tmp} do
      assert Setup.valid?({StoredList, %{list: :l1}})
      assert Setup.valid?({StoredList, %{list: :l2, signers: [:s1, :s2]}})
      refute Setup.valid?({StoredList, %{}})
      refute Setup.valid?({StoredList, %{list: :l9}})
      refute Setup.valid?({StoredList, %{list: :l1, signers: []}})
      refute Setup.valid?({StoredList, %{list: :l1, signers: [:root]}})
      refute Setup.valid?({StoredList, %{list: :l1, typo: 1}})
      assert StoredList.test_root_only?()
      ctx = %{source: "http://127.0.0.1:1", root: "/nonexistent", mirrors: []}
      assert {:error, _} = Setup.run({StoredList, %{list: :l1}}, tmp, Map.put(snap, :case, ctx))
    end
  end

  describe "KmsShaped" do
    test "the batch re-signed by s1 until its DER signature has the length asked for",
         %{s: s, l2: l2, batch: batch} do
      {real, _} = decode(batch)
      list = TestKey.list!(s.test, :l1)

      for n <- 70..72 do
        {200, out} = KmsShaped.transform("batch.json", batch, args(s, %{der_bytes: n}))
        assert KmsShaped.der_bytes(out) == n
        {payload, [kid]} = decode(out)
        assert payload == real
        assert kid == TestKey.keyid(s.test, :s1)
        assert {:ok, _} = Trust.verify_batch(out, list, l2.root_v1, DateTime.utc_now()), "#{n}"
      end

      assert {200, "m"} ==
               KmsShaped.transform("manifests/jason.json", "m", args(s, %{der_bytes: 70}))
    end

    test "args and the real root", %{snap: snap, batch: batch} do
      for n <- 70..72, do: assert(Transform.valid?({KmsShaped, %{der_bytes: n}}))

      for bad <- [%{}, %{der_bytes: 69}, %{der_bytes: 73}, %{der_bytes: 70, typo: 1}],
          do: refute(Transform.valid?({KmsShaped, bad}), inspect(bad))

      assert KmsShaped.test_root_only?()

      assert_raise ArgumentError, fn ->
        KmsShaped.transform("batch.json", batch, args(snap, %{der_bytes: 70}))
      end
    end
  end

  describe "TestBatch list_from_batch" do
    test "keys/signing.json is the test batch envelope; it is no list", %{s: s, l2: l2} do
      a = args(s, %{list_from_batch: true})
      served = File.read!(Path.join(s.dir, "batch.json"))
      assert {200, ^served} = TestBatch.transform("keys/signing.json", "l1", a)
      assert {:error, _} = Trust.verify_list(served, l2.root_v1, DateTime.utc_now())

      assert Transform.valid?({TestBatch, %{list_from_batch: true}})
      refute Transform.valid?({TestBatch, %{list_from_batch: false}})
      refute Transform.valid?({TestBatch, %{list_from_batch: true, list: :l1}})
    end
  end

  describe "TestKeyList and TestRoots with A6 args" do
    test "root_batch_signer re-signs the batch with the root key and i1", %{s: s, batch: batch} do
      a = args(s, %{list: :l_root_key, signers: [:root_batch_signer]})
      assert Transform.valid?({TestKeyList, %{list: :l_root_key, signers: [:root_batch_signer]}})
      {200, out} = TestKeyList.transform("batch.json", batch, a)
      {_, kids} = decode(out)
      assert kids == [TestKey.keyid(s.test, :root), TestKey.keyid(s.test, :i1)]
    end

    test "every new chain root is a TestRoots root" do
      for root <-
            ~w(i_both_v2 i2_only_v3 i2_only_v2 recovery_v2 unprefixed_v2 shared_v2 shared_v3
                   keychange_v2 keychange_v3 keychange_v4)a,
          do: assert(Transform.valid?({TestRoots, %{root: root, list: :l1}}), inspect(root))
    end
  end

  describe "ScopedFloor keys" do
    test "the floor set by the keys named, sorted", %{s: s, l2: l2, tmp_dir: tmp} do
      home = Path.join(tmp, "home-floor")
      ctx = %{source: "http://127.0.0.1:1", root: l2.roots.v1, mirrors: []}
      args = %{keys: [:s2, :s1]}
      assert :ok = Setup.run({ScopedFloor, args}, home, Map.put(s, :case, ctx))
      {:ok, dir} = Setup.state_dir(home, ctx.source, ctx.root)
      assert File.read!(Path.join(dir, "state")) == "1000000000000"
      ids = Enum.sort([TestKey.keyid(s.test, :s1), TestKey.keyid(s.test, :s2)])
      assert File.read!(Path.join(dir, "state_keys")) == Enum.join(ids, "\n")

      assert Setup.valid?({ScopedFloor, %{}})
      assert Setup.valid?({ScopedFloor, %{keys: [:s1, :s2]}})
      refute Setup.valid?({ScopedFloor, %{keys: []}})
      refute Setup.valid?({ScopedFloor, %{keys: [:root]}})
      refute Setup.valid?({ScopedFloor, %{keys: [:s1], typo: 1}})
    end
  end

  describe "SharedHome" do
    setup %{tmp_dir: tmp, l2: l2} do
      home = Path.join(tmp, "home")
      File.mkdir_p!(home)
      ctx = %{source: "http://127.0.0.1:1", root: l2.roots.v1, mirrors: []}
      {:ok, dir} = Setup.state_dir(home, ctx.source, ctx.root)
      %{home: home, ctx: ctx, dir: dir}
    end

    test "the named roots in order, and the highest version adopted", %{s: s} = c do
      args = %{roots: [:shared_v2, :shared_v3]}
      assert :ok = Setup.run({SharedHome, args}, c.home, Map.put(s, :case, c.ctx))
      envs = JSON.decode!(File.read!(Path.join(c.dir, "roots.json")))
      assert envs == Enum.map([s.test.roots.shared_v2, s.test.roots.shared_v3], &JSON.decode!/1)
      assert File.read!(Path.join(c.dir, "root_version")) == "3"
      refute File.exists?(Path.join(c.dir, "state"))
    end

    test "the case with the other shipped root names the same state dir", %{s: s, l2: l2} = c do
      ctx = %{c.ctx | root: l2.roots.shared_v2}
      assert :ok = Setup.run({SharedHome, %{roots: [:shared_v3]}}, c.home, Map.put(s, :case, ctx))
      assert File.read!(Path.join(c.dir, "root_version")) == "3"
    end

    test "args and the real root", %{snap: snap, tmp_dir: tmp} do
      assert Setup.valid?({SharedHome, %{roots: [:shared_v3]}})
      refute Setup.valid?({SharedHome, %{roots: []}})
      refute Setup.valid?({SharedHome, %{roots: [:v1]}})
      refute Setup.valid?({SharedHome, %{roots: [:shared_v3], typo: 1}})
      refute Setup.valid?({SharedHome, %{}})
      assert SharedHome.test_root_only?()
      ctx = %{source: "http://127.0.0.1:1", root: "/nonexistent", mirrors: []}

      assert {:error, _} =
               Setup.run({SharedHome, %{roots: [:shared_v3]}}, tmp, Map.put(snap, :case, ctx))
    end
  end
end
