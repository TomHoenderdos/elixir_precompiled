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
end
