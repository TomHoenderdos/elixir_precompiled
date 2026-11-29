# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.EnvTest do
  use ExUnit.Case, async: true
  alias Precompiled.Device.Env

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    os = Path.join(dir, "os-release")
    File.write!(os, "NERVES_SYSTEM_NAME=nerves_system_rpi4\nNERVES_SYSTEM_VERSION=2.2.1\n")
    mounts = Path.join(dir, "mounts")

    File.write!(
      mounts,
      "/dev/root / squashfs ro,relatime 0 0\n/dev/mmcblk0p7 /root f2fs rw,nodev,relatime 0 0\n"
    )

    lib = Path.join(dir, "lib")
    # :ssh is an atom in every VM; a release that ships it without starting it.
    for d <- ["ssh-5.2.4", "logger-1.20.3", "not_an_app", "zz_never_an_atom_qq-1.0.0"],
        do: File.mkdir_p!(Path.join(lib, d))

    opts = [
      os_release_paths: [os],
      mounts_path: mounts,
      kv: fn -> %{"nerves_fw_platform" => "rpi4", "nerves_fw_architecture" => "aarch64"} end,
      loaded: [{:logger, ~c"logger", ~c"1.20.4"}, {:kernel, ~c"k", ~c"10.4"}],
      lib_dir: lib,
      otp: "29",
      elixir: "1.20.3",
      cpu: "aarch64-unknown-linux-gnu"
    ]

    %{opts: opts}
  end

  test "collects every fact from its source", %{opts: opts} do
    env = Env.load(opts)
    assert env.system == {"nerves_system_rpi4", "2.2.1"}
    assert {env.platform, env.arch} == {"rpi4", "aarch64"}
    assert {env.otp, env.elixir, env.cpu} == {"29", "1.20.3", "aarch64-unknown-linux-gnu"}
    assert {"/root", ["rw", "nodev", "relatime"]} in env.mounts
  end

  test "present apps: loaded ones at their loaded version, release lib dirs for the rest (Q1)",
       %{opts: opts} do
    env = Env.load(opts)
    assert env.present[:logger] == %{vsn: "1.20.4", loaded?: true}
    assert env.present[:kernel] == %{vsn: "10.4", loaded?: true}
    assert env.present[:ssh] == %{vsn: "5.2.4", loaded?: false}
    refute Map.has_key?(env.present, :not_an_app)
    assert Enum.all?(Map.keys(env.present), &is_atom/1)
    # A release app nothing has named yet is still present: the release's
    # lib dir is the firmware's own.
    assert Enum.any?(env.present, fn {app, info} ->
             Atom.to_string(app) == "zz_never_an_atom_qq" and
               info == %{vsn: "1.0.0", loaded?: false}
           end)

    assert map_size(env.present) == 4
  end

  test "a host without Nerves files and without KV: system and platform nil", %{
    opts: opts,
    tmp_dir: dir
  } do
    env =
      Env.load(
        Keyword.merge(opts,
          os_release_paths: [Path.join(dir, "x")],
          kv: fn -> nil end,
          lib_dir: Path.join(dir, "nolib")
        )
      )

    assert env.system == nil
    assert env.platform == nil
    assert env.present[:logger].vsn == "1.20.4"
  end

  test "a lib dir splits at the first dash before a digit: pre-releases, dashed names, OTP vsns",
       %{opts: opts, tmp_dir: dir} do
    lib = Path.join(dir, "lib2")

    for d <- ["crypto-6.0.0-rc.1", "ex_unit-1.20.3-dev", "ssl-11.7.8.1", "eex-x.y"],
        do: File.mkdir_p!(Path.join(lib, d))

    env = Env.load(Keyword.merge(opts, loaded: [], lib_dir: lib))
    assert env.present[:crypto] == %{vsn: "6.0.0-rc.1", loaded?: false}
    assert env.present[:ex_unit] == %{vsn: "1.20.3-dev", loaded?: false}
    assert env.present[:ssl] == %{vsn: "11.7.8.1", loaded?: false}
    refute Map.has_key?(env.present, :eex)
  end

  test "a missing mounts file gives no mounts", %{opts: opts, tmp_dir: dir} do
    assert Env.load(Keyword.put(opts, :mounts_path, Path.join(dir, "nomounts"))).mounts == []
  end

  describe "the target the firmware was built for (0.10.4)" do
    test "given, it is taken as is", %{opts: opts} do
      assert Env.load(Keyword.put(opts, :mix_target, "rpi4")).mix_target == "rpi4"
    end

    # This VM has no nerves_runtime.
    test "read by default from Nerves.Runtime, which is not here: not known", %{opts: opts} do
      assert Env.load(opts).mix_target == nil
    end

    # A module whose beam is written to `ebin` and, unless load? is false,
    # loaded from that file as a release loads its own: :code.which/1 then
    # names that file.
    defp runtime_at(ebin, name, body, load? \\ true) do
      mod = Module.concat([__MODULE__, name])
      [{^mod, bin}] = Code.compile_string("defmodule #{inspect(mod)} do\n#{body}\nend")
      :code.delete(mod)
      :code.purge(mod)
      File.mkdir_p!(ebin)
      file = Path.join(ebin, "#{mod}.beam")
      File.write!(file, bin)
      if load?, do: {:module, ^mod} = :code.load_abs(String.to_charlist(Path.rootname(file)))

      on_exit(fn ->
        :code.purge(mod)
        :code.delete(mod)
        :code.purge(mod)
      end)

      mod
    end

    defp release_ebin(lib), do: Path.join([lib, "nerves_runtime-0.13.13", "ebin"])

    @target "def mix_target(), do: Function.identity(:rpi3)"

    test "the release's own nerves_runtime answers, as a string", %{tmp_dir: dir} do
      lib = Path.join(dir, "lib")
      mod = runtime_at(release_ebin(lib), RuntimeOwn, @target)
      assert Env.firmware_mix_target(mod, lib) == "rpi3"
    end

    # An embedded release loads every module at boot; an interactive one
    # loads it on first use, from the release's own lib dir.
    test "a module the release ships but has not loaded is loaded from there", %{tmp_dir: dir} do
      lib = Path.join(dir, "lib")
      ebin = release_ebin(lib)
      mod = runtime_at(ebin, RuntimeUnloaded, @target, false)
      true = :code.add_pathz(String.to_charlist(ebin))
      on_exit(fn -> :code.del_path(String.to_charlist(ebin)) end)

      assert :code.is_loaded(mod) == false
      assert Env.firmware_mix_target(mod, lib) == "rpi3"
    end

    # A firmware without nerves_runtime could have one from this tool's
    # store, whose constant is the portal's build target: never read.
    test "a module from anywhere but the release's lib dir is not known", %{tmp_dir: dir} do
      lib = Path.join(dir, "lib")

      for {ebin, name} <- [
            {Path.join([dir, "store", "nerves_runtime-0.13.13", "ebin"]), RuntimeStore},
            {Path.join([dir, "lib2", "nerves_runtime-0.13.13", "ebin"]), RuntimeSibling},
            {Path.join(lib, "ebin"), RuntimeShallow},
            {Path.join([lib, "nerves_runtime-0.13.13", "ebin", "sub"]), RuntimeDeep},
            {Path.join([lib, "nerves_runtime-0.13.13", "priv"]), RuntimePriv},
            {Path.join([lib, "..", "ebin"]), RuntimeDotDot}
          ] do
        mod = runtime_at(ebin, name, @target)
        assert Env.firmware_mix_target(mod, lib) == nil, ebin
      end
    end

    test "nothing outside the release's lib dir is loaded to ask it", %{tmp_dir: dir} do
      ebin = Path.join([dir, "store", "nerves_runtime-0.13.13", "ebin"])
      mod = runtime_at(ebin, RuntimeNotLoaded, @target, false)
      true = :code.add_pathz(String.to_charlist(ebin))
      on_exit(fn -> :code.del_path(String.to_charlist(ebin)) end)

      assert Env.firmware_mix_target(mod, Path.join(dir, "lib")) == nil
      assert :code.is_loaded(mod) == false
    end

    # Every store entry carries the store's provenance file: one in the
    # release's lib dir means the store was put there.
    test "an app dir of this tool's store is not known, even in the lib dir", %{tmp_dir: dir} do
      lib = Path.join(dir, "lib")
      mod = runtime_at(release_ebin(lib), RuntimeEntry, @target)
      File.write!(Path.join([lib, "nerves_runtime-0.13.13", ".precompiled.json"]), "{}")
      assert Env.firmware_mix_target(mod, lib) == nil
    end

    test "no mix_target/0, an answer that is not a target, a raise or an exit: not known",
         %{tmp_dir: dir} do
      lib = Path.join(dir, "lib")

      for {name, body} <- [
            # nerves_runtime before 0.13.0 has target/0 instead.
            {RuntimeOld, ~s|def target(), do: "target"|},
            {RuntimeString, ~s|def mix_target(), do: Function.identity("rpi3")|},
            {RuntimeNil, "def mix_target(), do: Function.identity(nil)"},
            {RuntimeTrue, "def mix_target(), do: Function.identity(true)"},
            {RuntimeEmpty, ~s|def mix_target(), do: Function.identity(:"")|},
            {RuntimeArity, "def mix_target(_), do: :rpi3"},
            {RuntimeRaise, ~s|def mix_target(), do: raise(Function.identity("boom"))|},
            {RuntimeExit, "def mix_target(), do: exit(Function.identity(:boom))"},
            {RuntimeThrow, "def mix_target(), do: throw(Function.identity(:boom))"}
          ] do
        mod = runtime_at(release_ebin(lib), name, body)
        assert Env.firmware_mix_target(mod, lib) == nil, inspect(name)
      end
    end

    # A module loaded under another file name (:code.load_binary/3 takes
    # any) is not the release's own beam of it.
    test "a module loaded from a file named for another module is not known", %{tmp_dir: dir} do
      lib = Path.join(dir, "lib")
      mod = runtime_at(release_ebin(lib), RuntimeNamed, @target, false)
      bin = File.read!(Path.join(release_ebin(lib), "#{mod}.beam"))
      other = String.to_charlist(Path.join(release_ebin(lib), "Elixir.Nerves.Runtime.beam"))
      {:module, ^mod} = :code.load_binary(mod, other, bin)

      assert :code.which(mod) == other
      assert Env.firmware_mix_target(mod, lib) == nil
    end

    # The module that answers must be the one checked: here the release's
    # beam is the one :code.which/1 names before loading, and the load
    # (another process could load it first) takes one from elsewhere.
    test "a module loaded from elsewhere after the check is not known", %{tmp_dir: dir} do
      lib = Path.join(dir, "lib")
      ebin = release_ebin(lib)
      mod = runtime_at(ebin, RuntimeSwapped, @target, false)
      true = :code.add_pathz(String.to_charlist(ebin))
      on_exit(fn -> :code.del_path(String.to_charlist(ebin)) end)

      store = Path.join([dir, "store", "nerves_runtime-0.13.13", "ebin"])
      File.mkdir_p!(store)
      File.cp!(Path.join(ebin, "#{mod}.beam"), Path.join(store, "#{mod}.beam"))
      from_store = String.to_charlist(Path.join(store, "#{mod}"))

      load = fn ^mod ->
        {:module, ^mod} = :code.load_abs(from_store)
        true
      end

      assert Env.firmware_mix_target(mod, lib, load) == nil
      assert :code.which(mod) == from_store ++ ~c".beam"

      # The same load from the checked beam answers.
      :code.purge(mod)
      :code.delete(mod)
      assert Env.firmware_mix_target(mod, lib, &Code.ensure_loaded?/1) == "rpi3"
    end

    test "a module that does not exist is not known", %{tmp_dir: dir} do
      assert Env.firmware_mix_target(Nerves.Runtime, Path.join(dir, "lib")) == nil
      assert Env.firmware_mix_target(:zz_precompiled_no_such_module, dir) == nil
    end
  end
end
