defmodule Precompiled.DriftTest do
  # Closure drift (the portal's compile-time call edges): a closure member
  # the build's compile never reached may be at another version here, but
  # only as a hit of this run whose modules clash with nothing the build
  # looked up or defines. Everything else misses as before.
  use ExUnit.Case, async: true
  alias Precompiled.{Drift, Match}

  @spark_here {:hex, :spark, "2.7.9", "inner", [:mix], [], "hexpm", "SPARK279"}
  @ash {:hex, :ash, "3.5.2", "inner", [:mix],
        [{:spark, "~> 2.7", [hex: :spark, repo: "hexpm", optional: false]}], "hexpm", "ASHOUTER"}
  @lock %{spark: @spark_here, ash: @ash}

  @edges %{
    "v" => 1,
    "reached" => [],
    "names" => ["Elixir.Ash.Missing"],
    "apps" => %{"spark" => "spark"}
  }

  defp build(edges) do
    b = %{
      "elixir" => "1.20.3",
      "otp" => "29",
      "dep_env" => "prod",
      "system_version" => nil,
      "deps" => %{"spark" => %{"version" => "2.7.8", "checksum" => "SPARKOUTER"}},
      "compile_env" => [],
      "package_checksum" => "ASHOUTER"
    }

    b = if edges, do: Map.put(b, "edges", edges), else: b

    %{
      "target" => "pure_elixir",
      "ebin" => [%{"path" => "ebin/Elixir.Ash.beam"}],
      "priv" => [],
      "build" => b
    }
  end

  defp doc(build), do: %{"format" => 2, "versions" => %{"3.5.2" => %{"builds" => [build]}}}

  defp ctx(over \\ []) do
    Map.merge(
      %{
        name: "ash",
        version: "3.5.2",
        lock_entry: @ash,
        lock: @lock,
        system: {"host", ""},
        elixir: "1.20.3",
        otp: "29",
        dep_env: "prod",
        config: fn _app, _path -> :error end
      },
      Map.new(over)
    )
  end

  defp spark_hit(modules \\ ["Elixir.Spark", "Elixir.Spark.Dsl"]),
    do: %{"spark" => %{version: "2.7.9", modules: modules}}

  test "an unreached member at another version is a hit when it is served in this run" do
    assert {:ok, _, _} = Match.select_reason(doc(build(@edges)), ctx(drift: spark_hit()))
  end

  test "without the run's hits, or without edges, the strict reason stands" do
    assert {:miss, %{code: :closure_mismatch}} = Match.select_reason(doc(build(@edges)), ctx())

    assert {:miss, %{code: :closure_mismatch}} =
             Match.select_reason(doc(build(nil)), ctx(drift: spark_hit()))
  end

  test "a member the build reached must match exactly" do
    edges = %{@edges | "reached" => ["spark"]}

    assert {:miss, %{code: :closure_mismatch}} =
             Match.select_reason(doc(build(edges)), ctx(drift: spark_hit()))
  end

  test "a drifted member compiled from source misses" do
    assert {:miss, %{code: :closure_drift_unserved, args: ["spark", "2.7.8", "2.7.9"]}} =
             Match.select_reason(doc(build(@edges)), ctx(drift: %{}))

    other = %{"spark" => %{version: "2.7.10", modules: ["Elixir.Spark"]}}

    assert {:miss, %{code: :closure_drift_unserved}} =
             Match.select_reason(doc(build(@edges)), ctx(drift: other))
  end

  test "a drifted member whose modules clash misses" do
    for module <- ["Elixir.Ash.Missing", "Elixir.Ash", "Elixir.Enum", "lists"] do
      assert {:miss, %{code: :closure_drift_clash, args: ["spark", "2.7.9", ^module]}} =
               Match.select_reason(doc(build(@edges)), ctx(drift: spark_hit([module]))),
             module
    end
  end

  test "a direct dependency whose OTP app differs misses" do
    edges = %{@edges | "apps" => %{"spark" => "spark_core"}}

    assert {:miss, %{code: :closure_drift_app, args: ["spark"]}} =
             Match.select_reason(doc(build(edges)), ctx(drift: spark_hit()))
  end

  test "the package's own requirement must accept the version here" do
    ash = put_elem(@ash, 5, [{:spark, "== 2.7.8", []}])

    assert {:miss, %{code: :closure_mismatch}} =
             Match.select_reason(doc(build(@edges)), ctx(lock_entry: ash, drift: spark_hit()))
  end

  test "edges the client cannot use are strict" do
    for edges <- [
          %{@edges | "reached" => "all"},
          %{@edges | "names" => "many"},
          %{@edges | "v" => 2},
          %{@edges | "names" => [1]}
        ] do
      assert Drift.edges(edges) == nil

      assert {:miss, %{code: :closure_mismatch}} =
               Match.select_reason(doc(build(edges)), ctx(drift: spark_hit()))
    end
  end

  test "a checksum change at the same version is strict" do
    lock = %{@lock | spark: put_elem(@spark_here, 2, "2.7.8")}

    assert {:miss, %{code: :closure_checksum}} =
             Match.select_reason(doc(build(@edges)), ctx(lock: lock, drift: spark_hit()))
  end

  describe "settle/2" do
    defp hit(module), do: {:hit, %{"ebin" => [%{"path" => "ebin/#{module}.beam"}]}}

    test "a chain of drifts settles whatever order the retries come in" do
      # c drifts on b, b drifts on a, a is a plain hit.
      on = fn dep -> fn hits -> if Map.has_key?(hits, dep), do: hit(dep), else: :miss end end

      decisions = [
        {"c", "1", {:retry, on.("b")}},
        {"b", "1", {:retry, on.("a")}},
        {"a", "1", hit("a")}
      ]

      assert %{"b" => {:hit, _}, "c" => {:hit, _}} = Drift.settle(decisions)
      assert %{"b" => {:hit, _}, "c" => {:hit, _}} = Drift.settle(Enum.reverse(decisions))
    end

    test "a member that never becomes a hit leaves its dependents missing" do
      decisions = [
        {"b", "1", {:retry, fn hits -> if hits["a"], do: hit("b"), else: :miss end}},
        {"a", "1", {:retry, fn _ -> :miss end}}
      ]

      assert Drift.settle(decisions) == %{"a" => :miss, "b" => :miss}
    end
  end
end
