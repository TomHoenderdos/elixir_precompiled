# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.MatchKindTest do
  # Format 3: an entry's kind comes from its own fields (Match.kind/1). The
  # markers are counted, never matched in order, and a marker of the wrong
  # type makes the entry malformed, so no entry reaches a tier its fields
  # do not name. The device takes only regular entries that are neither
  # closure-only nor deterministic siblings.
  use ExUnit.Case, async: true

  import Precompiled.DeviceFixture
  alias Precompiled.Device.Rules
  alias Precompiled.Match

  @fp [
    %{
      "app" => "kino",
      "path" => "priv/assets/Kino_VegaLite/uxwh53kfq2wszgf23hqwgkuiza.tar.gz",
      "sha256" => String.duplicate("a", 64),
      "size" => 10,
      "mode" => 33_188
    }
  ]
  @reloc %{"deps" => "/d", "build" => "/b", "second" => %{}, "third" => %{}, "files" => []}

  # {label, change to a regular entry, kind}
  @table [
    {"no marker", [], :regular},
    {"host_native target", [target: "host_native"], :host_native},
    {"foreign entries", [entry: {"foreign_priv", @fp}], :foreign},
    {"foreign target", [build: {"foreign_priv_target", "kino"}], :foreign},
    {"foreign entries and target: one kind",
     [entry: {"foreign_priv", @fp}, build: {"foreign_priv_target", "kino"}], :foreign},
    {"relocation", [entry: {"relocation", @reloc}], :relocated},
    {"host_native and foreign", [target: "host_native", entry: {"foreign_priv", @fp}],
     :malformed},
    {"host_native and foreign target",
     [target: "host_native", build: {"foreign_priv_target", "kino"}], :malformed},
    {"host_native and relocation", [target: "host_native", entry: {"relocation", @reloc}],
     :malformed},
    {"foreign and relocation", [entry: {"foreign_priv", @fp}, entry: {"relocation", @reloc}],
     :malformed},
    {"foreign target and relocation",
     [build: {"foreign_priv_target", "kino"}, entry: {"relocation", @reloc}], :malformed},
    {"all three",
     [target: "host_native", entry: {"foreign_priv", @fp}, entry: {"relocation", @reloc}],
     :malformed},
    {"relocation null", [entry: {"relocation", nil}], :malformed},
    {"relocation a list", [entry: {"relocation", []}], :malformed},
    {"relocation a string", [entry: {"relocation", "x"}], :malformed},
    {"foreign_priv null", [entry: {"foreign_priv", nil}], :regular},
    {"foreign_priv empty", [entry: {"foreign_priv", []}], :regular},
    {"foreign_priv a map", [entry: {"foreign_priv", %{}}], :malformed},
    {"foreign_priv a string", [entry: {"foreign_priv", "x"}], :malformed},
    {"foreign_priv a number", [entry: {"foreign_priv", 1}], :malformed},
    {"foreign target a number", [build: {"foreign_priv_target", 1}], :malformed},
    {"foreign target null", [build: {"foreign_priv_target", nil}], :malformed},
    {"foreign target a map", [build: {"foreign_priv_target", %{}}], :malformed},
    {"closure_only true", [entry: {"closure_only", true}], :regular},
    {"closure_only false", [entry: {"closure_only", false}], :regular},
    {"closure_only true on host_native", [target: "host_native", entry: {"closure_only", true}],
     :host_native},
    {"closure_only a string", [entry: {"closure_only", "yes"}], :malformed},
    {"closure_only a number", [entry: {"closure_only", 1}], :malformed},
    {"closure_only null", [entry: {"closure_only", nil}], :malformed},
    {"build null", [entry: {"build", nil}], :malformed},
    {"build a list", [entry: {"build", []}], :malformed},
    {"build a string", [entry: {"build", "x"}], :malformed},
    {"no build", [drop: "build"], :malformed},
    {"target \"host\"", [target: "host"], :malformed},
    {"target \"host\" with host-native fields", [target: "host", build: {"triple", "x"}],
     :malformed},
    {"target null", [target: nil], :regular},
    {"target a number", [target: 1], :regular},
    {"no target", [drop: "target"], :regular},
    {"a sibling", [build: {"erl_compiler_options", ["deterministic"]}], :regular}
  ]

  defp apply_changes(entry, changes) do
    Enum.reduce(changes, entry, fn
      {:target, t}, e -> Map.put(e, "target", t)
      {:entry, {k, v}}, e -> Map.put(e, k, v)
      {:build, {k, v}}, e -> Map.update!(e, "build", &Map.put(&1, k, v))
      {:drop, k}, e -> Map.delete(e, k)
    end)
  end

  test "kind/1, edge case by edge case" do
    for {label, changes, kind} <- @table do
      assert Match.kind(apply_changes(build(), changes)) == kind, label
    end
  end

  test "an entry that is not a map is malformed" do
    for entry <- ["x", 1, nil, [], [build()]] do
      assert Match.kind(entry) == :malformed, inspect(entry)
    end
  end

  # A device takes only a regular entry that is not closure-only and no
  # sibling: the same table, each entry alone in a version, built so that
  # the device's own rules would pass it.
  test "the device takes exactly the regular entries that are not closure-only or a sibling" do
    for {label, changes, kind} <- @table do
      entry = apply_changes(build(), changes)

      admitted? =
        kind == :regular and entry["closure_only"] != true and
          get_in(entry, ["build", "erl_compiler_options"]) == nil

      result = Rules.select_coded(manifest(%{"1.0.0" => [entry]}), "x", nil, ctx())

      cond do
        # A writer's foreign build alone: the device says why it never takes one.
        kind == :foreign and entry["foreign_priv"] not in [nil, []] ->
          assert {:miss, %{code: :foreign_priv_device}, "1.0.0"} = result, label

        not admitted? ->
          assert {:miss, %{code: :not_built_version}, "1.0.0"} = result, label

        # Admitted: the device's target rule judges a target that is no string.
        not is_binary(entry["target"]) ->
          assert {:miss, %{code: :malformed_entry}, "1.0.0"} = result, label

        true ->
          assert {:ok, "1.0.0", ^entry, _} = result, label
      end
    end
  end

  test "nearest_release/2 keeps every host-native build; rank decides among them" do
    hn = fn run -> %{"target" => "host_native", "build" => %{"run_id" => run}} end
    ok = [{hn.("r1"), :ok}, {hn.("r2"), :ok}]
    assert Match.nearest_release(ok, "") == ok
    assert Match.nearest_release(ok, "2.2.1") == ok
  end
end
