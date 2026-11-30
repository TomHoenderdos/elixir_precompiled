# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.MixInstallTest do
  use ExUnit.Case, async: true
  alias Precompiled.Device.MixInstall

  describe "deps/1" do
    test "takes every shape Mix.install/2 takes" do
      assert MixInstall.deps([
               :recon,
               {:jason, "~> 1.4"},
               {:decimal, override: true},
               {:kino, "0.14.2", runtime: false}
             ]) ==
               {:ok,
                [
                  %{app: :recon, req: nil, start?: true},
                  %{app: :jason, req: "~> 1.4", start?: true},
                  %{app: :decimal, req: nil, start?: true},
                  %{app: :kino, req: "0.14.2", start?: false}
                ]}

      assert MixInstall.deps([]) == {:ok, []}
    end

    test "names a dep that is none of those shapes" do
      for dep <- ["recon", nil, true, {"recon", "1.0.0"}, {:recon, :x}, {:recon, "1.0.0", :x}, 1] do
        assert MixInstall.deps([:jason, dep]) == {:error, {:bad_dep, dep}}
      end

      assert MixInstall.deps([{:recon, [:not_keyword]}]) ==
               {:error, {:bad_dep, {:recon, [:not_keyword]}}}

      assert MixInstall.deps(:recon) == {:error, {:bad_dep, :recon}}
    end

    test "names a requirement that does not parse" do
      assert MixInstall.deps([{:jason, "~> x"}]) == {:error, {:bad_requirement, :jason, "~> x"}}

      assert MixInstall.deps([{:jason, "1.0", []}]) ==
               {:error, {:bad_requirement, :jason, "1.0"}}
    end

    test "refuses every dep option a device cannot honour, naming the dep and the option" do
      refused = [
        git: "https://github.com/x/y.git",
        github: "x/y",
        path: "../y",
        in_umbrella: true,
        ref: "abc",
        branch: "main",
        tag: "v1",
        submodules: true,
        sparse: "sub",
        subdir: "sub",
        depth: 1,
        organization: "acme",
        repo: "acme",
        hex: :other_name,
        env: :dev,
        compile: "make",
        manager: :rebar3,
        system_env: [{"CC", "clang"}],
        app: false,
        only: :test,
        targets: :rpi4,
        no_such_option: 1
      ]

      for {key, value} <- refused do
        assert MixInstall.deps([{:jason, "~> 1.4", [{key, value}]}]) ==
                 {:error, {:dep_option, :jason, key, value}},
               "#{key}"

        assert MixInstall.deps([{:jason, [{key, value}]}]) ==
                 {:error, {:dep_option, :jason, key, value}}
      end
    end

    test "honours or ignores the dep options that leave the build as Mix would make it" do
      kept = [
        override: true,
        optional: true,
        runtime: true,
        warn_if_outdated: true,
        hex: :jason,
        hex: "jason",
        repo: "hexpm",
        env: :prod,
        app: true,
        system_env: [],
        system_env: %{}
      ]

      for {key, value} <- kept do
        assert {:ok, [%{app: :jason, start?: true}]} =
                 MixInstall.deps([{:jason, "~> 1.4", [{key, value}]}]),
               "#{key}: #{inspect(value)}"
      end
    end
  end

  describe "options/2" do
    @defaults %{config: [], start?: true, verbose?: false}

    test "splits Mix.install/2's options from install/2's own" do
      assert MixInstall.options([], "1.20.3") == {:ok, @defaults, []}

      assert MixInstall.options([dir: "/data/x", quiet: true, max_closure: 3], "1.20.3") ==
               {:ok, @defaults, [dir: "/data/x", quiet: true, max_closure: 3]}
    end

    test "honours config:, start_applications: and verbose:" do
      config = [demo: [key: 1], other: []]

      assert MixInstall.options([config: config, start_applications: false], "1.20.3") ==
               {:ok, %{@defaults | config: config, start?: false}, []}

      # verbose: prints, whatever the firmware's quiet: says.
      assert MixInstall.options([verbose: true], "1.20.3") ==
               {:ok, %{@defaults | verbose?: true}, [quiet: false]}

      assert MixInstall.options([verbose: true, quiet: true], "1.20.3") ==
               {:error, {:mix_option, :quiet, true}}
    end

    test "honours elixir: as Mix.install/2 does" do
      assert {:ok, _, []} = MixInstall.options([elixir: "~> 1.20"], "1.20.3")
      assert {:ok, _, []} = MixInstall.options([elixir: nil], "1.20.3")

      assert MixInstall.options([elixir: "~> 1.21"], "1.20.3") ==
               {:error, {:elixir, "~> 1.21", "1.20.3"}}

      assert MixInstall.options([elixir: "1.x"], "1.20.3") == {:error, {:bad_option, :elixir}}
    end

    test "ignores the options that change no build on a device" do
      ignored = [
        force: true,
        consolidate_protocols: false,
        compilers: [:elixir, :erlang],
        stop_unused_applications: false,
        runtime_config: [demo: [key: 1]],
        system_env: [],
        system_env: %{},
        config_path: nil,
        lockfile: nil
      ]

      for opt <- ignored do
        assert MixInstall.options([opt], "1.20.3") == {:ok, @defaults, []}, inspect(opt)
      end
    end

    test "refuses the options a device cannot honour" do
      refused = [
        config_path: "config/config.exs",
        config_path: :hexpm,
        lockfile: "mix.lock",
        lockfile: :hexpm,
        system_env: [{"XLA_TARGET", "cuda"}],
        system_env: %{"XLA_TARGET" => "cuda"},
        # install/2's own, with Mix.install/2's way instead: a plan is
        # install/2's dry run, starting is start_applications:.
        dry_run: true,
        report: "/data/report.json",
        start: false
      ]

      for {key, value} <- refused do
        assert MixInstall.options([{key, value}], "1.20.3") ==
                 {:error, {:mix_option, key, value}},
               "#{key}"
      end
    end

    test "a value of the wrong type is a bad option" do
      bad = [
        force: "yes",
        verbose: 1,
        start_applications: nil,
        consolidate_protocols: :maybe,
        stop_unused_applications: [],
        compilers: :elixir,
        runtime_config: :x,
        system_env: "CC=clang",
        config: [demo: :not_a_keyword],
        config: :x
      ]

      for {key, value} <- bad do
        assert MixInstall.options([{key, value}], "1.20.3") == {:error, {:bad_option, key}},
               "#{key}: #{inspect(value)}"
      end

      assert MixInstall.options([:verbose], "1.20.3") == {:error, {:bad_option, [:verbose]}}
      assert MixInstall.options(%{}, "1.20.3") == {:error, {:bad_option, %{}}}
    end
  end

  describe "present/3" do
    defp dep(app, req \\ nil), do: %{app: app, req: req, start?: true}

    # Device.Env's present apps: the loaded ones and those the release ships.
    @firmware %{
      jason: %{vsn: "1.4.4", loaded?: true},
      recon: %{vsn: "2.5.6", loaded?: false},
      odd: %{vsn: "2.1", loaded?: true},
      kino: %{vsn: "0.14.2", loaded?: true}
    }

    test "a firmware app that meets the requirement, or has none, is skipped" do
      deps = [dep(:jason, "~> 1.4"), dep(:recon), dep(:odd), dep(:demo, "~> 1.0")]

      assert MixInstall.present(deps, %{}, @firmware) ==
               {:ok, [dep(:demo, "~> 1.0")],
                [
                  {dep(:jason, "~> 1.4"), "1.4.4", :firmware},
                  {dep(:recon), "2.5.6", :firmware},
                  {dep(:odd), "2.1", :firmware}
                ]}
    end

    test "a firmware app that misses the requirement is refused, naming both" do
      assert MixInstall.present([dep(:demo), dep(:jason, "~> 1.5")], %{}, @firmware) ==
               {:error, {:firmware_version, :jason, "1.4.4", "~> 1.5"}}

      assert MixInstall.present([dep(:jason, "1.4.3")], %{}, @firmware) ==
               {:error, {:firmware_version, :jason, "1.4.4", "1.4.3"}}

      # A version Version cannot read meets no requirement.
      assert MixInstall.present([dep(:odd, "~> 2.0")], %{}, @firmware) ==
               {:error, {:firmware_version, :odd, "2.1", "~> 2.0"}}
    end

    test "an app this library installed earlier is skipped or refused, before the firmware" do
      # Loaded from the store, it is in the firmware's present apps too.
      active = %{kino: "0.14.2"}

      assert MixInstall.present([dep(:kino, "~> 0.14")], active, @firmware) ==
               {:ok, [], [{dep(:kino, "~> 0.14"), "0.14.2", :installed}]}

      assert MixInstall.present([dep(:kino, "~> 0.15")], active, @firmware) ==
               {:error, {:installed_version, :kino, "0.14.2", "~> 0.15"}}
    end
  end
end
