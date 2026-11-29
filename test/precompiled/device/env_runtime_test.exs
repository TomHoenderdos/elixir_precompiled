# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.EnvRuntimeTest do
  # Defines Nerves.Runtime itself, the module every Env.load/1 asks by
  # default: not async, so no other test's Env.load/1 runs beside it.
  use ExUnit.Case, async: false
  alias Precompiled.Device.Env

  @moduletag :tmp_dir

  setup do
    on_exit(&purge/0)
  end

  defp purge() do
    :code.purge(Nerves.Runtime)
    :code.delete(Nerves.Runtime)
    :code.purge(Nerves.Runtime)
  end

  # A stand-in for nerves_runtime 0.13.x's module, written to `ebin` and
  # loaded from that file, as a release loads its own.
  defp nerves_runtime_at(ebin) do
    source = """
    defmodule Nerves.Runtime do
      @mix_target :rpi3
      def mix_target(), do: Function.identity(@mix_target)
    end
    """

    [{Nerves.Runtime, bin}] = Code.compile_string(source)
    purge()
    File.mkdir_p!(ebin)
    file = Path.join(ebin, "Elixir.Nerves.Runtime.beam")
    File.write!(file, bin)
    {:module, Nerves.Runtime} = :code.load_abs(String.to_charlist(Path.rootname(file)))
  end

  defp load(dir, lib),
    do:
      Env.load(
        lib_dir: lib,
        kv: fn -> nil end,
        os_release_paths: [],
        mounts_path: Path.join(dir, "nomounts")
      )

  test "Env.load/1 reads the target from the release's own Nerves.Runtime", %{tmp_dir: dir} do
    lib = Path.join(dir, "lib")
    nerves_runtime_at(Path.join([lib, "nerves_runtime-0.13.13", "ebin"]))
    assert load(dir, lib).mix_target == "rpi3"
  end

  test "Env.load/1 does not read a Nerves.Runtime loaded from elsewhere", %{tmp_dir: dir} do
    lib = Path.join(dir, "lib")
    File.mkdir_p!(Path.join([lib, "nerves_runtime-0.13.13", "ebin"]))
    nerves_runtime_at(Path.join([dir, "store", "nerves_runtime-0.13.13", "ebin"]))
    # It answers; only where it was loaded from refuses it.
    assert apply(Nerves.Runtime, :mix_target, []) == :rpi3
    assert load(dir, lib).mix_target == nil
  end
end
