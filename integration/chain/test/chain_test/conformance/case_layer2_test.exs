# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Conformance.CaseLayer2Test do
  use ExUnit.Case, async: true

  alias ChainTest.Conformance.Case
  alias ChainTest.{Result, Synthetic}

  @moduletag :tmp_dir

  @t0 %{
    id: "T0",
    description: "Passthrough.",
    transform: {ChainTest.Mirror.Identity, %{}},
    client: %{default: :snapshot, deps: %{}},
    harness: %{}
  }

  @l2_t0 %{
    id: "L2-T0",
    description: "The test-signed copy, unchanged.",
    transform: {ChainTest.Mirror.Identity, %{}},
    client: %{default: :snapshot, deps: %{}},
    harness: %{},
    client_config: %{root: {:test_root, :v1}}
  }

  @t2 %{
    id: "T2",
    description: "Signed by a key the signing key list does not name.",
    transform: {ChainTest.Mirror.TestBatch, %{signers: [:outside]}},
    client: %{default: {:fail, "batch signature invalid"}, deps: %{}},
    harness: %{},
    client_config: %{root: {:test_root, :v1}}
  }

  defp write(tmp, cases) do
    path = Path.join(tmp, "cases.exs")
    File.write!(path, inspect(cases, limit: :infinity, printable_limit: :infinity))
    path
  end

  defp snap(),
    do: %{sequence: 7, deps: %{"jason" => %{builds: 1, manifest: "manifests/jason.json"}}}

  defp get(path), do: %{method: "GET", path: path, status: 200, mutated: false}

  defp view(roots \\ %{}),
    do: %{states: %{}, cache: %{}, outside: %{}, own: {:ok, "abc/state"}, root_versions: roots}

  defp judged(c, opts) do
    Case.judge(c, %{
      rows: [%Result{step: :build, check: "hit:jason", class: :pass}],
      report: Synthetic.report([{"jason", "1.4.5", "hit", ""}]),
      requests: Keyword.get(opts, :requests, [get("batch.json"), get("manifests/jason.json")]),
      snapshot: snap(),
      hits: [:jason],
      isolation: Keyword.get(opts, :isolation, []),
      second_requests: Keyword.get(opts, :second_requests, []),
      observed: %{
        before: Keyword.get(opts, :before, view()),
        after: Keyword.get(opts, :after, view()),
        installed: ["jason"]
      }
    })
  end

  describe "load/1" do
    test "a test root by name, with its control case", %{tmp_dir: tmp} do
      t2_root = %{@t2 | id: "T3-pair", client_config: %{root: {:test_root, :threshold_2}}}
      assert {:ok, loaded} = Case.load(write(tmp, [@t0, @l2_t0, @t2, t2_root]))
      assert Enum.map(loaded, &Case.layer2?/1) == [false, true, true, true]
      assert Enum.map(loaded, &Case.control?/1) == [false, true, false, false]
    end

    test "an unknown test root is refused", %{tmp_dir: tmp} do
      bad = %{@t2 | client_config: %{root: {:test_root, :v9}}}
      assert {:error, why} = Case.load(write(tmp, [@l2_t0, bad]))
      assert why =~ "client_config"
    end

    test "a layer-2 case needs the L2-T0 control in the file", %{tmp_dir: tmp} do
      assert {:error, why} = Case.load(write(tmp, [@t0, @t2]))
      assert why =~ "L2-T0"

      # The control itself must be the unchanged copy under the test root v1.
      for bad <- [
            %{@l2_t0 | transform: {ChainTest.Mirror.TestBatch, %{signers: [:s1]}}},
            %{@l2_t0 | client_config: %{root: {:test_root, :threshold_2}}},
            Map.delete(@l2_t0, :client_config)
          ] do
        assert {:error, why} = Case.load(write(tmp, [bad, @t2])), inspect(bad)
        assert why =~ "L2-T0"
      end
    end

    test "a test-root-only transform or setup without a test root is refused", %{tmp_dir: tmp} do
      for bad <- [
            Map.delete(@t2, :client_config),
            %{@t2 | client_config: %{root: "/elsewhere/root.json"}},
            Map.merge(@t0, %{setup: {ChainTest.Conformance.Setup.AdoptedRoot, %{}}}),
            %{@t0 | transform: {ChainTest.Mirror.Forge, %{forge: :dotdot}}}
          ] do
        assert {:error, why} = Case.load(write(tmp, [@l2_t0, bad])), inspect(bad)
        assert why =~ "test root"
      end
    end

    test "runs: 2 is not for a layer-2 case", %{tmp_dir: tmp} do
      assert {:error, why} = Case.load(write(tmp, [@l2_t0, Map.put(@t2, :runs, 2)]))
      assert why =~ "runs: 2"
    end

    test "after root_version", %{tmp_dir: tmp} do
      for good <- [:absent, 2],
          do:
            assert(
              {:ok, _} =
                Case.load(write(tmp, [@l2_t0, Map.put(@t2, :after, %{root_version: good})]))
            )

      assert {:error, _} =
               Case.load(write(tmp, [@l2_t0, Map.put(@t2, :after, %{root_version: :kept})]))
    end
  end

  describe "gate and unrequested" do
    test "a gate names an earlier case of the same layer", %{tmp_dir: tmp} do
      pair = %{@t2 | id: "T3-pair"}
      gated = Map.put(@t2, :gate, "T3-pair")
      assert {:ok, _} = Case.load(write(tmp, [@l2_t0, pair, gated]))

      for {bad, why} <- [
            {[@l2_t0, gated, pair], "gate"},
            {[@l2_t0, Map.put(@t2, :gate, "NOPE")], "gate"},
            {[@l2_t0, Map.put(@t2, :gate, "T2")], "gate"},
            {[@l2_t0, Map.put(@t0, :gate, "L2-T0")], "gate"},
            {[@l2_t0, Map.put(@t2, :gate, :t3)], "gate"}
          ] do
        assert {:error, got} = Case.load(write(tmp, bad)), inspect(bad)
        assert got =~ why
      end

      assert Case.gate(gated) == "T3-pair"
      assert Case.gate(@t2) == nil
    end

    test "after unrequested: a non-empty list of paths", %{tmp_dir: tmp} do
      ok = Map.put(@t2, :after, %{unrequested: ["manifests/nerves.json"]})
      assert {:ok, _} = Case.load(write(tmp, [@l2_t0, ok]))

      for bad <- [[], [""], "manifests/nerves.json", [:nerves]] do
        assert {:error, _} =
                 Case.load(write(tmp, [@l2_t0, Map.put(@t2, :after, %{unrequested: bad})])),
               inspect(bad)
      end
    end

    test "unrequested fails when the client asked the case mirror for one of the paths" do
      c =
        Map.put(@t0, :after, %{unrequested: ["manifests/nerves.json", "manifests/nerves.json"]})

      assert %Result{class: :pass} = judged(c, [])

      assert %Result{class: :fail, detail: d} =
               judged(c,
                 requests: [
                   get("batch.json"),
                   get("manifests/jason.json"),
                   get("manifests/nerves.json")
                 ]
               )

      assert d =~ "unrequested" and d =~ "manifests/nerves.json"
    end

    test "unrequested matches the base name in any logged target, on either mirror" do
      c = Map.put(@t0, :after, %{unrequested: ["manifests/chain_path_dep.json"]})
      base = [get("batch.json"), get("manifests/jason.json")]

      for target <- [
            "/manifests/chain_path_dep.json?x=1",
            "/manifests/chain_path_dep.json",
            "/manifests/chain%5Fpath%5Fdep.json",
            "//manifests/CHAIN_PATH_DEP.JSON"
          ] do
        assert %Result{class: :fail, detail: d} = judged(c, requests: base ++ [get(target)]),
               target

        assert d =~ "chain_path_dep"
      end

      assert %Result{class: :fail} =
               judged(c, second_requests: [get("manifests/chain_path_dep.json")])

      assert %Result{class: :pass} =
               judged(c, requests: base ++ [get("/manifests/chain_path.json")])
    end
  end

  describe "judge/2" do
    test "root_version: an integer the case's own state dir holds, or none" do
      c = Map.put(@t0, :after, %{root_version: 2})
      assert %Result{class: :pass} = judged(c, after: view(%{"abc/root_version" => "2"}))

      assert %Result{class: :fail, detail: d} =
               judged(c, after: view(%{"abc/root_version" => "1"}))

      assert d =~ "root_version"
      assert %Result{class: :fail} = judged(c, after: view())

      absent = Map.put(@t0, :after, %{root_version: :absent})
      assert %Result{class: :pass} = judged(absent, after: view(%{"other/root_version" => "3"}))

      assert %Result{class: :fail, detail: d} =
               judged(absent, after: view(%{"abc/root_version" => "2"}))

      assert d =~ "root_version"
    end

    test "an isolation problem fails the case, naming it" do
      assert %Result{class: :pass} = judged(@t0, [])

      assert %Result{class: :fail, detail: d} =
               judged(@t0, isolation: ["the home holds a state dir for the test root"])

      assert d =~ "test root"
    end
  end

  describe "the repository's layer-2 cases" do
    setup do
      {:ok, cases} = Case.load(Path.join(ChainTest.CLI.root(), "conformance/cases.exs"))
      %{cases: cases, by: Map.new(cases, &{&1.id, &1})}
    end

    test "every brief row has its case, under a test root", %{by: by} do
      ids =
        ~w(L2-T0 T2 T3-duplicated T3-pair T7 T7-chained T8 R9 R10 R11 R17 R18 T5-expired P1-dotdot P1-absolute
           P1-outside P2-setuid P2-0777 P3-escape P3-app P4-checksum P4-deps P5-path P6-name
           P6-version P8-duplicate P8-case P8-unicode P9)

      for id <- ids do
        assert Map.has_key?(by, id), id
        assert Case.layer2?(by[id]), id
      end

      refute Map.has_key?(by, "P5"), "P5 for a git dep is the client suite's"
      assert by["P5-path"].description =~ "never in mix.lock"

      # P7 is known, not testable: the client trusts the signed target claim.
      refute Enum.any?(Map.keys(by), &String.starts_with?(&1, "P7"))
      assert by["T3-duplicated"].client_config.root == {:test_root, :threshold_2}
    end

    test "no real-root case names a test root, and every layer-2 case does", %{cases: cases} do
      for c <- cases, not Case.layer2?(c) do
        refute match?(%{client_config: %{root: {:test_root, _}}}, c), c.id
      end
    end

    test "the reasons the client gives, and the post-conditions of a refusal", %{by: by} do
      for {id, reason} <- [
            {"T2", "batch signature invalid"},
            {"T3-duplicated", "signing key list signature invalid"},
            {"T7", "signing key list signature invalid"},
            {"T11", "signing key list signature invalid"},
            {"T12", "signing key list signature invalid"},
            {"T13-floor", "batch sequence"},
            {"T13-added", "batch sequence"},
            {"T14", "signing key list signature invalid"},
            {"R21-expired-final", "root document at "},
            {"R22-gap", "signing key list signature invalid"},
            {"T8", "batch lifetime"},
            {"R9", "clock: batch issued at"},
            {"R11", "batch stale"},
            {"T5-expired", "batch expired at"}
          ] do
        assert by[id].client.default == {:fail, reason}, id
        assert %{state_sequence: :unchanged, installed: :none, cache: :untouched} = by[id].after
      end

      assert by["T7"].after.root_version == :absent
      assert by["T7-chained"].after.root_version == 2
      assert by["T7-chained"].client.default == :snapshot
      assert Case.gate(by["T7"]) == "T7-chained"
      assert Case.gate(by["T3-duplicated"]) == "T3-pair"

      # Pinned to the client's exact reason, the path included, so no other
      # refusal (a 404, a hash, a staging crash) can stand in for it.
      for {id, path} <- [
            {"P1-dotdot", "ebin/../../chain_forged.beam"},
            {"P1-absolute", "/tmp/chain_forged.beam"},
            {"P1-outside", "lib/chain_forged.beam"},
            {"P2-setuid", "ebin/jason.app"},
            {"P2-0777", "ebin/jason.app"},
            {"P3-escape", "ebin/../../chain_fixture/ebin/chain_fixture.app"}
          ],
          do:
            assert(
              by[id].client.deps.jason == {:fail, "unsafe path or mode (#{inspect(path)})"},
              id
            )

      assert by["P3-app"].client.deps.jason == {:fail, "foreign path"}

      for id <- ~w(P8-duplicate P8-case P8-unicode),
          do: assert(by[id].client.deps.jason == {:fail, "path collision"}, id)

      for {id, names} <- [{"P5-path", ~w(chain_path_dep)}, {"P9", ~w(chain_absent)}] do
        want = for n <- names, do: "manifests/#{n}.json"
        assert Enum.sort(by[id].after.unrequested) == Enum.sort(want), id
      end

      # A root rotation reaches the batch only through the list: the rows that
      # adopt a v2 or v3 serve the list only its intermediate key signed.
      for id <- ~w(T7-chained T7 R17 R21 R21-expired-final R22 R22-gap R23 T12-pair T12 T14) do
        {_module, args} = by[id].transform
        assert args.list == :l_i2, id
      end

      assert by["T11"].after.root_version == 2
      assert {ChainTest.Conformance.Setup.ScopedFloor, %{}} = by["T13"].setup
      assert by["T13"].transform == {ChainTest.Mirror.TestKeyList, %{list: :l3, signers: [:s2]}}

      # Adding s2 beside s1 leaves the floor s1 set binding.
      assert {ChainTest.Conformance.Setup.ScopedFloor, %{}} = by["T13-added"].setup
      assert Case.gate(by["T13-added"]) == "T13-floor"

      assert by["T13-added"].transform ==
               {ChainTest.Mirror.TestKeyList, %{list: :l2, signers: [:s2]}}

      assert by["T3-pair"].transform == {ChainTest.Mirror.TestKeyList, %{list: :l1_pair}}
      assert by["T3-duplicated"].transform == {ChainTest.Mirror.TestKeyList, %{list: :l1_twice}}

      assert by["R17"].after.root_version == 2
      assert by["R18"].after.root_version == :absent
      assert by["R11"].client_config.clock_offset_seconds == {:age, 25 * 3600}
      assert by["T5-expired"].client_config.clock_offset_seconds == {:age, 2 * 3600}
    end

    test "the signing key list, rotation and replay rows", %{by: by} do
      for {id, reason} <- [
            {"T15", "batch signature invalid"},
            {"T15-list", "signing key list signature invalid"},
            {"R25", "signing key list expired at "},
            {"R26", "signing key list expires too far ahead"},
            {"T17", "batch signature invalid"},
            {"T20", "batch signature invalid"},
            {"T21", "batch signature invalid"},
            {"T22", "signing key list signature invalid"},
            {"T23", "signing key list signature invalid"},
            {"T24", "batch signature invalid"},
            {"T18", "signing key list signature invalid"},
            {"T19", "signing key list signature invalid"},
            {"T19-min", "signing key list version 4 is older than 1000001"},
            {"T15-prefix", "batch signature invalid"},
            {"T15-unprefixed", "batch signature invalid"},
            {"R28-floor", "batch sequence"}
          ] do
        assert Case.layer2?(by[id]), id
        assert by[id].client.default == {:fail, reason}, id
        assert %{state_sequence: :unchanged, installed: :none, cache: :untouched} = by[id].after
      end

      for id <-
            ~w(R24 T16 T21-s1 T25 T25-71 R27-a R27-b R27-b-fresh R27-c R28-warm R28-fresh R29-newer
               R29-older R29-keychange T19-recovered T19-pin) do
        assert Case.layer2?(by[id]), id
        assert by[id].client.default == :snapshot, id
        assert %{state_sequence: :snapshot, installed: :snapshot} = by[id].after
      end

      assert by["R24"].after.log == [
               "signing key list update failed (signing key list version 1 is older than 2); using version 2"
             ]

      assert by["T16"].after.log == ["signing key list version 2 conflicts with the stored one"]
      assert by["T24"].after.root_version == :absent
      assert by["T18"].after.root_version == 2

      for {id, v} <- [
            {"R27-a", 2},
            {"R27-b", 2},
            {"R27-b-fresh", 2},
            {"R27-c", 3},
            {"R29-keychange", 4},
            {"T19", 2},
            {"T19-min", 2},
            {"T19-recovered", 2},
            {"T19-pin", 2},
            {"R29-newer", 3},
            {"R29-older", 3}
          ],
          do: assert(by[id].after.root_version == v, id)

      assert by["T25"].transform == {ChainTest.Mirror.KmsShaped, %{der_bytes: 70}}
      assert by["T25-71"].transform == {ChainTest.Mirror.KmsShaped, %{der_bytes: 71}}

      for {id, gate} <- [
            {"T15-list", "T15"},
            {"T21", "T21-s1"},
            {"T25-71", "T25"},
            {"R27-b", "R27-a"},
            {"R27-c", "R27-b"},
            {"R28-fresh", "R28-warm"},
            {"R28-floor", "R28-warm"},
            {"R27-b-fresh", "R27-a"}
          ],
          do: assert(Case.gate(by[id]) == gate, id)

      assert by["R29-newer"].client_config.root == {:test_root, :shared_v2}
      assert by["R29-older"].client_config.root == {:test_root, :v1}
      assert by["R29-newer"].after.roots_kept == [2, 3]
      assert by["R29-older"].after.roots_kept == [2, 3]
      assert by["R29-keychange"].after.roots_kept == [2, 3, 4]
      assert by["R29-keychange"].client_config.root == {:test_root, :keychange_v3}

      # The attacker's list is what the warm home holds.
      for id <- ~w(T19 T19-recovered T19-pin),
          do:
            assert(by[id].setup == {ChainTest.Conformance.Setup.StoredList, %{list: :l_i1_high}})

      assert by["T15-prefix"].transform == {ChainTest.Mirror.TestBatch, %{prefix: :signing_keys}}
      assert by["T15-unprefixed"].transform == {ChainTest.Mirror.TestBatch, %{prefix: :none}}
      refute Map.has_key?(by["R27-b-fresh"], :setup)

      assert by["R28-floor"].setup ==
               {ChainTest.Conformance.Setup.ScopedFloor, %{keys: [:s1, :s2]}}

      assert by["T26"].setup == {ChainTest.Conformance.Setup.ScopedFloor, %{issued_after: 600}}
      assert by["T26"].client.default == {:fail, "batch issued at"}

      assert by["T26-skew"].setup ==
               {ChainTest.Conformance.Setup.ScopedFloor, %{issued_after: 200}}
    end
  end

  describe "roots_kept" do
    test "load: a non-empty list of root versions", %{tmp_dir: tmp} do
      ok = Map.put(@t2, :after, %{roots_kept: [2, 3]})
      assert {:ok, _} = Case.load(write(tmp, [@l2_t0, ok]))

      for bad <- [[], [0], [-1], "2", [2, :three]] do
        assert {:error, _} =
                 Case.load(write(tmp, [@l2_t0, Map.put(@t2, :after, %{roots_kept: bad})])),
               inspect(bad)
      end
    end

    test "judge: the case's own roots.json holds every version named" do
      c = Map.put(@t0, :after, %{roots_kept: [2, 3]})
      kept = fn files -> Map.put(view(), :roots_files, files) end

      assert %Result{class: :pass} = judged(c, after: kept.(%{"abc/roots.json" => [2, 3, 4]}))

      assert %Result{class: :fail, detail: d} =
               judged(c, after: kept.(%{"abc/roots.json" => [3], "other/roots.json" => [2, 3]}))

      assert d =~ "roots_kept" and d =~ "[2]"

      assert %Result{class: :fail, detail: d} = judged(c, after: kept.(%{}))
      assert d =~ "roots_kept"

      assert %Result{class: :fail, detail: d} =
               judged(c, after: kept.(%{"abc/roots.json" => {:error, "not a list"}}))

      assert d =~ "not a list"
    end
  end
end
