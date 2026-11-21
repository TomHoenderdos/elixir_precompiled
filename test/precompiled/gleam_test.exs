# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.GleamTest do
  use ExUnit.Case, async: true

  alias Precompiled.Gleam

  @moduletag :tmp_dir

  test "reads the release gleam --version prints" do
    assert Gleam.parse_version("gleam 1.19.2\n") == {:ok, "1.19.2"}
    assert Gleam.parse_version("gleam 1.19.0-rc3") == {:ok, "1.19.0-rc3"}

    for out <- ["1.19.2", "gleam 1.19", "", "gleam 1.19.2 x"],
        do: assert(Gleam.parse_version(out) == :error)
  end

  test "a gleam build carries manager gleam and a gleam compile input" do
    assert Gleam.build?(%{
             "manager" => "gleam",
             "compile_inputs" => [%{"kind" => "gleam", "version" => "1.19.2"}]
           })

    refute Gleam.build?(%{"manager" => "gleam", "compile_inputs" => []})

    refute Gleam.build?(%{
             "manager" => "mix",
             "compile_inputs" => [%{"kind" => "gleam", "version" => "1.19.2"}]
           })

    refute Gleam.build?(%{})
  end

  # A Gleam dependency compiled from source needs the compiler caches of its
  # Gleam dependencies, which a build does not carry: gleam builds go in
  # together or not at all.
  describe "blocker/3" do
    test "none when every Gleam dependency of the env takes a gleam build", %{tmp_dir: dir} do
      assert Gleam.blocker(
               [:gleam_stdlib, :gleam_json],
               MapSet.new([:gleam_json, :gleam_stdlib]),
               dir
             ) == nil

      assert Gleam.blocker([], MapSet.new(), dir) == nil
    end

    test "the first Gleam dependency that compiles from source", %{tmp_dir: dir} do
      assert Gleam.blocker(
               [:gleam_stdlib, :gleam_json, :lustre],
               MapSet.new([:gleam_stdlib]),
               dir
             ) ==
               "gleam_json"
    end

    test "the project itself when it has Gleam code", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "src/app"))
      File.write!(Path.join(dir, "src/app/x.gleam"), "pub fn f() { 1 }\n")
      assert Gleam.blocker([:gleam_stdlib], MapSet.new([:gleam_stdlib]), dir) == "this project"

      other = Path.join(dir, "other")
      File.mkdir_p!(other)
      File.write!(Path.join(other, "gleam.toml"), ~s(name = "x"\n))
      assert Gleam.blocker([:gleam_stdlib], MapSet.new([:gleam_stdlib]), other) == "this project"
    end
  end
end
