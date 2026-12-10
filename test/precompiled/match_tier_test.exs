# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.MatchTierTest do
  # Format 3 (one build list per version): Match judges a version's builds
  # in tiers by kind, regular, host-native, foreign, relocated, each read
  # only when every earlier one missed, and picks inside a tier only
  # (nearest_release/2, then rank/2). Never one pooled pick across kinds:
  # a nearer release of a later tier must not push out a regular build.
  use ExUnit.Case, async: true

  alias Precompiled.{Match, OtpFloor, Reason, Relocate}

  @moduletag :tmp_dir

  @kino {:hex, :kino, "0.19.1", "i", [:mix], [], "hexpm", "KOUTER"}
  @writer {:hex, :kino_vega_lite, "0.1.13", "i", [:mix],
           [{:kino, "~> 0.19", [hex: :kino, repo: "hexpm", optional: false]}], "hexpm", "WOUTER"}
  @libz Path.expand("../fixtures/elf/libz_aarch64.so.1", __DIR__)
  @archive "libkino_vega_lite-v1.0.0-nif-2.16-aarch64-unknown-linux-gnu.so.tar.gz"
  @archive_sha String.duplicate("ab", 32)
  @slots %{"deps" => "/home/u/app/deps", "build" => "/home/u/app/_build/dev"}

  setup %{tmp_dir: dir} do
    lib = Path.join(dir, "lib")
    File.mkdir_p!(lib)
    File.cp!(@libz, Path.join(lib, "libz.so.1"))
    deps = Path.join(dir, "deps")
    File.mkdir_p!(Path.join(deps, "kino_vega_lite"))

    File.write!(
      Path.join([deps, "kino_vega_lite", "checksum.exs"]),
      ~s|%{"#{@archive}" => "sha256:#{@archive_sha}"}|
    )

    %{lib: lib, deps: deps}
  end

  defp ctx(c, over) do
    mode = Keyword.get(over, :mode)
    env = %{"HOME" => c.tmp_dir, "ERL_COMPILER_OPTIONS" => mode}

    Precompiled.Fixture.from_hex(%{
      name: "kino_vega_lite",
      version: "0.1.13",
      lock_entry: @writer,
      lock: %{kino: @kino, kino_vega_lite: @writer},
      system: Keyword.get(over, :system, {"host", ""}),
      elixir: "1.20.3",
      otp: "29",
      dep_env: "prod",
      config: fn _app, _path -> :error end,
      prefer: nil,
      manager: "mix",
      machine_env: &Map.get(env, &1),
      elixir_compiler_options: fn -> :undefined end,
      getenv: fn _ -> nil end,
      env_closure: [:kino],
      relocate: {:ok, @slots},
      host_native: Keyword.get(over, :host_native, host(c)),
      otp_full: Keyword.get(over, :otp_full, "29.0.1"),
      compiler: Keyword.get(over, :compiler),
      otp_floors: Keyword.get(over, :otp_floors),
      systems: Keyword.get(over, :systems)
    })
  end

  defp host(c),
    do: %{
      triple: "aarch64-linux-gnu",
      system_architecture: "aarch64-unknown-linux-gnu",
      otp_full: "29.0.1",
      nif_version: "2.17",
      lib_roots: [c.lib],
      deps_path: c.deps,
      opt_in: true
    }

  defp build(over),
    do:
      Map.merge(
        %{
          "elixir" => "1.20.3",
          "otp" => "29",
          "otp_full" => "29.0",
          "otp_compiler" => "29.0",
          "nif_version" => "2.17",
          "dep_env" => "prod",
          "system_version" => nil,
          "run_id" => "r1",
          "image_digest" => "d",
          "deps" => %{"kino" => %{"version" => "0.19.1", "checksum" => "KOUTER"}},
          "compile_env" => [],
          "package_checksum" => "WOUTER",
          "mix_target" => "host"
        },
        over
      )

  defp entry(id, target, build_over, entry_over \\ %{}) do
    beam = %{
      "path" => "ebin/Elixir.Kino.VegaLite.beam",
      "sha256" => Base.encode16(:crypto.hash(:sha256, id), case: :lower),
      "size" => 1,
      "mode" => 33_188
    }

    app = %{
      "path" => "ebin/kino_vega_lite.app",
      "sha256" => String.duplicate("c", 64),
      "size" => 1,
      "mode" => 33_188
    }

    Map.merge(
      %{"target" => target, "ebin" => [beam, app], "priv" => [], "build" => build(build_over)},
      entry_over
    )
  end

  defp foreign(id, build_over),
    do:
      entry(id, "pure_elixir", Map.put(build_over, "foreign_priv_rule", "kino_js_v1"), %{
        "foreign_priv" => [
          %{
            "app" => "kino",
            "path" => "priv/assets/Kino_VegaLite/uxwh53kfq2wszgf23hqwgkuiza.tar.gz",
            "sha256" => String.duplicate("a", 64),
            "size" => 10,
            "mode" => 33_188
          }
        ]
      })

  defp relocated(id, target, build_over) do
    record =
      1
      |> Relocate.pinned_record()
      |> Map.put("files", [
        %{
          "path" => "ebin/Elixir.Kino.VegaLite.beam",
          "occurrences" => [
            %{
              "chunk" => "LitT",
              "index" => 0,
              "term" => [],
              "kind" => "binary",
              "parts" => ["", "deps", "/x/c_include"]
            }
          ]
        }
      ])

    entry(id, target, build_over, %{"relocation" => record})
  end

  defp host_native(id, build_over),
    do:
      entry(
        id,
        "host_native",
        Map.merge(
          %{
            "triple" => "aarch64-linux-gnu",
            "libc" => "glibc",
            "compile_inputs" => [],
            "native" => true,
            "elf" => %{"needs" => %{"libz.so.1" => ["ZLIB_1.2.9"]}},
            "origins" => [
              %{
                "path" => "priv/native/libx.so",
                "checksum_file" => "checksum.exs",
                "archive" => @archive,
                "archive_sha256" => @archive_sha
              }
            ]
          },
          build_over
        ),
        %{
          "priv" => [
            %{
              "path" => "priv/native/libx.so",
              "sha256" => String.duplicate("b", 64),
              "size" => 1,
              "mode" => 33_261
            }
          ]
        }
      )

  defp doc(builds), do: %{"format" => 3, "versions" => %{"0.1.13" => %{"builds" => builds}}}

  defp id(build), do: hd(build["ebin"])["sha256"]

  defp picked(builds, c, over) do
    assert {:ok, build, _target} = Match.select_reason(doc(builds), ctx(c, over))
    build
  end

  # Design 3.4: on rpi4 2.2.2 a regular build made for 2.2.0 (no native
  # code, so it stands in across releases) and a foreign or relocated
  # build made for 2.2.2 both pass. The regular tier hits first; pooled
  # with the later kinds, nearest_release/2 would keep only the 2.2.2 one.
  test "a regular build for another release beats a later kind's build for this release", c do
    rpi4 = [system: {"nerves_system_rpi4", "2.2.2"}, host_native: nil]

    regular =
      entry("regular", "nerves_system_rpi4", %{"system_version" => "2.2.0", "native" => false})

    exact = %{"system_version" => "2.2.2"}

    for later <- [
          foreign("foreign", exact) |> Map.put("target", "nerves_system_rpi4"),
          relocated("relocated", "nerves_system_rpi4", exact)
        ] do
      assert id(picked([later], c, rpi4)) == id(later)

      for builds <- [[regular, later], [later, regular]] do
        assert id(picked(builds, c, rpi4)) == id(regular), inspect(Match.kind(later))
      end
    end
  end

  # Host-native builds are read right after the regular ones, before the
  # foreign and relocated ones.
  test "a host-native build is taken before a foreign or relocated one", c do
    hn = host_native("host_native", %{})

    for later <- [foreign("foreign", %{}), relocated("relocated", "pure_elixir", %{})] do
      assert id(picked([later], c, [])) == id(later)

      for builds <- [[later, hn], [hn, later]] do
        assert id(picked(builds, c, [])) == id(hn), inspect(Match.kind(later))
      end
    end

    # A foreign build is taken before a relocated one.
    rel = relocated("relocated", "pure_elixir", %{})
    fp = foreign("foreign", %{})
    assert id(picked([rel, fp], c, [])) == id(fp)
  end

  # Host-native builds are read in either ERL_COMPILER_OPTIONS mode; their
  # rules (deterministic_ok/2) judge the option. Only the regular and foreign tiers split by mode.
  test "a host-native build is read in deterministic mode", c do
    det = [mode: "deterministic"]
    sibling = host_native("host_native", %{"erl_compiler_options" => ["deterministic"]})
    assert id(picked([sibling], c, det)) == id(sibling)

    plain = host_native("plain", %{})

    assert {:miss, %Reason{code: :erl_compiler_options}} =
             Match.select_reason(doc([plain]), ctx(c, det))
  end

  # A relocated build has no deterministic sibling: in deterministic mode
  # none is read at all.
  test "no relocated build is read in deterministic mode", c do
    det = [mode: "deterministic"]
    rel = relocated("relocated", "pure_elixir", %{})
    sibling = relocated("sibling", "pure_elixir", %{"erl_compiler_options" => ["deterministic"]})
    assert id(picked([rel], c, [])) == id(rel)

    for builds <- [[rel], [sibling], [rel, sibling]] do
      assert {:miss, %Reason{code: :not_built_version}} =
               Match.select_reason(doc(builds), ctx(c, det))
    end
  end

  # "host" is a host project's system name, not a build target: an entry
  # naming it is malformed (Match.kind/1). Judged as a regular build, one
  # without native code would pass the target rule on any host.
  test "an entry whose target is \"host\" is never read", c do
    for over <- [%{"native" => false}, %{"system_version" => ""}] do
      bad = entry("host", "host", over)
      assert Match.kind(bad) == :malformed

      assert {:miss, %Reason{code: :not_built_version}} =
               Match.select_reason(doc([bad]), ctx(c, host_native: nil))
    end
  end

  # Inside the host-native tier every build keeps release key {0, nil}, so
  # rank/2 alone picks: the newest run.
  test "of passing host-native builds the newest run is picked, in any order", c do
    r1 = host_native("r1", %{"run_id" => "r1"})
    r2 = host_native("r2", %{"run_id" => "r2"})

    for builds <- [[r1, r2], [r2, r1]] do
      assert id(picked(builds, c, [])) == id(r2)
    end
  end

  # The compiler boundary (OTP 29.2, the security release of 2026-12-09):
  # a build stands in only for a compile on its own side of it, in any
  # tier and both ways. The tier ctx runs 29.0.1, and its builds record
  # 29.0 as their compiler's release.
  describe "the compiler boundary in every tier" do
    @tc "nerves_toolchain_aarch64_nerves_linux_gnu"

    defp post(c), do: [otp_full: "29.2", host_native: %{host(c) | otp_full: "29.2"}]
    defp pre(c), do: [otp_full: "29.1.3", host_native: %{host(c) | otp_full: "29.1.3"}]

    defp floor_miss(builds, c, over) do
      assert {:miss, %Reason{code: :toolchain_otp_compiler} = r} =
               Match.select_reason(doc(builds), ctx(c, over))

      r
    end

    defp every_tier(compiler) do
      [
        entry("regular", "pure_elixir", %{"otp_compiler" => compiler}),
        host_native("host_native", %{"otp_compiler" => nil, "otp_full" => compiler}),
        foreign("foreign", %{"otp_compiler" => compiler}),
        relocated("relocated", "pure_elixir", %{"otp_compiler" => compiler})
      ]
    end

    test "a pre-fix build misses for a fixed user in every tier, alone and together", c do
      builds = every_tier("29.1.3")

      for build <- builds do
        assert %Reason{args: ["29.1.3", "before", "29.2", "29.2", "with"]} =
                 floor_miss([build], c, post(c)),
               build["target"]

        assert id(picked([build], c, pre(c))) == id(build)
      end

      floor_miss(builds, c, post(c))
    end

    # The review's F4: same side both ways.
    test "a fixed build misses for a pre-fix user in every tier", c do
      builds = every_tier("29.2")

      for build <- builds do
        assert %Reason{args: ["29.2", "with", "29.2", "29.1.3", "before"]} =
                 floor_miss([build], c, pre(c)),
               build["target"]

        assert id(picked([build], c, post(c))) == id(build)
      end
    end

    test "a build that records no compiler release misses on either side", c do
      for build <- [
            entry("unrecorded", "pure_elixir", %{"otp_compiler" => nil}),
            foreign("unrecorded", %{"otp_compiler" => nil}),
            relocated("unrecorded", "pure_elixir", %{"otp_compiler" => nil})
          ],
          over <- [pre(c), post(c)] do
        assert %Reason{args: ["?", "?" | _]} = floor_miss([build], c, over)
      end
    end

    test "of two builds, the one on the user's side is picked", c do
      pre = entry("pre", "pure_elixir", %{"otp_compiler" => "29.1.3"})
      fixed = entry("fixed", "pure_elixir", %{"otp_compiler" => "29.2"})

      for builds <- [[pre, fixed], [fixed, pre]] do
        assert id(picked(builds, c, post(c))) == id(fixed)
        assert id(picked(builds, c, pre(c))) == id(pre)
      end
    end

    # The review's F7: a ctx that names no running release is unknown,
    # never the major's first release.
    test "a ctx without the running release takes nothing", c do
      pre = entry("pre", "pure_elixir", %{"otp_compiler" => "29.1.3"})
      ctx = c |> ctx(pre(c)) |> Map.delete(:otp_full)

      assert {:miss, %Reason{code: :toolchain_otp_compiler}} =
               Match.select_reason(doc([pre]), ctx)

      for unknown <- [nil, "29.2-rc1", "29"] do
        floor_miss([pre], c, otp_full: unknown, host_native: nil)
      end
    end

    # The review's R5: a compiler of another series says nothing, and the
    # release does not stand in for it.
    test "a compiler of another series takes nothing", c do
      for compiler <- ["11.0", "9.0.6.5"], over <- [pre(c), post(c)] do
        for build <- every_tier("29.1.3") ++ every_tier("29.2") do
          floor_miss([build], c, over ++ [compiler: compiler])
        end
      end
    end

    # The review's R2: a release on another branch than the fix's is
    # unknown.
    test "a build from a release on another branch than the fix's takes nothing", c do
      for build <- every_tier("29.1.3.1") do
        assert %Reason{args: ["29.1.3.1", "?" | _]} = floor_miss([build], c, pre(c))
        floor_miss([build], c, post(c))
      end
    end

    # Fix round 3: the runtime rule of a host-native build (its OTP no
    # newer than this machine's) follows OTP's version tree too: a build
    # on another branch than this machine's release misses.
    test "a host-native build from another branch than this machine's release misses", c do
      on_branch = fn otp_full ->
        host_native("branch", %{"otp_compiler" => "29.1.3", "otp_full" => otp_full})
      end

      # The compile here runs compiler 10.0.8 (29.1.3's, before the fix);
      # a release on a branch says nothing about the compiler on its own.
      host = fn release ->
        [otp_full: release, compiler: "10.0.8", host_native: %{host(c) | otp_full: release}]
      end

      assert {:miss, %Reason{code: :toolchain_otp_minor, args: ["29.1.3.1", "29.1.4"]}} =
               Match.select_reason(doc([on_branch.("29.1.3.1")]), ctx(c, host.("29.1.4")))

      for {built, running} <- [
            {"29.1.3", "29.1.3.1"},
            {"29.1.3.1", "29.1.3.2"},
            {"29.1.2", "29.1.4"}
          ] do
        build = on_branch.(built)
        assert id(picked([build], c, host.(running))) == id(build), "#{built} on #{running}"
      end
    end

    test "the running compiler application decides over the release", c do
      fixed = entry("fixed", "pure_elixir", %{"otp_compiler" => "29.2"})
      pre = entry("pre", "pure_elixir", %{"otp_compiler" => "29.1.3"})
      assert id(picked([fixed], c, otp_full: nil, compiler: "10.0.9")) == id(fixed)
      floor_miss([pre], c, otp_full: "29.1", compiler: "10.0.9")
    end

    test "a regular build for this system's own release", c do
      rpi4 = [system: {"nerves_system_rpi4", "2.2.2"}, host_native: nil]
      own = %{"system_version" => "2.2.2", "otp_full" => "29.2", "otp_compiler" => "29.1.3"}
      pre = entry("pre", "nerves_system_rpi4", own)
      fixed = entry("fixed", "nerves_system_rpi4", Map.put(own, "otp_compiler", "29.2"))

      # The system's otp_full is the target's release, not the compiler's.
      floor_miss([pre], c, rpi4 ++ [otp_full: "29.2"])
      assert id(picked([pre], c, rpi4 ++ [otp_full: "29.1.3"])) == id(pre)
      assert id(picked([pre, fixed], c, rpi4 ++ [otp_full: "29.2"])) == id(fixed)
    end

    # The review's F5: across releases the system's OTP is compared as
    # before, with no boundary; rule 3 judges the compiler.
    test "a portable native build for another release, through the systems table", c do
      systems = %{
        "nerves_system_rpi4" => %{
          "2.2.2" => %{
            "toolchain" => %{"package" => @tc, "version" => "15.3.2", "series" => "15.3"},
            "otp" => "29.2",
            "libs" => %{"libc.so.6" => ["GLIBC_2.17"]}
          }
        }
      }

      xbuild = fn id, otp_full, compiler ->
        entry(id, "nerves_system_rpi4", %{
          "system_version" => "2.2.0",
          "native" => true,
          "portable" => true,
          "otp_full" => otp_full,
          "otp_compiler" => compiler,
          "toolchain" => %{"package" => @tc, "version" => "15.3.1"},
          "elf" => %{"needs" => %{"libc.so.6" => ["GLIBC_2.17"]}}
        })
      end

      rpi4 = [system: {"nerves_system_rpi4", "2.2.2"}, host_native: nil, systems: systems]

      # Made for a release on 29.1.3, compiled on 29.2: the user's compile.
      fixed = xbuild.("fixed", "29.1.3", "29.2")
      assert id(picked([fixed], c, rpi4 ++ [otp_full: "29.2"])) == id(fixed)

      assert %Reason{args: ["29.1.3", "before", "29.2", "29.2", "with"]} =
               floor_miss([xbuild.("pre", "29.1.3", "29.1.3")], c, rpi4 ++ [otp_full: "29.2"])

      assert {:miss, %Reason{code: :toolchain_otp_minor}} =
               Match.select_reason(
                 doc([xbuild.("newer", "29.3", "29.2")]),
                 ctx(c, rpi4 ++ [otp_full: "29.2"])
               )
    end

    # The review's F1, in every tier: a batch boundary is added, the
    # shipped one stays.
    test "a boundary the batch raised adds to the shipped one in every tier", c do
      floors = OtpFloor.floors(%{"29" => "29.3"})
      between = [otp_full: "29.2.5", host_native: %{host(c) | otp_full: "29.2.5"}]

      for build <- every_tier("29.1.3") do
        assert %Reason{args: ["29.1.3", "before", "29.2", "29.2.5", "with"]} =
                 floor_miss([build], c, between ++ [otp_floors: floors]),
               build["target"]
      end

      for build <- every_tier("29.2.1") do
        assert id(picked([build], c, between ++ [otp_floors: floors])) == id(build)
      end

      past = [otp_full: "29.3", host_native: %{host(c) | otp_full: "29.3"}, otp_floors: floors]

      for build <- every_tier("29.2.1") do
        assert %Reason{args: ["29.2.1", "before", "29.3", "29.3", "with"]} =
                 floor_miss([build], c, past),
               build["target"]
      end

      assert {:ok, _, _} =
               Match.select_reason(
                 doc(every_tier("29.2.1")),
                 ctx(c, Keyword.delete(past, :otp_floors))
               )
    end
  end
end
