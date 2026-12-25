# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.InstallErrorTest do
  use ExUnit.Case, async: true
  alias Precompiled.InstallError

  defp message(reason), do: Exception.message(InstallError.exception(reason: reason))

  test "keeps the reason, and a message given" do
    e = InstallError.exception(reason: :busy)
    assert e.reason == :busy
    assert InstallError.exception(reason: :busy, message: "x").message == "x"

    assert_raise InstallError, "another install holds the store; try again", fn ->
      raise InstallError, reason: :busy
    end
  end

  test "mix_install/2's own reasons name the dep, the option or the version" do
    assert message({:bad_dep, "recon"}) ==
             ~s("recon" is not a dependency: give :app, {:app, requirement}, {:app, opts} ) <>
               "or {:app, requirement, opts}"

    assert message({:bad_requirement, :jason, "~> x"}) ==
             ~s(jason: "~> x" is not a version requirement)

    assert message({:dep_option, :circuits_gpio, :path, "../gpio"}) ==
             "circuits_gpio: path: is not supported on a device: it installs only signed " <>
               "builds of Hex packages"

    assert message({:dep_option, :jason, :env, :dev}) ==
             "jason: env: :dev is not supported on a device: it installs builds compiled as :prod"

    assert message({:dep_option, :jason, :only, :test}) ==
             "jason: only: is not supported on a device: it has no Mix env or target to pick " <>
               "deps by; list only the deps to install"

    assert message({:mix_option, :lockfile, "mix.lock"}) ==
             "lockfile: is not supported on a device: it cannot hold every dependency to a " <>
               "lock's versions"

    assert message({:mix_option, :start, false}) ==
             "start: is an option of Precompiled.install/2; use start_applications:"

    assert message({:elixir, "~> 1.21", "1.20.3"}) ==
             "this install declared it supports only Elixir ~> 1.21 but this device runs " <>
               "Elixir 1.20.3"

    assert message({:firmware_version, :jason, "1.4.4", "~> 1.5"}) ==
             ~s(the firmware has jason 1.4.4, which does not match "~> 1.5"; a device does not ) <>
               "replace an app its firmware has unless replace_existing_code asks for it, and " <>
               ~s(then only at the firmware's version: change the requirement \(to "~> 1.4.4"\) ) <>
               "or update the firmware"

    assert message({:replace_protected, :logger, :elixir}) ==
             "logger is an app of Elixir, and is never replaced"

    assert message({:replace_protected, :x, :caller}) =~ "the app this call runs in"

    assert message({:code_differs, :recon, :recon_lib}) =~
             "the firmware's :recon_lib of recon differs from the build"

    # Refused before the swap, or undone after it: the firmware code is in place either way.
    for why <- [:boom, {:no_firmware_file, :recon_lib}] do
      assert message({:replace_failed, :recon, why}) ==
               "replacing recon failed (#{inspect(why)}); the firmware code is in place"
    end

    pid = self()

    assert message({:in_use, :recon_lib, [pid]}) ==
             ":recon_lib is running in other processes (#{inspect(pid)}): " <>
               "stop those processes and call again"

    assert message({:restore_failed, :recon, :boom}) =~ "reboot to restore the firmware code"

    assert message({:installed_version, :kino, "0.14.2", "~> 0.15"}) ==
             ~s(kino 0.14.2, installed earlier in this VM, does not match "~> 0.15"; a loaded ) <>
               "app is never replaced: run Precompiled.uninstall(:kino) (with cascade: true " <>
               "when other installed apps need it) and then this again, or reboot (nothing " <>
               "installed is loaded at boot)"

    assert message(
             {:config_compile_env, :nx, "0.9.0", :firmware, "compile_env differs: nx [:backend]"}
           ) ==
             "config: changes what nx 0.9.0 (in the firmware) read at compile time " <>
               "(compile_env differs: nx [:backend]); a device cannot recompile it"
  end

  test "a version a requirement cannot be checked against says to give none" do
    assert message({:version_unreadable, :ssl, "11.7.8.1", "~> 11.0"}) ==
             ~s(ssl 11.7.8.1, which this device has, is no semantic version: the requirement ) <>
               ~s("~> 11.0" cannot be checked against it; give :ssl without a requirement)
  end

  test "an app whose compile-time reads are not known says what to do" do
    assert message({:config_unchecked, :demo, "1.0.0", :installed}) ==
             "config: cannot be checked: demo 1.0.0, loaded from the store, was not activated " <>
               "by this client in this VM, so what it read at compile time, of any app, is not " <>
               "known: reboot, or run Precompiled.uninstall(:demo), then run this again"

    assert message({:config_unchecked, :demo, "1.0.0", :firmware}) ==
             "config: cannot be checked: demo 1.0.0, in the firmware, has a .app this client " <>
               "cannot read, so what it read at compile time, of any app, is not known, and a " <>
               "device cannot recompile it: drop config:, or update the firmware"
  end

  test "a protected app in config: is named, with why" do
    assert message({:config_protected, :ssl, :otp}) ==
             "config: may not set :ssl: it is part of OTP, and a notebook may not reconfigure " <>
               "it on a device"

    assert message({:config_protected, :logger, :elixir}) ==
             "config: may not set :logger: it is part of Elixir, and a notebook may not " <>
               "reconfigure it on a device"

    assert message({:config_protected, :precompiled, :installer}) ==
             "config: may not set :precompiled: the installer runs on it or reads it, and a " <>
               "notebook may not reconfigure it on a device"
  end

  test "install/2's reasons read as the lines it prints" do
    assert message(
             {:no_build, "circuits_gpio", "built against nerves_ssh 1.3.3, device has 1.3.2"}
           ) ==
             "no build of circuits_gpio matches this device: built against nerves_ssh 1.3.3, " <>
               "device has 1.3.2"

    assert message({:clock_unsynchronized, DateTime.utc_now()}) ==
             "the batch looks expired or not yet valid, and the clock is not NTP-synchronized " <>
               "yet; wait for NTP, then retry"

    reason = Precompiled.Reason.new(:needed_lib_missing, ["libgpiod.so.2"])

    assert message({:libs, :circuits_gpio, reason}) ==
             "circuits_gpio: libgpiod.so.2 missing on target"

    assert message(
             {:start_failed, :demo,
              {:demo_dep, {~c"no such file or directory", ~c"demo_dep.app"}}}
           ) ==
             "demo did not start: demo_dep: could not find application file: demo_dep.app"

    assert message(:disabled) ==
             "installing is turned off in this firmware (config :precompiled, :device, " <>
               "enabled: false)"
  end

  @reasons [
    {:bad_request, :x},
    {:bad_option, :dry_rn},
    {:bad_option, [:verbose]},
    {:bad_source, "ftp://x"},
    {:source_not_allowed, "https://example.com/api"},
    {:content_not_allowed, ["https://cdn.example"]},
    {:missing_app, :ssl},
    {:batch, "batch expired at 2026-11-30T00:00:00Z"},
    {:needs, [{:telemetry, "1.3.0"}, {:jason, "1.4.4"}]},
    {:not_allowed, :recon},
    {:already_present, :logger, "1.20.3"},
    {:module_loaded, Recon, "/data/precompiled/recon-2.5.6/ebin/recon.beam"},
    {:module_conflict, Recon, "/srv/lib/recon/ebin/recon.beam"},
    {:noexec, "/root"},
    {:conflict, :jason, ["1.4.3", "1.4.4"]},
    {:too_big, 70_000_000, 1_000},
    {:too_many, 30, 25},
    {:enospc, "/data/precompiled"},
    {:unsafe_store, :writable_by_others},
    {:unsafe_store, :symlink},
    {:unsafe_store, :not_a_directory},
    {:unsafe_store, :not_owner},
    {:unsafe_store, :marker},
    {:unsafe_store, {:create, :eacces}},
    {:unsafe_store, {:stat, :eacces}},
    {:unsafe_store, {:unwritable, :erofs}},
    {:unsafe_store, {:marker, :eacces}},
    {:rename, :exdev},
    {:bad_staging, "/data/precompiled/.staging/x"},
    :eacces,
    {:fetch, "recon", "sha256 mismatch (ebin/recon.beam)"},
    {:elf, "built for aarch64, this CPU is arm"},
    {:on_load_failed, DemoNif, :load_failed},
    {:start_failed, :demo, {:load, :bad}},
    {:start_failed, :demo, :boom},
    :busy,
    {:internal, "boom"}
  ]

  test "every install/2 reason is a sentence, not a printed tuple" do
    for reason <- @reasons do
      text = message(reason)
      assert text != "", inspect(reason)
      refute text =~ "{:", "#{inspect(reason)}: #{text}"
    end
  end

  test "every refused dep option and Mix.install/2 option is named in its message" do
    dep_options = [
      git: "g",
      github: "x/y",
      path: "p",
      in_umbrella: true,
      ref: "r",
      branch: "b",
      tag: "t",
      submodules: true,
      sparse: "s",
      subdir: "s",
      depth: 1,
      organization: "acme",
      repo: "acme",
      hex: :other,
      env: :dev,
      compile: "make",
      manager: :rebar3,
      system_env: [{"CC", "clang"}],
      app: false,
      only: :test,
      targets: :rpi4,
      no_such_option: 1
    ]

    for {key, value} <- dep_options do
      text = message({:dep_option, :demo, key, value})
      assert String.starts_with?(text, "demo: #{key}: "), text
      refute text =~ "{:", text
    end

    mix_options = [
      config_path: "c",
      lockfile: "l",
      system_env: [{"A", "1"}],
      dry_run: true,
      report: "r",
      start: false,
      quiet: true
    ]

    for {key, value} <- mix_options do
      assert String.starts_with?(message({:mix_option, key, value}), "#{key}: "), "#{key}"
    end
  end

  # The Opus review's N3, as raise/2 is used.
  test "takes a message alone, as raise/2 passes it" do
    assert_raise InstallError, "boom", fn -> raise InstallError, "boom" end
    assert_raise InstallError, "boom", fn -> raise InstallError, message: "boom" end
    assert %InstallError{reason: nil} = InstallError.exception("boom")
  end

  # The Opus review's S1: a reason holding a term of a type a clause does
  # not expect still gives a message.
  test "every reason with odd terms in it is still a message" do
    odd = [nil, 1, {:local, "/x"}, %{a: 1}, [1, 2], self(), <<255>>, :x]

    shapes = [
      &{:source_not_allowed, &1},
      &{:bad_source, &1},
      &{:content_not_allowed, &1},
      &{:batch, &1},
      &{:no_build, &1, &1},
      &{:needs, &1},
      &{:conflict, :a, &1},
      &{:too_big, &1, &1},
      &{:too_many, &1, &1},
      &{:enospc, &1},
      &{:unsafe_store, &1},
      &{:rename, &1},
      &{:fetch, &1, &1},
      &{:elf, &1},
      &{:libs, :a, &1},
      &{:start_failed, :a, &1},
      &{:internal, &1},
      &{:bad_dep, &1},
      &{:bad_requirement, &1, &1},
      &{:dep_option, &1, &1, &1},
      &{:mix_option, &1, &1},
      &{:elixir, &1, &1},
      &{:firmware_version, &1, &1, &1},
      &{:version_unreadable, &1, &1, &1},
      &{:config_protected, &1, &1},
      &{:config_compile_env, &1, &1, &1, &1},
      &{:config_unchecked, &1, &1, &1}
    ]

    for shape <- shapes, value <- odd do
      text = message(shape.(value))
      assert is_binary(text) and text != "", inspect(shape.(value))
    end

    assert message({:source_not_allowed, {:local, "/media/usb"}}) =~
             ~r/\Aa call names only a file:\/\/ bundle as its source, not \{:local/
  end

  test "a reason it does not know is still a message" do
    assert message({:something, :new}) == "install failed: {:something, :new}"
  end
end
