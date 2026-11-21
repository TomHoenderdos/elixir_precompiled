# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.GleamCheckTest do
  # Gleam builds on a fake build lib against the local signed fixture: they
  # go in together, with the gleam release they were built by on PATH.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  alias Precompiled.{Check, Env}
  alias Precompiled.Fixture, as: F

  @moduletag :tmp_dir
  @stdlib {:hex, :gleam_stdlib, "1.1.0", "i", [:gleam], [], "hexpm", "SOUTER"}
  @json {:hex, :gleam_json, "3.1.0", "i", [:gleam],
         [{:gleam_stdlib, ">= 0.51.0", [hex: :gleam_stdlib, repo: "hexpm", optional: false]}],
         "hexpm", "JOUTER"}
  @gleam_method %{manager: "gleam", overrides: []}

  setup_all do
    start_supervised!(Precompiled.TestServer)
    :ok
  end

  setup %{tmp_dir: dir} do
    on_exit(fn ->
      configure([])
      System.delete_env("PRECOMPILED_HOME")
    end)

    f = F.new(dir)
    configure(source: F.base_url(), root: f.root_path)
    System.put_env("PRECOMPILED_HOME", Path.join(dir, "home"))
    lib = Path.join(dir, "_build/dev/lib")

    env = %Env{
      candidates: [
        %{name: :gleam_stdlib, version: "1.1.0", lock_entry: @stdlib},
        %{name: :gleam_json, version: "3.1.0", lock_entry: @json}
      ],
      lock: %{gleam_stdlib: @stdlib, gleam_json: @json},
      system: {"host", ""},
      build_lib: lib,
      deps_path: Path.join(dir, "deps"),
      compiled_ok: MapSet.new(),
      build_methods: %{gleam_stdlib: @gleam_method, gleam_json: @gleam_method}
    }

    %{f: f, lib: lib, env: env, dir: dir}
  end

  defp configure(opts) do
    for {k, _} <- Application.get_all_env(:precompiled),
        do: Application.delete_env(:precompiled, k)

    Application.put_all_env([{:precompiled, opts}])
  end

  defp run(env, gleam) do
    opts = [config_fun: fn _, _ -> :error end, gleam_version: fn -> gleam end]

    out =
      capture_io(:stderr, fn ->
        stdio =
          capture_io(fn ->
            send(self(), {:report, Check.check(Precompiled.Config.load(), env, opts)})
          end)

        send(self(), {:stdio, stdio})
      end)

    assert_received {:stdio, stdio}
    assert_received {:report, report}
    {report, stdio <> out}
  end

  defp file(f, path, bytes),
    do: %{
      "path" => path,
      "sha256" => F.file(f, bytes),
      "size" => byte_size(bytes),
      "mode" => 33_188
    }

  # A gleam build as the portal publishes one: made on another Elixir minor
  # (the rule does not apply), on this OTP.
  defp entry(f, app, vsn, deps, checksum) do
    app_file = "{application, #{app}, [{vsn, \"#{vsn}\"}, {modules, [#{app}]}]}.\n"

    %{
      "target" => "pure_elixir",
      "ebin" => [file(f, "ebin/#{app}.beam", "beam #{app}"), file(f, "ebin/#{app}.app", app_file)],
      "priv" => [],
      "build" => %{
        "elixir" => "1.19.3",
        "otp" => to_string(:erlang.system_info(:otp_release)),
        "system_version" => nil,
        "run_id" => "r",
        "image_digest" => "d",
        "deps" => deps,
        "compile_env" => [],
        "package_checksum" => checksum,
        "dep_env" => "prod",
        "manager" => "gleam",
        "compile_inputs" => [%{"kind" => "gleam", "version" => "1.19.2"}]
      }
    }
  end

  defp stdlib(f), do: entry(f, "gleam_stdlib", "1.1.0", %{}, "SOUTER")

  defp json(f),
    do:
      entry(
        f,
        "gleam_json",
        "3.1.0",
        %{"gleam_stdlib" => %{"version" => "1.1.0", "checksum" => "SOUTER"}},
        "JOUTER"
      )

  defp publish(f, stdlib, json) do
    F.publish(f, %{
      "gleam_stdlib" => %{
        "versions" => %{"1.1.0" => %{"builds" => [], "builds_with_inputs" => List.wrap(stdlib)}}
      },
      "gleam_json" => %{
        "versions" => %{"3.1.0" => %{"builds" => [], "builds_with_inputs" => List.wrap(json)}}
      }
    })
  end

  defp beam(lib, app), do: Path.join([lib, app, "ebin", app <> ".beam"])

  test "both Gleam dependencies take their gleam builds", %{f: f, lib: lib, env: env} do
    publish(f, stdlib(f), json(f))
    {{:ok, report}, out} = run(env, {:ok, "1.19.2"})
    assert report.hits == 2, out
    assert File.read!(beam(lib, "gleam_stdlib")) == "beam gleam_stdlib"
    assert File.read!(beam(lib, "gleam_json")) == "beam gleam_json"
  end

  test "one Gleam dependency without a build keeps the other out", %{f: f, lib: lib, env: env} do
    publish(f, stdlib(f), nil)
    {{:ok, report}, out} = run(env, {:ok, "1.19.2"})
    assert report.hits == 0, out

    assert out =~
             ~r/gleam_stdlib 1\.1\.0\s+MISS\s+Gleam builds go in together; gleam_json compiles Gleam from source/

    refute File.exists?(beam(lib, "gleam_stdlib"))
  end

  test "another gleam on PATH misses both", %{f: f, lib: lib, env: env} do
    publish(f, stdlib(f), json(f))
    {{:ok, report}, out} = run(env, {:ok, "1.20.0"})
    assert report.hits == 0, out
    assert out =~ "built with gleam 1.19.2, PATH has gleam 1.20.0"
    refute File.exists?(beam(lib, "gleam_json"))

    {{:ok, _}, out} = run(env, :error)
    assert out =~ "built with gleam 1.19.2, no gleam on PATH"
  end

  test "a project with Gleam code of its own takes none", %{f: f, dir: dir, env: env} do
    publish(f, stdlib(f), json(f))
    File.write!(Path.join(dir, "gleam.toml"), ~s(name = "app"\n))
    {{:ok, report}, out} = run(env, {:ok, "1.19.2"})
    assert report.hits == 0, out
    assert out =~ "the project compiles Gleam code"
  end

  test "an installed gleam build goes once a Gleam dependency compiles from source",
       %{f: f, lib: lib, env: env} do
    publish(f, stdlib(f), json(f))
    {{:ok, %{hits: 2}}, _} = run(env, {:ok, "1.19.2"})
    assert File.exists?(beam(lib, "gleam_stdlib"))

    publish(f, stdlib(f), nil)

    env = %{
      env
      | candidates: [],
        installed: [:gleam_stdlib, :gleam_json],
        installed_envs: %{gleam_stdlib: "prod", gleam_json: "prod"}
    }

    {{:ok, report}, out} = run(env, {:ok, "1.19.2"})
    assert report.hits == 0, out
    refute File.exists?(beam(lib, "gleam_stdlib"))
    refute File.exists?(beam(lib, "gleam_json"))
  end
end
