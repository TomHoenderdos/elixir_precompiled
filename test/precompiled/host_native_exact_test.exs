# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.HostNativeExactTest do
  # 1.0.0: exact-origin host-native builds (`build.exact`) are read without
  # the host_native opt-in. Such a build records what its NIF downloader
  # read to pick the archive: the raw system_architecture and NIF version
  # (system_info items, compared byte for byte with this VM's), every
  # TARGET_* and force-build variable (env items) and force-build/variant
  # config (compile_env), and the one archive it selected, which this
  # project's own checksum file must pin. Any difference is a miss.
  use ExUnit.Case, async: true
  alias Precompiled.{CompileInputs, Match, Reason}
  @moduletag :tmp_dir

  @spark {:hex, :spark, "2.7.8", "inner", [:mix], [], "hexpm", "SPARKOUTER"}
  @x {:hex, :x, "1.0.0", "inner", [:mix],
      [{:spark, "~> 2.7", [hex: :spark, repo: "hexpm", optional: false]}], "hexpm", "XOUTER"}
  @lock %{spark: @spark, x: @x}
  @hex String.duplicate("ab", 32)
  @archive "libx-v1.0.0-nif-2.16-aarch64-unknown-linux-gnu.so.tar.gz"
  @url "https://github.com/x/x/releases/download/v1.0.0/" <> @archive
  @libz Path.expand("../fixtures/elf/libz_aarch64.so.1", __DIR__)
  @arch "aarch64-unknown-linux-gnu"
  @unset Base.url_encode64(:erlang.term_to_binary(:error), padding: false)

  setup %{tmp_dir: dir} do
    lib = Path.join(dir, "lib")
    File.mkdir_p!(lib)
    File.cp!(@libz, Path.join(lib, "libz.so.1"))
    deps = Path.join(dir, "deps")
    File.mkdir_p!(Path.join(deps, "x"))
    # Also another archive of the release, so a build naming it would pass
    # the checksum check (F8).
    other = String.replace(@archive, "1.0.0", "1.0.1")

    File.write!(
      Path.join([deps, "x", "checksum.exs"]),
      ~s|%{"#{@archive}" => "sha256:#{@hex}", "#{other}" => "sha256:#{@hex}"}|
    )

    %{lib: lib, deps: deps}
  end

  # A Linux glibc host without the opt-in: it reads exact builds only.
  defp host(c, over \\ %{}) do
    Map.merge(
      %{
        triple: "aarch64-linux-gnu",
        system_architecture: @arch,
        otp_full: "28.1.1",
        nif_version: "2.17",
        wordsize: "8",
        lib_roots: [c.lib],
        deps_path: c.deps
      },
      Map.new(over)
    )
  end

  defp ctx(c, over) do
    Map.merge(
      %{
        name: "x",
        version: "1.0.0",
        lock_entry: @x,
        lock: @lock,
        system: {"host", ""},
        elixir: "1.20.3",
        otp: "28",
        otp_full: "28.0",
        dep_env: "prod",
        config: fn _app, _path -> :error end,
        getenv: fn _ -> nil end,
        host_native: host(c)
      },
      Map.new(over)
    )
    |> Precompiled.Fixture.from_hex()
  end

  defp info(key, value), do: %{"kind" => "system_info", "key" => key, "value" => value}

  @inputs (for name <- ~w(RUSTLER_PRECOMPILED_FORCE_BUILD_ALL TARGET_ABI TARGET_ARCH TARGET_OS
                          TARGET_VENDOR TOKENIZERS_BUILD MDEX_NATIVE_USE_LEGACY_ARTIFACTS) do
             %{"kind" => "env", "name" => name, "set_by" => "host", "value" => @unset}
           end) ++
            [
              %{"kind" => "system_info", "key" => "system_architecture", "value" => @arch},
              %{"kind" => "system_info", "key" => "nif_version", "value" => "2.17"},
              %{"kind" => "system_info", "key" => "wordsize", "value" => "8"}
            ]

  @compile_env [
    %{"app" => "rustler_precompiled", "path" => ["force_build_all"], "value" => @unset},
    %{"app" => "rustler_precompiled", "path" => ["force_build", "x"], "value" => @unset},
    %{"app" => "elixir_make", "path" => ["force_build"], "value" => @unset}
  ]

  @selection %{
    "downloader" => "rustler_precompiled",
    "archive" => @archive,
    "archive_sha256" => @hex,
    "nif" => "2.16",
    "target" => "aarch64-unknown-linux-gnu",
    "variant" => nil,
    "url" => @url
  }

  defp hn(over \\ %{}) do
    build =
      Map.merge(
        %{
          "triple" => "aarch64-linux-gnu",
          "libc" => "glibc",
          "elixir" => "1.20.3",
          "otp" => "28",
          "otp_compiler" => "28.0",
          "otp_full" => "28.1",
          "nif_version" => "2.17",
          "system_architecture" => @arch,
          "exact" => true,
          "selection" => @selection,
          "dep_env" => "prod",
          "mix_target" => "host",
          "deps" => %{"spark" => %{"version" => "2.7.8", "checksum" => "SPARKOUTER"}},
          "compile_env" => @compile_env,
          "compile_inputs" => @inputs,
          "package_checksum" => "XOUTER",
          "run_id" => "r1",
          "image_digest" => "d",
          "native" => true,
          "elf" => %{"needs" => %{"libz.so.1" => ["ZLIB_1.2.9"]}},
          "origins" => [
            %{
              "path" => "priv/native/libx.so",
              "checksum_file" => "checksum.exs",
              "archive" => @archive,
              "archive_sha256" => @hex
            }
          ]
        },
        over
      )

    %{"target" => "host_native", "ebin" => [], "priv" => [], "build" => build}
  end

  defp doc(entries), do: %{"format" => 3, "versions" => %{"1.0.0" => %{"builds" => entries}}}

  defp select(c, entries, over \\ []), do: Match.select_reason(doc(entries), ctx(c, over))

  defp code(c, entries, over \\ []) do
    assert {:miss, %Reason{code: code} = r} = select(c, entries, over)
    {code, r}
  end

  test "an exact build hits without the opt-in", c do
    assert {:ok, %{"target" => "host_native"}, "host_native"} = select(c, [hn()])
  end

  test "a build without exact is read only with the opt-in", c do
    plain = hn(%{"exact" => nil, "selection" => nil})
    plain = update_in(plain, ["build"], &Map.drop(&1, ["exact", "selection"]))

    assert {:miss, %Reason{code: :not_built_version}} = select(c, [plain])

    assert {:ok, _, "host_native"} =
             select(c, [plain], host_native: host(c, opt_in: true))
  end

  # G1: rustler_precompiled maps the vendor differently than the client's own
  # triple; only the downloader's raw input decides.
  test "another raw system_architecture misses, with the opt-in too", c do
    for host <- [
          host(c, system_architecture: "aarch64-amazon-linux-gnu"),
          host(c, system_architecture: "aarch64-linux-gnu", opt_in: true)
        ] do
      assert {:system_info_differs, r} = code(c, [hn()], host_native: host)
      assert r.args == ["system_architecture", @arch, host.system_architecture]

      assert r.text ==
               "built where system_architecture is #{@arch}, this VM has #{host.system_architecture}"
    end
  end

  test "the NIF version must be this VM's own exactly", c do
    {code, r} = code(c, [hn()], host_native: host(c, nif_version: "2.18"))
    assert code == :nif_version_differs
    assert r.args == ["2.17", "2.18"]

    # The build's own field too, even when its item agrees.
    newer = hn(%{"nif_version" => "2.16"})

    newer =
      put_in(
        newer,
        ["build", "compile_inputs"],
        List.replace_at(@inputs, 8, info("nif_version", "2.16"))
      )

    {code, r} = code(c, [newer])
    assert code == :nif_version_differs
    assert r.text == "built for NIF 2.16, this VM has 2.17"

    # A non-exact build keeps the older-is-fine rule under the opt-in.
    plain =
      update_in(hn(%{"nif_version" => "2.16"}), ["build"], &Map.drop(&1, ["exact", "selection"]))

    assert {:ok, _, _} = select(c, [plain], host_native: host(c, opt_in: true))
  end

  test "the word size is compared when read", c do
    assert {:system_info_differs, %{args: ["wordsize", "8", "4"]}} =
             code(c, [hn()], host_native: host(c, wordsize: "4"))
  end

  test "every variable and config the downloader picks the archive by is compared", c do
    for name <- ~w(RUSTLER_PRECOMPILED_FORCE_BUILD_ALL TOKENIZERS_BUILD TARGET_ARCH
                   MDEX_NATIVE_USE_LEGACY_ARTIFACTS) do
      getenv = &if(&1 == name, do: "1")
      assert {:env_differs, %{args: [^name]}} = code(c, [hn()], getenv: getenv)
    end

    for {app, path} <- [
          {"rustler_precompiled", ["force_build_all"]},
          {"rustler_precompiled", ["force_build", "x"]},
          {"elixir_make", ["force_build"]}
        ] do
      config = fn
        ^app, ^path -> {:ok, true}
        _, _ -> :error
      end

      assert {:compile_env_differs, _} = code(c, [hn()], config: config)
    end
  end

  test "this project's own checksum file must pin the selected archive", c do
    File.write!(
      Path.join([c.deps, "x", "checksum.exs"]),
      ~s|%{"#{@archive}" => "sha256:#{String.duplicate("0", 64)}"}|
    )

    assert {:origin_unverified, _} = code(c, [hn()])
  end

  test "an exact build without its whole record is malformed", c do
    other = String.replace(@archive, "1.0.0", "1.0.1")
    no = fn key -> Enum.reject(@inputs, &(&1["key"] == key)) end

    for over <- [
          %{"selection" => nil},
          %{"selection" => "x"},
          %{"selection" => Map.delete(@selection, "archive")},
          %{"selection" => %{@selection | "archive" => other}},
          %{"selection" => %{@selection | "archive_sha256" => String.duplicate("c", 64)}},
          %{"compile_inputs" => no.("system_architecture")},
          %{"compile_inputs" => no.("nif_version")},
          %{"system_architecture" => "aarch64-pc-linux-gnu"},
          %{"nif_version" => "2.16"},
          # F8: a second origin from another archive the checksum file also
          # pins, a selection without its URL, no origins at all.
          %{
            "origins" =>
              hn()["build"]["origins"] ++
                [
                  %{
                    hd(hn()["build"]["origins"])
                    | "path" => "priv/native/b.so",
                      "archive" => other
                  }
                ]
          },
          %{"selection" => Map.delete(@selection, "url")},
          %{"origins" => []},
          # F9: a TARGET_* read missing, or recorded set.
          %{"compile_inputs" => Enum.reject(@inputs, &(&1["name"] == "TARGET_VENDOR"))},
          %{
            "compile_inputs" =>
              Enum.map(
                @inputs,
                &if(&1["name"] == "TARGET_ARCH",
                  do: %{
                    &1
                    | "value" =>
                        Base.url_encode64(:erlang.term_to_binary({:ok, "x86_64"}), padding: false)
                  },
                  else: &1
                )
              )
          },
          %{"system_architecture" => nil}
        ] do
      assert {code, _} = code(c, [hn(over)])
      assert code in [:malformed_entry], inspect({over, code})
    end
  end

  # Review N4: an elixir_make exact build (lazy_html, exqlite): its
  # precompiler reads TARGET_ARCH, TARGET_OS and TARGET_ABI, never
  # TARGET_VENDOR, so those three are its record; without one it is malformed.
  test "an elixir_make exact build hits with its three TARGET_* items", c do
    em = "x-nif-2.16-aarch64-linux-gnu-1.0.0.tar.gz"

    File.write!(
      Path.join([c.deps, "x", "checksum.exs"]),
      ~s|%{"#{em}" => "sha256:#{@hex}"}|
    )

    inputs = Enum.reject(@inputs, &(&1["name"] == "TARGET_VENDOR"))

    build =
      hn(%{
        "selection" => %{
          @selection
          | "downloader" => "elixir_make",
            "archive" => em,
            "target" => "aarch64-linux-gnu",
            "url" => "https://github.com/x/x/releases/download/v1.0.0/" <> em
        },
        "origins" => [%{hd(hn()["build"]["origins"]) | "archive" => em}],
        "compile_inputs" => inputs
      })

    assert {:ok, _, "host_native"} = select(c, [build])

    without =
      put_in(
        build,
        ["build", "compile_inputs"],
        Enum.reject(inputs, &(&1["name"] == "TARGET_ABI"))
      )

    assert {:malformed_entry, _} = code(c, [without])
  end

  test "only exact: true is exact", c do
    assert {:miss, %Reason{code: :not_built_version}} = select(c, [hn(%{"exact" => "true"})])
  end

  test "a host project with host_native: false reads no host-native build", c do
    assert {:miss, %Reason{code: :not_built_version}} = select(c, [hn()], host_native: nil)
  end

  test "a Nerves system never reads it", c do
    assert {:miss, %Reason{code: :not_built_version}} =
             select(c, [hn()], system: {"nerves_system_rpi4", "1.30.0"})
  end

  describe "system_info items" do
    test "on the host: this VM's value, byte for byte" do
      arch = List.to_string(:erlang.system_info(:system_architecture))
      nif = List.to_string(:erlang.system_info(:nif_version))

      assert CompileInputs.host(
               [info("system_architecture", arch), info("nif_version", nif)],
               fn _ -> nil end
             ) == :ok

      assert {:miss, %Reason{code: :system_info_differs}} =
               CompileInputs.host([info("system_architecture", arch <> "x")], fn _ -> nil end)

      assert {:miss, %Reason{code: :malformed_entry}} =
               CompileInputs.host([info("otp_release", "28")], fn _ -> nil end)

      assert {:miss, %Reason{code: :malformed_entry}} =
               CompileInputs.host([Map.put(info("nif_version", nif), "x", 1)], fn _ -> nil end)
    end

    test "on a device: a miss" do
      assert {:miss, %Reason{code: :system_info_differs} = r} =
               CompileInputs.device([info("system_architecture", "x86_64-pc-linux-gnu")])

      assert r.text =~ "a device cannot check"
    end
  end
end
