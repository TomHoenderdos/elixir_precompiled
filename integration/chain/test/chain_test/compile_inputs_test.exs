# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.CompileInputsTest do
  use ExUnit.Case, async: true

  alias ChainTest.CompileInputs

  @rpi4 {"nerves_system_rpi4", "2.2.1"}

  defp build(items), do: %{"build" => %{"compile_inputs" => items}}

  test "a build without compile_inputs, or with this target's mix_target, is selectable" do
    assert CompileInputs.selectable?(%{"build" => %{}}, @rpi4)
    assert CompileInputs.selectable?(build([]), @rpi4)
    assert CompileInputs.selectable?(build([%{"kind" => "mix_target", "value" => "rpi4"}]), @rpi4)
  end

  test "another target, a probe or an item the harness does not judge counts the build out" do
    probe = %{
      "kind" => "probe",
      "of" => "module",
      "answer" => "absent",
      "name" => "Elixir.Decimal",
      "declared" => ["decimal"],
      "definers" => ["decimal"]
    }

    refute CompileInputs.selectable?(
             build([%{"kind" => "mix_target", "value" => "rpi0_2"}]),
             @rpi4
           )

    refute CompileInputs.selectable?(build([probe]), @rpi4)

    refute CompileInputs.selectable?(
             build([%{"kind" => "env", "name" => "CC", "set_by" => "build"}]),
             @rpi4
           )

    refute CompileInputs.selectable?(build("x"), @rpi4)
  end

  test "a host env item holds when the variable is now what the build saw" do
    enc = &Base.url_encode64(:erlang.term_to_binary(&1), padding: false)
    item = &%{"kind" => "env", "name" => "GITHUB_TOKEN", "set_by" => "host", "value" => &1}
    unset = fn _ -> nil end
    set = fn "GITHUB_TOKEN" -> "t" end

    assert CompileInputs.selectable?(build([item.(enc.(:error))]), @rpi4, unset)
    refute CompileInputs.selectable?(build([item.(enc.(:error))]), @rpi4, set)
    assert CompileInputs.selectable?(build([item.(enc.({:ok, "t"}))]), @rpi4, set)
    refute CompileInputs.selectable?(build([item.(enc.({:ok, "u"}))]), @rpi4, set)
    refute CompileInputs.selectable?(build([item.(enc.(:other))]), @rpi4, unset)
    refute CompileInputs.selectable?(build([item.("not base64!")]), @rpi4, unset)

    long = String.duplicate("t", 4096)
    zipped = Base.url_encode64(:erlang.term_to_binary({:ok, long}, compressed: 9), padding: false)
    refute CompileInputs.selectable?(build([item.(zipped)]), @rpi4, fn _ -> long end)
  end
end
