# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule DeviceFixture.MixProject do
  use Mix.Project

  @app :device_fixture
  @all_targets [:qemu_aarch64, :rpi4, :rpi0_2]
  # DEVICE_FIXTURE=replace: firmware copies of the apps the replace suite
  # swaps, and the prober that calls them (README.md, "Replace scenarios").
  @replace? System.get_env("DEVICE_FIXTURE") == "replace"

  def project do
    [
      app: @app,
      version: "0.1.0",
      elixir: "~> 1.18",
      archives: [nerves_bootstrap: "~> 1.17"],
      elixirc_paths: if(@replace?, do: ["lib", "lib_replace"], else: ["lib"]),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [{@app, release()}]
    ]
  end

  def application do
    [extra_applications: [:logger, :runtime_tools], mod: {DeviceFixture.Application, []}]
  end

  def cli do
    [preferred_targets: [run: :host, test: :host]]
  end

  # No :mix anywhere: the release must not contain it (checked on the device).
  defp deps do
    [
      {:nerves, "~> 1.11", runtime: false},
      {:shoehorn, "~> 0.9.1"},
      {:ring_logger, "~> 0.11"},
      {:toolshed, "~> 0.4"},
      {:precompiled, path: "../../..", targets: @all_targets},
      {:castore, "~> 1.0", targets: @all_targets},
      {:nerves_runtime, "~> 0.13", targets: @all_targets},
      {:nerves_pack, "~> 0.7", targets: @all_targets},
      {:nerves_system_qemu_aarch64, "0.5.1", runtime: false, targets: :qemu_aarch64},
      {:nerves_system_rpi4, "2.2.1", runtime: false, targets: :rpi4},
      {:nerves_system_rpi0_2, "2.2.1", runtime: false, targets: :rpi0_2}
    ] ++ replace_deps()
  end

  defp replace_deps() do
    if @replace? do
      [
        {:recon, "2.5.6", targets: @all_targets},
        {:circuits_gpio, "2.3.1", targets: @all_targets},
        {:trie_hard, "0.3.0", targets: @all_targets},
        {:rustler, "0.38.0", targets: @all_targets},
        {:rustler_precompiled, "0.10.1", targets: @all_targets}
      ]
    else
      []
    end
  end

  def release do
    [
      overwrite: true,
      cookie: "#{@app}_cookie",
      include_erts: &Nerves.Release.erts/0,
      steps: [&Nerves.Release.init/1, :assemble] ++ shake_steps(),
      strip_beams: Mix.env() == :prod or [keep: ["Docs"]]
    ]
  end

  # DEVICE_SHAKE=Mod.fun/arity: a tree-shaken firmware copy of Mod, made in
  # the assembled release before the image is packed (rel/shake.exs).
  defp shake_steps() do
    case System.get_env("DEVICE_SHAKE", "") do
      "" ->
        []

      spec ->
        Code.require_file("rel/shake.exs", __DIR__)
        [&DeviceFixture.Shake.run(&1, spec)]
    end
  end
end
