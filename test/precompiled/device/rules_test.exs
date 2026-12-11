# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.RulesTest do
  use ExUnit.Case, async: true
  import Precompiled.DeviceFixture
  alias Precompiled.Device.Rules
  alias Precompiled.Match
  alias Precompiled.Reason

  describe "build method (host rule 9)" do
    test "a recorded manager is not compared on a device" do
      for manager <- ["mix", "rebar3", "make"] do
        b = put_in(build(), ["build", "manager"], manager)
        assert {:ok, _} = Rules.check(b, "recon", ctx())
      end
    end
  end

  describe "rule 1: target" do
    test "pure_elixir passes on any system, and on none" do
      assert {:ok, _} = Rules.check(build(), "recon", ctx())
      assert {:ok, _} = Rules.check(build(), "recon", ctx(env: env(system: nil)))
    end

    test "the device's system at exactly its version" do
      b = build(target: "nerves_system_rpi4", system_version: "2.2.1")
      assert {:ok, _} = Rules.check(b, "circuits_gpio", ctx())

      assert {:miss, "built for nerves_system_rpi4 2.2.0, project has 2.2.1", 0} =
               Rules.check(
                 %{b | "build" => %{b["build"] | "system_version" => "2.2.0"}},
                 "circuits_gpio",
                 ctx()
               )
    end

    test "a null system_version never passes" do
      b = build(target: "nerves_system_rpi4", system_version: nil)

      assert {:miss, "build has no system version", 0} = Rules.check(b, "x", ctx())
    end

    test "a missing system_version key gives the same clean message, not an empty interpolation" do
      b = build(target: "nerves_system_rpi4", system_version: "2.2.1")
      b = update_in(b["build"], &Map.delete(&1, "system_version"))

      assert {:miss, "build has no system version", 0} = Rules.check(b, "x", ctx())
    end

    test "a forked system gets pure_elixir only (Q4: no mapping)" do
      b = build(target: "nerves_system_rpi4", system_version: "2.2.1")
      ctx = ctx(env: env(system: {"nerves_system_rpi4_midi", "2.2.1"}))

      assert {:miss, "not built for nerves_system_rpi4_midi 2.2.1", 0} =
               Rules.check(b, "x", ctx)
    end

    test "a device with no known system gets pure_elixir only" do
      b = build(target: "nerves_system_rpi4", system_version: "2.2.1")
      unknown = "this device's system is unknown; only pure_elixir builds load on it"

      assert {:miss, ^unknown, 0} = Rules.check(b, "x", ctx(env: env(system: nil)))

      host = build(target: "host", system_version: "")

      assert {:miss, ^unknown, 0} = Rules.check(host, "x", ctx(env: env(system: nil)))
    end

    test "a platform that is not the system's conventional name adds text only" do
      b = build(target: "nerves_system_rpi4", system_version: "2.2.1", declared: [])
      assert {:ok, %{warnings: []}} = Rules.check(b, "x", ctx(env: env(platform: "rpi4")))
      assert {:ok, %{warnings: [w]}} = Rules.check(b, "x", ctx(env: env(platform: "my_board")))
      assert w =~ "KV platform my_board"
    end
  end

  describe "rules 2 to 6" do
    test "toolchain, Elixir, OTP, dep_env, checksum, in that order" do
      assert {:miss, "build predates toolchain", 1} = Rules.check(build(elixir: nil), "x", ctx())

      assert {:miss, "built with Elixir 1.20.4, running 1.20.3", 2} =
               Rules.check(build(elixir: "1.20.4"), "x", ctx())

      assert {:miss, "built on OTP 28, running 29", 3} = Rules.check(build(otp: "28"), "x", ctx())

      assert {:miss, "built with env dev, dependency compiles as prod", 4} =
               Rules.check(put_in(build()["build"]["dep_env"], "dev"), "x", ctx())

      assert {:miss, "build predates package_checksum", 5} =
               Rules.check(build(checksum: nil), "x", ctx())
    end

    test "a missing dep_env is a miss, not a pass" do
      b = update_in(build()["build"], &Map.delete(&1, "dep_env"))
      assert {:miss, "build predates dep_env", 4} = Rules.check(b, "x", ctx())
    end

    test "a closure member pinned by another build's lock must have that checksum" do
      ctx = ctx(pin: %{version: "1.3.0", checksum: "other"})

      assert {:miss, "package checksum differs from the lock of the build that needs it", 5} =
               Rules.check(build(checksum: "pkgsum"), "telemetry", ctx)

      assert {:ok, _} =
               Rules.check(
                 build(checksum: "pkgsum"),
                 "telemetry",
                 ctx(pin: %{version: "1.3.0", checksum: "pkgsum"})
               )
    end
  end

  describe "rule 7: runtime dependencies" do
    @tel %{"telemetry" => %{"version" => "1.3.0", "checksum" => "tsum"}}

    test "a build-only dependency (elixir_make) is not checked" do
      b = build(deps: %{"elixir_make" => %{"version" => "0.9.0", "checksum" => "m"}})
      assert {:ok, %{needs: []}} = Rules.check(b, "circuits_gpio", ctx())
    end

    test "an absent runtime dependency joins the plan at the lock's version" do
      b = build(deps: @tel)
      ctx = ctx(app_spec: app_spec([:kernel, :stdlib, :elixir, :telemetry]))

      assert {:ok, %{needs: [%{app: :telemetry, version: "1.3.0", checksum: "tsum"}]}} =
               Rules.check(b, "x", ctx)
    end

    test "a present one at another version is refused" do
      b = build(deps: @tel)

      ctx =
        ctx(env: env(present: %{telemetry: "1.2.1"}), app_spec: app_spec([:kernel, :telemetry]))

      assert {:miss, "built against telemetry 1.3.0, device has 1.2.1", 6} =
               Rules.check(b, "x", ctx)
    end

    test "present at the same version passes: name and exact version only (Q1)" do
      b = build(deps: @tel)

      ctx =
        ctx(env: env(present: %{telemetry: "1.3.0"}), app_spec: app_spec([:kernel, :telemetry]))

      assert {:ok, %{needs: [], warnings: w}} = Rules.check(b, "x", ctx)
      refute Enum.any?(w, &(&1 =~ "telemetry"))
    end

    test "present but not loaded (in the release lib/ only) counts the same" do
      b = build(deps: @tel)
      e = env(present: %{})
      e = %{e | present: Map.put(e.present, :telemetry, %{vsn: "1.3.0", loaded?: false})}

      assert {:ok, %{needs: []}} =
               Rules.check(b, "x", ctx(env: e, app_spec: app_spec([:kernel, :telemetry])))
    end

    test "an app this tool already loaded in this VM counts as present at that version" do
      b = build(deps: @tel)
      spec = app_spec([:kernel, :telemetry])

      assert {:ok, %{needs: []}} =
               Rules.check(b, "x", ctx(active: %{telemetry: "1.3.0"}, app_spec: spec))

      assert {:miss, "built against telemetry 1.3.0, device has 1.2.0", 6} =
               Rules.check(b, "x", ctx(active: %{telemetry: "1.2.0"}, app_spec: spec))
    end

    test "a runtime app neither present nor in the lock (ssl left out of the firmware) is refused" do
      ctx = ctx(app_spec: app_spec([:kernel, :ssl]), env: env(present: %{}))

      assert {:miss, "needs ssl, which this firmware does not include", 6} =
               Rules.check(build(), "x", ctx)
    end

    test "optional_applications count only when present or requested, never because locked" do
      spec = fn _ -> {:ok, [applications: [:kernel], optional_applications: [:jason]]} end
      assert {:ok, %{needs: [], skipped: []}} = Rules.check(build(), "x", ctx(app_spec: spec))

      locked = build(deps: %{"jason" => %{"version" => "1.4.4", "checksum" => "j"}})

      assert {:ok, %{needs: [], skipped: [:jason]}} =
               Rules.check(locked, "x", ctx(app_spec: spec))

      assert {:ok, %{needs: [%{app: :jason, version: "1.4.4"}], skipped: []}} =
               Rules.check(locked, "x", ctx(app_spec: spec, requested: [:jason]))
    end

    test "an app in both applications and optional_applications is optional" do
      # rustler_precompiled's .app: Mix lists an optional dep in both.
      spec = app_spec([:kernel, :rustler], optional: [:rustler])

      assert {:ok, %{needs: [], skipped: [:rustler]}} =
               Rules.check(build(), "x", ctx(app_spec: spec))
    end

    test "an optional app the device has is checked as a required one" do
      spec = app_spec([:kernel, :rustler], optional: [:rustler])
      locked = build(deps: %{"rustler" => %{"version" => "0.38.0", "checksum" => "r"}})

      assert {:ok, %{needs: [], skipped: []}} =
               Rules.check(
                 locked,
                 "x",
                 ctx(app_spec: spec, env: env(present: %{rustler: "0.38.0"}))
               )

      assert {:miss, "built against rustler 0.38.0, device has 0.37.0", 6} =
               Rules.check(
                 locked,
                 "x",
                 ctx(app_spec: spec, env: env(present: %{rustler: "0.37.0"}))
               )
    end

    test "an app the .app requires stays required, whatever declared says" do
      declared = [%{"app" => "decimal", "name" => "decimal", "optional" => true}]
      deps = %{"decimal" => %{"version" => "2.3.0", "checksum" => "d"}}
      spec = app_spec([:kernel, :decimal])

      assert {:ok, %{needs: [%{app: :decimal, version: "2.3.0"}], skipped: []}} =
               Rules.check(build(declared: declared, deps: deps), "x", ctx(app_spec: spec))
    end

    test "an app in optional_applications is skipped, declared or not" do
      declared = [%{"app" => "decimal", "name" => "decimal", "optional" => true}]
      deps = %{"decimal" => %{"version" => "2.3.0", "checksum" => "d"}}
      spec = app_spec([:kernel, :decimal], optional: [:decimal])

      for b <- [build(declared: declared, deps: deps), build(deps: deps)] do
        assert {:ok, %{needs: [], skipped: [:decimal]}} = Rules.check(b, "x", ctx(app_spec: spec))
      end
    end

    test "a locked dep declared optional but not in the .app ranks a build lower" do
      declared = [%{"app" => "decimal", "name" => "decimal", "optional" => true}]
      deps = %{"decimal" => %{"version" => "2.3.0", "checksum" => "d"}}

      m =
        manifest(%{
          "1.0.0" => [
            build(run_id: "r1", declared: declared, deps: %{}),
            build(run_id: "r2", declared: declared, deps: deps)
          ]
        })

      assert {:ok, "1.0.0", %{"build" => %{"run_id" => "r1"}}, %{needs: [], skipped: []}} =
               Rules.select(m, "x", nil, ctx())
    end

    test "a compile_env item of a skipped optional app never refuses the build" do
      deps = %{"kino" => %{"version" => "0.19.1", "checksum" => "k"}}
      item = %{"app" => "kino", "path" => ["mode"], "value" => enc({:ok, :live})}
      b = build(deps: deps, compile_env: [item])
      spec = app_spec([:kernel, :kino], optional: [:kino])

      assert {:ok, %{needs: [], skipped: [:kino], deferred_env: []}} =
               Rules.check(b, "x", ctx(app_spec: spec))
    end

    test "a required app missing is still a miss, whatever is optional" do
      spec = app_spec([:kernel, :ssl, :jason], optional: [:jason])

      assert {:miss, "needs ssl, which this firmware does not include", 6} =
               Rules.check(build(), "x", ctx(app_spec: spec, env: env(present: %{})))
    end

    test "included_applications are part of the closure" do
      spec = app_spec([:kernel], included: [:ssl])

      assert {:miss, "needs ssl, which this firmware does not include", 6} =
               Rules.check(build(), "x", ctx(app_spec: spec))
    end

    test "an unreadable .app is the reason" do
      spec = fn _ -> {:fail, ".app does not match its hash"} end

      assert {:miss, ".app does not match its hash", 6} =
               Rules.check(build(), "x", ctx(app_spec: spec))
    end

    test "a crashing app_spec callback refuses, keeping the rule index it happened in" do
      spec = fn _ -> raise "boom" end

      assert {:miss, "check raised", 6} = Rules.check(build(), "x", ctx(app_spec: spec))
    end

    test "a build without a deps lock cannot be checked and is refused" do
      b = update_in(build()["build"], &Map.delete(&1, "deps"))
      assert {:miss, "build predates deps lock", 6} = Rules.check(b, "x", ctx())
    end

    test "a malformed deps entry or .app property list is refused" do
      bad = build(deps: %{"telemetry" => %{"version" => 1}})
      spec = app_spec([:kernel, :telemetry])
      assert {:miss, "malformed entry", _} = Rules.check(bad, "x", ctx(app_spec: spec))

      odd = fn _ -> {:ok, [applications: ["kernel"]]} end
      assert {:miss, "malformed entry", _} = Rules.check(build(), "x", ctx(app_spec: odd))
    end
  end

  describe "rule 8: declared dependencies rank, never refuse" do
    test "a build without an optional dep the device has carries it as uncovered" do
      declared = [
        %{"app" => "jason", "name" => "jason", "requirement" => "~> 1.0", "optional" => true}
      ]

      ctx = ctx(env: env(present: %{jason: "1.4.5"}))

      assert {:ok, %{uncovered: [:jason], warnings: [w]}} =
               Rules.check(build(declared: declared), "x", ctx)

      assert w == "built without jason (present here): its jason integration is off"
    end

    test "no declared field but a non-empty deps lock: rule 8 is skipped, and the line says so" do
      b = build(declared: nil, deps: @tel)

      assert {:ok, %{warnings: ["build predates declared: optional integrations not checked"]}} =
               Rules.check(b, "x", ctx())
    end

    test "no declared field and an empty deps lock: nothing to declare, no warning" do
      assert {:ok, %{warnings: []}} = Rules.check(build(declared: nil), "x", ctx())
    end

    test "a malformed declared field is refused" do
      assert {:miss, "malformed entry", 7} = Rules.check(build(declared: "jason"), "x", ctx())
    end
  end

  describe "rule 9: compile_env" do
    test "items for present apps are compared now, items for the app itself later" do
      present_item = %{"app" => "logger", "path" => ["level"], "value" => enc({:ok, :info})}
      own_item = %{"app" => "x", "path" => ["mode"], "value" => enc(:error)}
      ctx = ctx(config: fn "logger", ["level"] -> {:ok, :info} end)

      assert {:ok, %{deferred_env: [^own_item]}} =
               Rules.check(build(compile_env: [present_item, own_item]), "x", ctx)

      bad = ctx(config: fn "logger", ["level"] -> {:ok, :debug} end)

      assert {:miss, "compile_env differs: logger [:level]", 8} =
               Rules.check(build(compile_env: [present_item]), "x", bad)
    end

    test "a compressed or fun-bearing recorded value refuses, even if equal" do
      value = :binary.copy("x", 1000)
      compressed = :erlang.term_to_binary({:ok, value}, [:compressed])
      assert <<131, 80, _::binary>> = compressed
      packed = Base.url_encode64(compressed, padding: false)

      for {enc_value, config_value} <- [
            {packed, value},
            {enc({:ok, &Enum.map/2}), &Enum.map/2}
          ] do
        item = %{"app" => "logger", "path" => ["level"], "value" => enc_value}
        ctx = ctx(config: fn "logger", ["level"] -> {:ok, config_value} end)

        assert {:miss, "compile_env differs: logger [:level]", 8} =
                 Rules.check(build(compile_env: [item]), "x", ctx)
      end
    end

    test "a key that is not set on a loaded app refuses against a recorded value" do
      item = %{"app" => "logger", "path" => ["nope"], "value" => enc({:ok, :info})}
      ctx = ctx(config: fn "logger", ["nope"] -> :error end)

      assert {:miss, "compile_env differs: logger [:nope]", 8} =
               Rules.check(build(compile_env: [item]), "x", ctx)
    end

    test "an app still to be installed waits; an app absent everywhere does not" do
      tel = %{"app" => "telemetry", "path" => ["k"], "value" => enc(:error)}
      ghost = %{"app" => "no_such_app_anywhere", "path" => ["k"], "value" => enc(:error)}
      b = build(deps: @tel, compile_env: [tel, ghost])
      ctx = ctx(app_spec: app_spec([:kernel, :telemetry]), loaded: [{:kernel, ~c"", ~c"10.4"}])

      # telemetry is being installed (it is in `needs`), so it still waits for
      # application:load/1; "no_such_app_anywhere" is not present, not loaded
      # and not planned, so there is nothing left to wait for and it is
      # checked right away, against the ctx().config default of :error.
      assert {:ok, %{deferred_env: [^tel]}} = Rules.check(b, "x", ctx)
    end

    test "an app absent everywhere is checked now, against :error, and can refuse" do
      ghost = %{"app" => "no_such_app_anywhere", "path" => ["k"], "value" => enc({:ok, :info})}

      assert {:miss, "compile_env differs: no_such_app_anywhere [:k]", 8} =
               Rules.check(build(compile_env: [ghost]), "x", ctx())
    end

    test "a missing or malformed compile_env is refused" do
      b = update_in(build()["build"], &Map.delete(&1, "compile_env"))
      assert {:miss, "build predates compile_env", 8} = Rules.check(b, "x", ctx())

      own = %{"app" => "x", "path" => "mode", "value" => enc(:error)}
      assert {:miss, "malformed entry", 8} = Rules.check(build(compile_env: [own]), "x", ctx())
    end
  end

  describe "malformed entries" do
    test "never pass" do
      assert {:miss, "malformed entry", 0} = Rules.check("nope", "x", ctx())
      assert {:miss, _, _} = Rules.check(%{"target" => "pure_elixir", "build" => "x"}, "x", ctx())
      assert {:miss, _, _} = Rules.check(%{"target" => "pure_elixir"}, "x", ctx())
      assert {:miss, _, 5} = Rules.check(build(checksum: 42), "x", ctx())
    end
  end

  describe "select/4" do
    test "newest version with a passing build; exact; requirement" do
      m = manifest(%{"2.5.5" => [build()], "2.5.6" => [build()], "3.0.0" => [build(otp: "28")]})
      assert {:ok, "2.5.6", _, _} = Rules.select(m, "recon", nil, ctx())
      assert {:ok, "2.5.5", _, _} = Rules.select(m, "recon", "2.5.5", ctx())
      assert {:ok, "2.5.6", _, _} = Rules.select(m, "recon", "~> 2.5", ctx())
      assert {:miss, "built on OTP 28, running 29"} = Rules.select(m, "recon", "3.0.0", ctx())
      assert {:miss, "no version matches ~> 4.0"} = Rules.select(m, "recon", "~> 4.0", ctx())
    end

    test "nothing passes anywhere: the newest version's furthest reason" do
      m =
        manifest(%{
          "1.0.0" => [build(otp: "27")],
          "2.0.0" => [build(otp: "28"), build(elixir: "1.20.9")]
        })

      assert {:miss, "built on OTP 28, running 29"} = Rules.select(m, "x", nil, ctx())
    end

    test "no build for the device's system names that system and the systems built" do
      builds =
        for s <- ~w(nerves_system_rpi4 nerves_system_bbb nerves_system_rpi0 nerves_system_bbb),
            do: build(target: s, system_version: "2.2.4")

      ctx = ctx(env: env(system: {"nerves_system_rpi3", "2.2.4"}))

      assert {:miss, %Reason{code: :not_built_target} = r, "2.1.0"} =
               Rules.select_coded(manifest(%{"2.1.0" => builds}), "circuits_gpio", nil, ctx)

      assert r.args == ["nerves_system_rpi3", "2.2.4"]

      assert r.text ==
               "not built for nerves_system_rpi3 2.2.4 " <>
                 "(builds exist for: nerves_system_bbb, nerves_system_rpi0, nerves_system_rpi4)"
    end

    test "the systems built are listed up to five, then counted" do
      builds = for s <- ~w(g f e d c b a), do: build(target: "nerves_system_" <> s)
      ctx = ctx(env: env(system: {"nerves_system_rpi3", "2.2.4"}))

      assert {:miss,
              "not built for nerves_system_rpi3 2.2.4 (builds exist for: nerves_system_a, " <>
                "nerves_system_b, nerves_system_c, nerves_system_d, nerves_system_e and 2 more)"} =
               Rules.select(manifest(%{"1.0.0" => builds}), "x", nil, ctx)
    end

    test "a device with no known system says so, and names the systems built" do
      builds =
        for s <- ~w(nerves_system_rpi4 nerves_system_bbb),
            do: build(target: s, system_version: "2.2.4")

      assert {:miss, %Reason{code: :not_built_target, args: []} = r, "1.0.0"} =
               Rules.select_coded(
                 manifest(%{"1.0.0" => builds}),
                 "x",
                 nil,
                 ctx(env: env(system: nil))
               )

      assert r.text ==
               "this device's system is unknown; only pure_elixir builds load on it " <>
                 "(builds exist for: nerves_system_bbb, nerves_system_rpi4)"
    end

    test "a build for the device's own system explains the miss before another system's" do
      other = build(target: "nerves_system_bbb", system_version: "2.2.1")
      own = build(target: "nerves_system_rpi4", system_version: "2.2.0")

      assert {:miss, "built for nerves_system_rpi4 2.2.0, project has 2.2.1"} =
               Rules.select(manifest(%{"1.0.0" => [other, own]}), "x", nil, ctx())
    end

    test "an empty manifest, an unparsable requirement and an unparsable version" do
      assert {:miss, "no versions published"} = Rules.select(manifest(%{}), "x", nil, ctx())
      m = manifest(%{"1.0.0" => [build()], "garbage" => [build()]})
      assert {:miss, "no version matches >>> 1"} = Rules.select(m, "x", ">>> 1", ctx())
      assert {:ok, "1.0.0", _, _} = Rules.select(m, "x", nil, ctx())
    end

    test "device ranking: system build over pure_elixir (Q6), fewer closure installs first" do
      sys = build(target: "nerves_system_rpi4", system_version: "2.2.1", run_id: "s")
      pure = build(run_id: "p")
      m = manifest(%{"1.0.0" => [pure, sys]})
      assert {:ok, _, %{"target" => "nerves_system_rpi4"}, _} = Rules.select(m, "x", nil, ctx())

      needy =
        build(
          target: "nerves_system_rpi4",
          system_version: "2.2.1",
          deps: %{"telemetry" => %{"version" => "1.3.0", "checksum" => "t"}},
          run_id: "n"
        )

      spec = fn b ->
        {:ok,
         [
           applications:
             if(b["build"]["run_id"] == "n", do: [:kernel, :telemetry], else: [:kernel])
         ]}
      end

      m2 = manifest(%{"1.0.0" => [needy, pure]})

      assert {:ok, _, %{"build" => %{"run_id" => "p"}}, _} =
               Rules.select(m2, "x", nil, ctx(app_spec: spec))
    end

    test "a pre-release never beats a final release when no requirement names it" do
      m = manifest(%{"2.5.6" => [build()], "3.0.0-rc.0" => [build()]})
      assert {:ok, "2.5.6", _, _} = Rules.select(m, "recon", nil, ctx())
      assert {:ok, "2.5.6", _, _} = Rules.select(m, "recon", ">= 2.0.0", ctx())
    end

    test "a requirement that names a pre-release can still select it" do
      m = manifest(%{"2.5.6" => [build()], "3.0.0-rc.0" => [build()]})
      assert {:ok, "3.0.0-rc.0", _, _} = Rules.select(m, "recon", "3.0.0-rc.0", ctx())
      assert {:ok, "3.0.0-rc.0", _, _} = Rules.select(m, "recon", ">= 3.0.0-rc.0", ctx())
    end

    test "the installed build ranks first among passing ones" do
      a = build(run_id: "a")

      b =
        build(
          run_id: "b",
          ebin: [
            %{
              "path" => "ebin/x.app",
              "sha256" => String.duplicate("b", 64),
              "size" => 1,
              "mode" => 420
            }
          ]
        )

      ctx = ctx(installed: %{x: Precompiled.Match.files_hash(a)})

      assert {:ok, _, %{"build" => %{"run_id" => "a"}}, _} =
               Rules.select(manifest(%{"1.0.0" => [b, a]}), "x", nil, ctx)
    end
  end

  describe "rule 1 across releases (the batch's systems table in ctx.systems)" do
    @tc "nerves_toolchain_aarch64_nerves_linux_gnu"
    @systems %{
      "nerves_system_rpi4" => %{
        "2.2.1" => %{
          "toolchain" => %{"package" => @tc, "version" => "15.3.2", "series" => "15.3"},
          "otp" => "29.1",
          "libs" => %{"libc.so.6" => ["GLIBC_2.17", "GLIBC_2.38"]}
        },
        "2.4.0" => %{
          "toolchain" => %{"package" => @tc, "version" => "15.4.0", "series" => "15.4"},
          "otp" => "29.1",
          "libs" => %{"libc.so.6" => ["GLIBC_2.17"]}
        }
      }
    }

    # A portable native build for `version` of the device's system.
    defp xbuild(version, over \\ %{}) do
      b = build(target: "nerves_system_rpi4", system_version: version, run_id: "r" <> version)

      update_in(
        b["build"],
        &Map.merge(
          &1,
          Map.merge(
            %{
              "native" => true,
              "portable" => true,
              "otp_full" => "29.0.2",
              "toolchain" => %{"package" => @tc, "version" => "15.3.1"},
              "elf" => %{"needs" => %{"libc.so.6" => ["GLIBC_2.17"]}}
            },
            over
          )
        )
      )
    end

    test "a native build for another release passes only through the table" do
      b = xbuild("2.2.0")

      assert {:miss, "built for nerves_system_rpi4 2.2.0, project has 2.2.1", 0} =
               Rules.check(b, "circuits_gpio", ctx())

      assert {:miss, "built for nerves_system_rpi4 2.2.0, project has 2.2.1", 0} =
               Rules.check(b, "circuits_gpio", ctx(systems: nil))

      assert {:ok, _} = Rules.check(b, "circuits_gpio", ctx(systems: @systems))
    end

    test "the table's toolchain series, OTP and libraries decide, as on the host" do
      ctx = ctx(systems: @systems)

      assert {:miss, "built for nerves_system_rpi4 2.2.0 (toolchain 15.4), " <> _, 0} =
               Rules.check(
                 xbuild("2.2.0", %{"toolchain" => %{"package" => @tc, "version" => "15.4.0"}}),
                 "x",
                 ctx
               )

      assert {:miss, "built on OTP 29.2, release has 29.1", 0} =
               Rules.check(xbuild("2.2.0", %{"otp_full" => "29.2"}), "x", ctx)

      assert {:miss, "libssl.so.3 missing on target", 0} =
               Rules.check(
                 xbuild("2.2.0", %{"elf" => %{"needs" => %{"libssl.so.3" => []}}}),
                 "x",
                 ctx
               )

      assert {:miss, "nerves_system_rpi4 2.2.1 not yet known to the portal", 0} =
               Rules.check(
                 xbuild("2.2.0"),
                 "x",
                 ctx(systems: %{"nerves_system_rpi4" => %{}})
               )
    end

    test "a native build for another release without elf facts misses" do
      no_elf = update_in(xbuild("2.2.0")["build"], &Map.delete(&1, "elf"))

      assert {:miss, "build predates elf", 0} =
               Rules.check(no_elf, "x", ctx(systems: @systems))

      assert {:miss, "build predates elf", 0} =
               Rules.check(xbuild("2.2.0", %{"elf" => nil}), "x", ctx(systems: @systems))

      assert {:ok, _} =
               Rules.check(
                 xbuild("2.2.0", %{"elf" => %{"needs" => %{}}}),
                 "x",
                 ctx(systems: @systems)
               )
    end

    test "an exact-release native build without elf facts passes" do
      no_elf = update_in(xbuild("2.2.1")["build"], &Map.delete(&1, "elf"))
      assert {:ok, _} = Rules.check(no_elf, "x", ctx(systems: @systems))
    end

    test "a native build that is not portable stays exact-release only" do
      b = xbuild("2.2.0", %{"portable" => false})

      assert {:miss, "built for nerves_system_rpi4 2.2.0, project has 2.2.1", 0} =
               Rules.check(b, "x", ctx(systems: @systems))
    end

    test "the exact release passes with or without a table" do
      b = xbuild("2.2.1", %{"elf" => %{"needs" => %{"libnothere.so.1" => []}}})
      assert {:ok, _} = Rules.check(b, "x", ctx())
      assert {:ok, _} = Rules.check(b, "x", ctx(systems: @systems))
    end

    test "selection takes the exact release, else the closest older, else the lowest newer" do
      ctx = ctx(systems: @systems)
      select = fn builds -> Rules.select(manifest(%{"1.0.0" => builds}), "x", nil, ctx) end

      assert {:ok, _, %{"build" => %{"system_version" => "2.2.1"}}, _} =
               select.([xbuild("2.2.0"), xbuild("2.2.1"), xbuild("2.3.0")])

      assert {:ok, _, %{"build" => %{"system_version" => "2.2.0"}}, _} =
               select.([xbuild("2.1.0"), xbuild("2.3.0"), xbuild("2.2.0")])

      assert {:ok, _, %{"build" => %{"system_version" => "2.3.0"}}, _} =
               select.([xbuild("2.5.0"), xbuild("2.3.0")])

      # An installed build is preferred only among the nearest release.
      installed = ctx(systems: @systems, installed: %{x: Match.files_hash(xbuild("2.1.0"))})

      assert {:ok, _, %{"build" => %{"system_version" => "2.2.0"}}, _} =
               Rules.select(
                 manifest(%{"1.0.0" => [xbuild("2.1.0"), xbuild("2.2.0")]}),
                 "x",
                 nil,
                 installed
               )
    end

    test "a release that is not semver is ordered last and never crashes selection" do
      ctx = ctx(systems: @systems)

      assert {:ok, _, %{"build" => %{"system_version" => "junk"}}, _} =
               Rules.select(manifest(%{"1.0.0" => [xbuild("junk")]}), "x", nil, ctx)

      assert {:ok, _, %{"build" => %{"system_version" => "2.3.0"}}, _} =
               Rules.select(
                 manifest(%{"1.0.0" => [xbuild("junk"), xbuild("2.3.0")]}),
                 "x",
                 nil,
                 ctx
               )
    end
  end

  describe "compile inputs on a device" do
    defp with_inputs(items), do: put_in(build(), ["build", "compile_inputs"], items)

    defp env_item(name, value),
      do: %{"kind" => "env", "name" => name, "value" => value, "set_by" => "host"}

    defp with_config(ctx, value), do: %{ctx | config: fn "fx_order_app", ["k"] -> value end}

    test "an env item recorded unset is accepted" do
      assert {:ok, _} = Rules.check(with_inputs([env_item("FX", enc(:error))]), "recon", ctx())
    end

    test "an env item recorded set misses, naming the variable and never the value" do
      assert {:miss, text, 9} =
               Rules.check(
                 with_inputs([env_item("FX", enc({:ok, "builder-value"}))]),
                 "recon",
                 ctx()
               )

      assert text ==
               "built with FX set at compile time; a device cannot check its firmware's build environment"

      refute text =~ "builder-value"
    end

    test "build-set items: recorded inputs accepted, unknown ones miss" do
      own = %{"kind" => "env", "name" => "B", "value" => enc({:ok, "x"}), "set_by" => "build"}

      assert {:ok, _} =
               Rules.check(with_inputs([Map.put(own, "inputs", "recorded")]), "recon", ctx())

      assert {:miss, "built with B set at compile time" <> _, 9} =
               Rules.check(with_inputs([Map.put(own, "inputs", "unknown")]), "recon", ctx())
    end

    test "env_all and config_unrecorded miss; a build without the field has no rule" do
      assert {:miss, "reads the whole environment at compile time", 9} =
               Rules.check(with_inputs([%{"kind" => "env_all"}]), "recon", ctx())

      assert {:miss, "compile-time config reads not recorded", 9} =
               Rules.check(with_inputs([%{"kind" => "config_unrecorded"}]), "recon", ctx())

      assert {:ok, _} = Rules.check(build(), "recon", ctx())
    end

    # 0.10.1: a firmware build's probe items are decided by the host client
    # only; a device has no project to check them against.
    test "a probe item misses, declared or not" do
      for extra <- [%{}, %{"declared" => ["igniter"]}] do
        item =
          Map.merge(
            %{
              "kind" => "probe",
              "of" => "module",
              "name" => "Elixir.Igniter",
              "answer" => "absent",
              "definers" => ["igniter"]
            },
            extra
          )

        assert {:miss, text, 9} = Rules.check(with_inputs([item]), "recon", ctx())
        assert text =~ "Igniter"
      end
    end

    test "a malformed compile_inputs misses" do
      assert {:miss, "malformed entry", 9} = Rules.check(with_inputs("nope"), "recon", ctx())

      assert {:miss, "malformed entry", 9} =
               Rules.check(with_inputs([%{"kind" => "nope"}]), "recon", ctx())
    end

    test "builds with compile_inputs are read" do
      manifest = manifest(%{"1.0.0" => [with_inputs([])]})
      assert {:ok, "1.0.0", _, _} = Rules.select(manifest, "recon", nil, ctx())
    end

    # 0.10.4: a firmware-judged build's CROSSCOMPILE and mix_target items,
    # on the served circuits_gpio and circuits_i2c rpi3 builds.

    # An rpi3 on 2.2.4 whose firmware was built for target rpi3.
    defp rpi3(env \\ [], over \\ []) do
      env = Keyword.merge([system: {"nerves_system_rpi3", "2.2.4"}, mix_target: "rpi3"], env)

      ctx(
        Keyword.merge(
          [env: env(env), config: &served_config/2, loaded: [{:logger, ~c"logger", ~c"1.20.3"}]],
          over
        )
      )
    end

    test "the served circuits_gpio rpi3 build takes on rpi3 2.2.4 with firmware target rpi3" do
      assert {:ok, %{needs: [], deferred_env: deferred}} =
               Rules.check(served(:circuits_gpio_rpi3), "circuits_gpio", rpi3())

      assert [%{"app" => "circuits_gpio", "path" => ["default_backend"]}] = deferred
    end

    test "the served circuits_i2c rpi3 build, with its build-set item, takes too" do
      assert {:ok, _} = Rules.check(served(:circuits_i2c_rpi3), "circuits_i2c", rpi3())
    end

    test "the firmware's target unknown or another: the served build misses on mix_target" do
      b = served(:circuits_gpio_rpi3)

      assert {:miss,
              "reads Mix.target() at compile time; built for target rpi3, " <>
                "a device cannot check its firmware's", 9} =
               Rules.check(b, "circuits_gpio", rpi3(mix_target: nil))

      for running <- ["my_rpi3", "rpi4", "host"] do
        assert {:miss,
                "reads Mix.target() at compile time; built for target rpi3, " <>
                  "the firmware's target is " <> ^running, 9} =
                 Rules.check(b, "circuits_gpio", rpi3(mix_target: running))
      end
    end

    @armv7 "nerves_toolchain_armv7_nerves_linux_gnueabihf"
    @rpi3_releases %{
      "nerves_system_rpi3" =>
        Map.new(["2.2.3", "2.2.4"], fn release ->
          {release,
           %{
             "toolchain" => %{"package" => @armv7, "version" => "15.3.1", "series" => "15.3"},
             "otp" => "29.1.3",
             "libs" => %{
               "ld-linux-armhf.so.3" => ["GLIBC_2.4"],
               "libc.so.6" => ["GLIBC_2.4"]
             }
           }}
        end)
    }

    # Rule 1 lets the build through to another release of the system, but
    # the toolchain behind CROSSCOMPILE is known only at its own release.
    test "on another release of the system, CROSSCOMPILE misses even when rule 1 passes" do
      b = served(:circuits_gpio_rpi3)
      other = rpi3([system: {"nerves_system_rpi3", "2.2.3"}], systems: @rpi3_releases)

      assert {:miss,
              "built with CROSSCOMPILE set at compile time; " <>
                "a device cannot check its firmware's build environment", 9} =
               Rules.check(b, "circuits_gpio", other)

      assert {:ok, _} = Rules.check(b, "circuits_gpio", rpi3([], systems: @rpi3_releases))
    end

    test "a pure_elixir build's CROSSCOMPILE item misses: no system release is its own" do
      cross =
        Enum.find(served(:circuits_gpio_rpi3)["build"]["compile_inputs"], &(&1["kind"] == "env"))

      assert {:miss, "built with CROSSCOMPILE set at compile time" <> _, 9} =
               Rules.check(with_inputs([cross]), "recon", rpi3())

      # Its version alone the device's release: the system name decides too.
      at_release =
        put_in(build(system_version: "2.2.4"), ["build", "compile_inputs"], [cross])

      assert {:miss, "built with CROSSCOMPILE set at compile time" <> _, 9} =
               Rules.check(at_release, "recon", rpi3())

      own =
        put_in(
          build(target: "nerves_system_rpi3", system_version: "2.2.4"),
          ["build", "compile_inputs"],
          [cross]
        )

      assert {:ok, _} = Rules.check(own, "recon", rpi3())
    end

    # 0.10.4: an os_type item that names the family alone, unix, holds on a
    # device; one that names the machine still misses.
    test "the served circuits_uart rpi3 build: a family-only unix item takes, unix:linux misses" do
      named = served(:circuits_uart_rpi3)

      family_only =
        put_in(named, ["build", "compile_inputs"], [%{"kind" => "os_type", "family" => "unix"}])

      assert {:ok, _} = Rules.check(family_only, "circuits_uart", rpi3())

      assert {:miss, "built on unix:linux; a device cannot check its firmware's build machine", 9} =
               Rules.check(named, "circuits_uart", rpi3())

      win32 =
        put_in(named, ["build", "compile_inputs"], [%{"kind" => "os_type", "family" => "win32"}])

      assert {:miss, "built on win32; a device cannot check its firmware's build machine", 9} =
               Rules.check(win32, "circuits_uart", rpi3())
    end

    # A release that is no Nerves firmware (os-release names no Nerves
    # system) may have been built on native Windows.
    test "a family-only unix item misses on a device with no Nerves system" do
      unix = [%{"kind" => "os_type", "family" => "unix"}]
      pure = put_in(build(), ["build", "compile_inputs"], unix)

      assert {:miss, "built on unix; a device cannot check its firmware's build machine", 9} =
               Rules.check(pure, "recon", rpi3(system: nil))

      assert {:ok, _} = Rules.check(pure, "recon", rpi3())
    end

    test "select/4 picks the served build with its inputs for an rpi3 firmware" do
      manifest = manifest(%{"2.3.1" => [served(:circuits_gpio_rpi3)]})

      assert {:ok, "2.3.1", %{"target" => "nerves_system_rpi3"}, _} =
               Rules.select(manifest, "circuits_gpio", nil, rpi3())

      assert {:miss, "reads Mix.target() at compile time; built for target rpi3, " <> _} =
               Rules.select(manifest, "circuits_gpio", nil, rpi3(mix_target: nil))
    end

    # A device has no env closure, so a closure-only build (world, pinned,
    # a firmware build without optional deps) is never a candidate.
    test "a closure_only build is never read" do
      world = Map.put(build(run_id: "world"), "closure_only", true)

      assert {:miss, "no builds published"} =
               Rules.select(manifest(%{"1.0.0" => [world]}), "recon", nil, ctx())

      assert {:ok, "1.0.0", picked, _} =
               Rules.select(manifest(%{"1.0.0" => [world, build()]}), "recon", nil, ctx())

      assert picked["build"]["run_id"] == "r1"

      # One that is no boolean makes the entry malformed: never read either.
      odd = Map.put(build(run_id: "odd"), "closure_only", "yes")

      assert {:miss, "no builds published"} =
               Rules.select(manifest(%{"1.0.0" => [odd]}), "recon", nil, ctx())
    end

    # A device has no deterministic rule: a build compiled with
    # ERL_COMPILER_OPTIONS=deterministic is never a candidate.
    test "a deterministic sibling is never read" do
      sibling = put_in(build(run_id: "det"), ["build", "erl_compiler_options"], ["deterministic"])

      assert {:miss, "no builds published"} =
               Rules.select(manifest(%{"1.0.0" => [sibling]}), "recon", nil, ctx())

      assert {:ok, "1.0.0", picked, _} =
               Rules.select(manifest(%{"1.0.0" => [sibling, build()]}), "recon", nil, ctx())

      assert picked["build"]["run_id"] == "r1"
    end

    # #85: a host-native build is made for a host triple, never a device.
    test "a host-native build is never read" do
      hn = build(target: "host_native", run_id: "hn")

      assert {:miss, %{code: :not_built_version}, "1.0.0"} =
               Rules.select_coded(manifest(%{"1.0.0" => [hn]}), "recon", nil, ctx())
    end

    # 0.8.0: a writer whose compile packs Kino.JS assets into kino's priv is
    # a foreign build, which a device never reads.
    test "a foreign build is never read; a version of a writer's only says so" do
      entry = %{
        "app" => "kino",
        "path" => "priv/assets/X/uxwh53kfq2wszgf23hqwgkuiza.tar.gz",
        "sha256" => String.duplicate("a", 64),
        "size" => 1,
        "mode" => 33_188
      }

      writer = Map.put(build(), "foreign_priv", [entry])
      kino_own = put_in(build(), ["build", "foreign_priv_target"], "kino")
      m = fn builds -> manifest(%{"1.0.0" => builds}) end

      assert {:miss, %{code: :foreign_priv_device, args: ["kino"]}, "1.0.0"} =
               Rules.select_coded(m.([writer]), "recon", nil, ctx())

      assert {:miss, "writes into kino's priv at compile time; not installed on a device"} =
               Rules.select(m.([writer]), "recon", nil, ctx())

      # kino's own build (no entries; the device's rules alone would pass
      # it) is not read either.
      assert {:miss, %{code: :not_built_version}, "1.0.0"} =
               Rules.select_coded(m.([kino_own]), "recon", nil, ctx())

      # A regular build beside them is judged as always.
      assert {:ok, "1.0.0", picked, _} =
               Rules.select(m.([writer, kino_own, build()]), "recon", nil, ctx())

      assert picked == build()

      # A writer's closure-only build or sibling is not its version's reason.
      for odd <- [
            Map.put(writer, "closure_only", true),
            put_in(writer, ["build", "erl_compiler_options"], ["deterministic"])
          ] do
        assert {:miss, %{code: :not_built_version}, "1.0.0"} =
                 Rules.select_coded(m.([odd]), "recon", nil, ctx())
      end
    end

    # 0.9.0: a relocated build's beams hold its builder's paths; a device
    # never reads one.
    test "a relocated build is never read" do
      relocated = Map.put(build(), "relocation", %{"deps" => "/work/proj/deps"})

      assert {:miss, %{code: :not_built_version}, "1.0.0"} =
               Rules.select_coded(manifest(%{"1.0.0" => [relocated]}), "recon", nil, ctx())

      # check/3 still refuses one handed to it.
      assert {:miss, "malformed entry", 0} = Rules.check(relocated, "recon", ctx())
    end

    defp order_item(default, seen, app \\ "fx_order_app", reader \\ "fx_order_reader") do
      %{
        "kind" => "config_order",
        "app" => app,
        "path" => ["k"],
        "reader" => reader,
        "default" => default,
        "seen" => seen
      }
    end

    @both_loaded [{:fx_order_app, ~c"fx", ~c"1.0.0"}, {:fx_order_reader, ~c"fx", ~c"1.0.0"}]

    test "config_order without a .app default, both apps loaded: checked as a compile_env item" do
      b = with_inputs([order_item(enc(:error), enc({:ok, 1}))])
      assert {:ok, _} = Rules.check(b, "recon", with_config(ctx(loaded: @both_loaded), {:ok, 1}))

      assert {:miss, "compile_env differs: fx_order_app [:k]", 8} =
               Rules.check(b, "recon", with_config(ctx(loaded: @both_loaded), {:ok, 2}))
    end

    test "config_order with a .app default misses" do
      text = "compile-time config fx_order_app k would differ in this project"
      with_default = with_inputs([order_item(enc({:ok, 1}), enc({:ok, 1}))])

      assert {:miss, ^text, 9} =
               Rules.check(
                 with_default,
                 "recon",
                 with_config(ctx(loaded: @both_loaded), {:ok, 1})
               )

      unrecordable = with_inputs([order_item("unrecordable", enc({:ok, 1}))])

      assert {:miss, ^text, 9} =
               Rules.check(
                 unrecordable,
                 "recon",
                 with_config(ctx(loaded: @both_loaded), {:ok, 1})
               )
    end

    # Without a .app default only the config decides what the reader saw,
    # wherever the two apps are: one here, or neither.
    test "config_order without a .app default is decided with one app here, or none" do
      no_default = with_inputs([order_item(enc(:error), enc({:ok, 1}))])

      for loaded <- [[hd(@both_loaded)], tl(@both_loaded), []] do
        assert {:ok, _} =
                 Rules.check(no_default, "recon", with_config(ctx(loaded: loaded), {:ok, 1}))

        assert {:miss, "compile_env differs: fx_order_app [:k]", 8} =
                 Rules.check(no_default, "recon", with_config(ctx(loaded: loaded), :error))
      end
    end

    test "a config_order item with a field missing or of the wrong shape is malformed" do
      item = order_item(enc(:error), enc({:ok, 1}))
      ctx = with_config(ctx(loaded: @both_loaded), {:ok, 1})

      for bad <- [
            Map.delete(item, "default"),
            Map.delete(item, "reader"),
            Map.delete(item, "seen"),
            %{item | "reader" => 1},
            %{item | "default" => 1},
            %{item | "app" => :fx_order_app},
            %{item | "path" => "k"},
            %{item | "path" => ["k", "deeper"]}
          ] do
        assert {:miss, "malformed entry", 9} = Rules.check(with_inputs([bad]), "recon", ctx)
      end
    end

    # The app's config reached the reader at the firmware's compile time
    # whether or not the app is installed here.
    test "config_order of a skipped optional app is still compared with the device config" do
      deps = %{"kino" => %{"version" => "0.19.1", "checksum" => "k"}}
      item = order_item(enc(:error), enc(:error), "kino", "x")
      b = put_in(build(deps: deps), ["build", "compile_inputs"], [item])
      spec = app_spec([:kernel, :kino], optional: [:kino])

      assert {:ok, %{skipped: [:kino]}} = Rules.check(b, "x", ctx(app_spec: spec))

      set = ctx(app_spec: spec, config: fn "kino", ["k"] -> {:ok, :live} end)
      assert {:miss, "compile_env differs: kino [:k]", 8} = Rules.check(b, "x", set)
    end

    test "a decidable config_order item whose seen value is unrecordable misses" do
      b = with_inputs([order_item(enc(:error), "unrecordable")])

      assert {:miss, "compile-time config fx_order_app k would differ in this project", 9} =
               Rules.check(b, "recon", with_config(ctx(loaded: @both_loaded), :error))
    end

    test "config_order for apps being installed waits for application:load/1" do
      item = order_item(enc(:error), enc({:ok, 1}), "telemetry", "x")
      b = put_in(build(deps: @tel), ["build", "compile_inputs"], [item])
      ctx = ctx(app_spec: app_spec([:kernel, :telemetry]), loaded: [{:kernel, ~c"", ~c"10.4"}])

      assert {:ok, %{deferred_env: [deferred]}} = Rules.check(b, "x", ctx)
      assert deferred == %{"app" => "telemetry", "path" => ["k"], "value" => enc({:ok, 1})}
    end
  end

  defp enc(term), do: Base.url_encode64(:erlang.term_to_binary(term), padding: false)

  # The compiler boundary (OTP 29.2, compiler 10.0.9): on a device as on
  # the host, a build stands in only for a compile on its own side of it,
  # both ways. A compile on the device runs its compiler application, and
  # its own release, else its release's OTP in the systems table. The
  # fixture device runs 29.1.3, and its builds record 29.1.3.
  describe "the compiler boundary" do
    defp compiled(release), do: build(otp_compiler: release)

    test "a build on the other side of it misses, both ways" do
      fixed = env(otp_full: "29.2")

      assert {:miss,
              "built on OTP 29.1.3, before the compiler fix in 29.2; running 29.2, with it", 3} =
               Rules.check(compiled("29.1.3"), "x", ctx(env: fixed))

      assert {:ok, _} = Rules.check(compiled("29.2"), "x", ctx(env: fixed))
      assert {:ok, _} = Rules.check(compiled("29.1.3"), "x", ctx())

      assert {:miss,
              "built on OTP 29.2, with the compiler fix in 29.2; running 29.1.3, before it", 3} =
               Rules.check(compiled("29.2"), "x", ctx())
    end

    test "a build that records no compiler release misses on either side" do
      for env <- [env(), env(otp_full: "29.2")] do
        assert {:miss,
                "built on OTP ?, not known whether with or before the compiler fix in 29.2; " <> _,
                3} =
                 Rules.check(build(otp_compiler: nil), "x", ctx(env: env))
      end
    end

    # The review's F6: a Mix release has no OTP_VERSION, so a device's own
    # release is unknown; its compiler application is known, and decides.
    test "a device with no release of its own is judged by its compiler" do
      no_release = fn compiler -> env(otp_full: nil, compiler: compiler) end

      assert {:ok, _} = Rules.check(compiled("29.2"), "x", ctx(env: no_release.("10.0.9")))

      assert {:miss,
              "built on OTP 29.1.3, before the compiler fix in 29.2; running compiler-10.0.9, with it",
              3} = Rules.check(compiled("29.1.3"), "x", ctx(env: no_release.("10.0.9")))

      assert {:ok, _} = Rules.check(compiled("29.1.3"), "x", ctx(env: no_release.("10.0.8")))
    end

    # The review's R3: a batch boundary that names its compiler places a
    # device with no release of its own; one that names none cannot.
    test "a batch boundary with a compiler places a device with no release" do
      with_compiler =
        Precompiled.OtpFloor.floors(%{"29" => %{"otp" => "29.3", "compiler" => "10.1"}})

      without = Precompiled.OtpFloor.floors(%{"29" => "29.3"})
      device = env(otp_full: nil, compiler: "10.1.1")

      assert {:ok, _} =
               Rules.check(compiled("29.3"), "x", ctx(env: device, otp_floors: with_compiler))

      assert {:miss,
              "built on OTP 29.2.1, before the compiler fix in 29.3; running compiler-10.1.1, with it",
              3} =
               Rules.check(compiled("29.2.1"), "x", ctx(env: device, otp_floors: with_compiler))

      assert {:miss,
              "built on OTP 29.3, with the compiler fix in 29.3; running ?, not known whether with or before it",
              3} =
               Rules.check(compiled("29.3"), "x", ctx(env: device, otp_floors: without))
    end

    test "without either, the release's OTP in the systems table decides" do
      systems = fn otp ->
        %{"nerves_system_rpi4" => %{"2.2.1" => %{"otp" => otp, "libs" => %{}}}}
      end

      unknown = env(otp_full: nil, compiler: nil)

      assert {:miss,
              "built on OTP 29.1.3, before the compiler fix in 29.2; running 29.2, with it", 3} =
               Rules.check(compiled("29.1.3"), "x", ctx(env: unknown, systems: systems.("29.2")))

      assert {:ok, _} =
               Rules.check(compiled("29.1.3"), "x", ctx(env: unknown, systems: systems.("29.1")))

      # Neither: unknown, and nothing passes.
      for release <- ["29.1.3", "29.2"] do
        assert {:miss, "built on OTP " <> _, 3} =
                 Rules.check(compiled(release), "x", ctx(env: unknown))
      end
    end

    # The review's F5: across releases the table's OTP is compared as
    # before; rule 3 judges the compiler.
    test "a native build for another release is judged by its compiler" do
      tc = "nerves_toolchain_aarch64_nerves_linux_gnu"

      systems = %{
        "nerves_system_rpi4" => %{
          "2.2.1" => %{
            "toolchain" => %{"package" => tc, "version" => "15.3.2", "series" => "15.3"},
            "otp" => "29.2",
            "libs" => %{"libc.so.6" => ["GLIBC_2.17"]}
          }
        }
      }

      xbuild = fn otp_full, compiler ->
        b = build(target: "nerves_system_rpi4", system_version: "2.2.0", otp_compiler: compiler)

        update_in(
          b["build"],
          &Map.merge(&1, %{
            "native" => true,
            "portable" => true,
            "otp_full" => otp_full,
            "toolchain" => %{"package" => tc, "version" => "15.3.1"},
            "elf" => %{"needs" => %{"libc.so.6" => ["GLIBC_2.17"]}}
          })
        )
      end

      ctx = ctx(env: env(otp_full: "29.2"), systems: systems)

      assert {:ok, _} = Rules.check(xbuild.("29.1.3", "29.2"), "x", ctx)

      assert {:miss,
              "built on OTP 29.1.3, before the compiler fix in 29.2; running 29.2, with it", 3} =
               Rules.check(xbuild.("29.1.3", "29.1.3"), "x", ctx)
    end

    # Fix round 3: across releases the table's OTP and the build's follow
    # OTP's version tree: a build from another branch misses.
    test "a native build for another release from another OTP branch misses" do
      tc = "nerves_toolchain_aarch64_nerves_linux_gnu"

      systems = fn otp ->
        %{
          "nerves_system_rpi4" => %{
            "2.2.1" => %{
              "toolchain" => %{"package" => tc, "version" => "15.3.2", "series" => "15.3"},
              "otp" => otp,
              "libs" => %{"libc.so.6" => ["GLIBC_2.17"]}
            }
          }
        }
      end

      b = build(target: "nerves_system_rpi4", system_version: "2.2.0")

      xbuild =
        update_in(
          b["build"],
          &Map.merge(&1, %{
            "native" => true,
            "portable" => true,
            "otp_full" => "29.1.3.1",
            "toolchain" => %{"package" => tc, "version" => "15.3.1"},
            "elf" => %{"needs" => %{"libc.so.6" => ["GLIBC_2.17"]}}
          })
        )

      assert {:miss, "built on OTP 29.1.3.1, release has 29.1.4", 0} =
               Rules.check(xbuild, "x", ctx(systems: systems.("29.1.4")))

      assert {:ok, _} = Rules.check(xbuild, "x", ctx(systems: systems.("29.1.3.2")))
    end

    test "a boundary the batch raised adds to the shipped one" do
      floors = Precompiled.OtpFloor.floors(%{"29" => "29.3"})
      between = ctx(env: env(otp_full: "29.2.5"), otp_floors: floors)

      assert {:miss, "built on OTP 29.1.3, before the compiler fix in 29.2; " <> _, 3} =
               Rules.check(compiled("29.1.3"), "x", between)

      assert {:ok, _} = Rules.check(compiled("29.2.1"), "x", between)

      past = ctx(env: env(otp_full: "29.3"), otp_floors: floors)

      assert {:miss,
              "built on OTP 29.2.1, before the compiler fix in 29.3; running 29.3, with it", 3} =
               Rules.check(compiled("29.2.1"), "x", past)
    end
  end
end
