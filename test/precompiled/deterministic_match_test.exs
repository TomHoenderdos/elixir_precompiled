# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.DeterministicMatchTest do
  # Builds compiled with ERL_COMPILER_OPTIONS=deterministic: siblings, which
  # carry `build.erl_compiler_options`, taken only by a project whose own
  # ERL_COMPILER_OPTIONS is exactly `[deterministic]`, which takes nothing else.
  use ExUnit.Case, async: true
  alias Precompiled.Match

  @moduletag :tmp_dir

  @ash {:hex, :ash, "3.5.2", "inner", [:mix], [], "hexpm", "ASHOUTER"}

  @build %{
    "elixir" => "1.20.3",
    "otp" => "29",
    "otp_compiler" => "29.0",
    "dep_env" => "prod",
    "system_version" => nil,
    "deps" => %{},
    "compile_env" => [],
    "package_checksum" => "ASHOUTER",
    "run_id" => "r1"
  }

  @sibling Map.put(@build, "erl_compiler_options", ["deterministic"])

  defp pe(build, sha),
    do: %{
      "target" => "pure_elixir",
      "ebin" => [%{"path" => "ebin/ash.beam", "sha256" => sha}],
      "priv" => [],
      "build" => build
    }

  defp doc(builds),
    do: %{"format" => 3, "versions" => %{"3.5.2" => %{"builds" => builds}}}

  defp both(), do: doc([pe(@build, "plain"), pe(@sibling, "det")])

  defp ctx(dir, value, over \\ []) do
    env = %{"HOME" => dir, "ERL_COMPILER_OPTIONS" => value}

    Map.merge(
      %{
        name: "ash",
        version: "3.5.2",
        lock_entry: @ash,
        lock: %{ash: @ash},
        system: {"host", ""},
        elixir: "1.20.3",
        otp: "29",
        otp_full: "29.0",
        dep_env: "prod",
        config: fn _app, _path -> :error end,
        prefer: nil,
        manager: "mix",
        machine_env: &Map.get(env, &1),
        # A VM whose Elixir has not read the variable yet: the env decides.
        elixir_compiler_options: fn -> :undefined end
      },
      Map.new(over)
    )
    |> Precompiled.Fixture.from_hex()
  end

  defp sha({:ok, %{"ebin" => [%{"sha256" => sha}]}, _target}), do: sha

  # Elixir 1.18+ reads ERL_COMPILER_OPTIONS once per VM, on its first
  # compile (mix.exs itself), and compiles every later module with what it
  # read. A project that sets the variable later (in `project/0` or
  # config/config.exs) compiles its Elixir deps without it, while rebar3
  # and compile.erlang see it: no build is that compile.
  test "a variable set or cleared after Elixir read it misses, sibling or plain",
       %{tmp_dir: dir} do
    for {value, cached} <- [{"deterministic", []}, {nil, [:deterministic]}] do
      ctx = ctx(dir, value, elixir_compiler_options: fn -> cached end)

      assert {:miss, %{code: :erl_compiler_options, args: ["ERL_COMPILER_OPTIONS"], text: text}} =
               Match.select_reason(both(), ctx),
             inspect(value)

      assert text =~ "after this VM's first Elixir compile"
    end

    assert both()
           |> Match.select(
             ctx(dir, "deterministic", elixir_compiler_options: fn -> [:deterministic] end)
           )
           |> sha() == "det"

    assert both() |> Match.select(ctx(dir, nil, elixir_compiler_options: fn -> [] end)) |> sha() ==
             "plain"
  end

  test "a deterministic project takes the sibling, in either spelling", %{tmp_dir: dir} do
    for value <- ["deterministic", "[deterministic]"] do
      assert both() |> Match.select(ctx(dir, value)) |> sha() == "det"
    end
  end

  test "a project without the option takes the plain build and never a sibling",
       %{tmp_dir: dir} do
    assert both() |> Match.select(ctx(dir, nil)) |> sha() == "plain"

    assert {:miss, %{code: :not_built_version}} =
             Match.select_reason(doc([pe(@sibling, "det")]), ctx(dir, nil))
  end

  # A sibling's options other than exactly [deterministic] (none such is
  # written) is no build of a deterministic project either.
  test "a deterministic project never takes a build made without the option", %{tmp_dir: dir} do
    assert {:miss, %{code: :deterministic_not_built}} =
             Match.select_reason(doc([pe(@build, "plain")]), ctx(dir, "deterministic"))

    for options <- [[], ["deterministic", "debug_info"], "deterministic"] do
      odd = pe(Map.put(@build, "erl_compiler_options", options), "odd")

      assert {:miss, %{code: :erl_compiler_options, text: text}} =
               Match.select_reason(doc([odd]), ctx(dir, "deterministic")),
             inspect(options)

      assert text == "ERL_COMPILER_OPTIONS is deterministic, this build was made without it"
      assert {:miss, %{code: :not_built_version}} = Match.select_reason(doc([odd]), ctx(dir, nil))
    end
  end

  test "no sibling of a built version is its own reason; an unbuilt version stays one",
       %{tmp_dir: dir} do
    built = doc([pe(@build, "plain")])

    assert {:miss, %{code: :deterministic_not_built, args: ["3.5.2"], text: text}} =
             Match.select_reason(built, ctx(dir, "deterministic"))

    assert text == "no ERL_COMPILER_OPTIONS=deterministic build of 3.5.2 yet"

    assert {:miss, %{code: :not_built_version}} =
             Match.select_reason(doc([]), ctx(dir, "deterministic"))
  end

  test "any other value misses as before, siblings or not", %{tmp_dir: dir} do
    for value <- ["[deterministic,debug_info]", "deterministic.", "[no_line_info]"] do
      assert {:miss, %{code: :erl_compiler_options, args: ["ERL_COMPILER_OPTIONS"]}} =
               Match.select_reason(both(), ctx(dir, value)),
             value
    end
  end

  test "a closure-only sibling is read only with the env's closure", %{tmp_dir: dir} do
    sibling = Map.put(pe(@sibling, "det"), "closure_only", true)

    none = ctx(dir, "deterministic", env_closure: nil)

    assert {:miss, %{code: :deterministic_not_built}} =
             Match.select_reason(doc([pe(@build, "p"), sibling]), none)

    assert {:miss, %{code: :not_built_version}} = Match.select_reason(doc([sibling]), none)

    assert doc([sibling]) |> Match.select(ctx(dir, "deterministic", env_closure: [])) |> sha() ==
             "det"
  end
end
