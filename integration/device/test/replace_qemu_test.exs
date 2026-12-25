# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule DeviceQemuReplaceTest do
  use ExUnit.Case, async: false
  @moduletag :qemu_replace
  @moduletag timeout: 1_800_000

  # A firmware built with DEVICE_FIXTURE=replace DEVICE_SHAKE=CircularBuffer.max_size/1
  # (README.md, "Replace scenarios"). The tests run in order: each one
  # builds on the replaces before it.

  @store "/root/precompiled"
  @differs "/root/differs/Elixir.Toolshed.Impl.beam"
  @replaced [:circular_buffer, :recon, :circuits_gpio, :trie_hard, :property_table]
  @dependents_snap "for n <- [VintageNet, VintageNet.Supervisor, NervesUEvent, " <>
                     "Nerves.Runtime.Supervisor, DeviceFixture.Prober], into: %{}, " <>
                     "do: {n, Process.whereis(n)}"

  defp dev(expr), do: DeviceQemu.dev!(expr)
  defp value(expr), do: DeviceQemu.value!(expr)

  # The call's printed lines and its inspected value.
  defp run(expr) do
    out =
      dev(
        "r = (#{expr}); IO.puts(\"\\nvalue: \" <> inspect(r, " <>
          "limit: :infinity, printable_limit: :infinity, width: :infinity)); :done"
      )

    case Regex.run(~r/^value: (.*)$/m, out) do
      [_, value] -> {out, String.trim(value)}
      nil -> raise "no value for #{inspect(expr)} in:\n#{out}"
    end
  end

  defp line(name_vsn, tag, detail),
    do: ~r/precompiled: #{Regex.escape(name_vsn)}\s+#{tag}\s+#{detail}/

  setup_all do
    on_exit(&DeviceQemu.stop!/0)
    DeviceQemu.boot!(offline: false, fresh: true)
    :ok
  end

  test "1. firmware chunks: prod strips Dbgi and Docs, dev keeps Docs" do
    chunks =
      value(~s"""
      Application.spec(:circular_buffer, :modules)
      |> Enum.map(fn m ->
        {:ok, {_, cs}} = :beam_lib.chunks(:code.which(m), [~c"Dbgi", ~c"Docs"], [:allow_missing_chunks])
        for {id, data} <- cs, data != :missing_chunk, do: List.to_string(id)
      end)
      |> Enum.uniq()
      """)

    case DeviceQemu.firmware_env() do
      "prod" -> assert chunks == "[[]]"
      "dev" -> assert chunks == ~s|[["Docs"]]|
    end

    assert value(":code.lib_dir(:circular_buffer)") ==
             ~s|~c"/srv/erlang/lib/circular_buffer-1.1.0"|

    # DEVICE_SHAKE: the firmware copy has no max_size/1.
    assert value(
             "Code.ensure_loaded(CircularBuffer); function_exported?(CircularBuffer, :max_size, 1)"
           ) ==
             "false"
  end

  test "2. :stripped_only on circular_buffer brings back docs and debug info" do
    DeviceQemu.wait_online!()
    {out, v} = run("Precompiled.install(:circular_buffer, replace_existing_code: :stripped_only)")
    assert v =~ "{:ok, [%Precompiled.Installed{app: :circular_buffer"
    assert v =~ "role: :replacement"
    assert out =~ line("circular_buffer 1.1.0", "REPLACED", "stripped_only: stripped 3, shaken 1")
    # The release consolidated these impls: they are dispatched.
    refute out =~ "is not dispatched"

    assert value(":code.which(CircularBuffer)") ==
             ~s|~c"#{@store}/circular_buffer-1.1.0/ebin/Elixir.CircularBuffer.beam"|

    assert value("elem(Code.fetch_docs(CircularBuffer), 0)") == ":docs_v1"

    # Removed at once: a breakpoint left set would stop the next caller in pry.
    assert value("id = IEx.break!(CircularBuffer, :new, 1); IEx.Pry.remove_breaks(); id") =~
             ~r/^\d+$/
  end

  test "3. :missing_docs on recon keeps the firmware copy" do
    DeviceQemu.wait_online!()
    {out, v} = run("Precompiled.install(:recon, replace_existing_code: :missing_docs)")
    assert v == "{:ok, []}"
    assert out =~ line("recon 2.5.6", "KEEP", "firmware copy already has what the build has")
    refute out =~ "REPLACED"
    assert value(":code.which(:recon)") == ~s|~c"/srv/erlang/lib/recon-2.5.6/ebin/recon.beam"|
  end

  test "4. :missing_debug on recon replaces it" do
    DeviceQemu.wait_online!()
    {out, v} = run("Precompiled.install(:recon, replace_existing_code: :missing_debug)")
    assert v =~ "{:ok, [%Precompiled.Installed{app: :recon"
    assert out =~ line("recon 2.5.6", "REPLACED", "missing_debug: ")
    assert value(":code.which(:recon)") == ~s|~c"#{@store}/recon-2.5.6/ebin/recon.beam"|

    assert value(
             "match?({:ok, {:recon, [debug_info: {:debug_info_v1, _, _}]}}, " <>
               ":beam_lib.chunks(:code.which(:recon), [:debug_info]))"
           ) == "true"

    assert value(":recon.info(self(), :memory)") =~ "{:memory,"
  end

  test "5. the tree-shaken CircularBuffer.max_size/1 is back under :stripped_only" do
    rec = "Precompiled.Device.Loader.replacement(:circular_buffer)"
    assert value("#{rec}.mode") == ":stripped_only"
    assert value("#{rec}.classes[CircularBuffer]") == ":shaken"

    # The firmware's own file still lacks it; the loaded build has it.
    assert value(
             "{:ok, {_, [exports: e]}} = :beam_lib.chunks(String.to_charlist(" <>
               "#{rec}.lib_dir <> \"/ebin/Elixir.CircularBuffer.beam\"), [:exports]); " <>
               "{:max_size, 1} in e"
           ) == "false"

    assert value("CircularBuffer.max_size(CircularBuffer.new(4))") == "4"
  end

  test "6. circuits_gpio under :yes: the NIF loads from the store" do
    DeviceQemu.wait_online!()

    {out, v} =
      run(~s|Precompiled.install({:circuits_gpio, "2.3.1"}, replace_existing_code: :yes)|)

    assert v =~ "{:ok, [%Precompiled.Installed{app: :circuits_gpio"
    assert out =~ line("circuits_gpio 2.3.1", "REPLACED", "yes: ")
    refute out =~ "is not dispatched"

    assert out =~
             line(
               "circuits_gpio 2.3.1",
               "WARN",
               "NIF: resources opened before the replace now raise ArgumentError"
             )

    assert value("Circuits.GPIO.backend_info()") =~ "name: Circuits.GPIO.CDev"
    assert value(":code.priv_dir(:circuits_gpio)") == ~s|~c"#{@store}/circuits_gpio-2.3.1/priv"|

    assert value(
             ~s|File.read!("/proc/self/maps") =~ "#{@store}/circuits_gpio-2.3.1/priv/gpio_nif.so"|
           ) ==
             "true"
  end

  test "7. trie_hard under :yes: a held resource raises, a new one works" do
    DeviceQemu.wait_online!()
    up = "elem(:erlang.statistics(:wall_clock), 0)"
    before = String.to_integer(value(up))
    assert value("DeviceFixture.Prober.stats().errors[:trie_held]") == "nil"

    {out, v} = run("Precompiled.install(:trie_hard, replace_existing_code: :yes)")
    assert v =~ "{:ok, [%Precompiled.Installed{app: :trie_hard"
    assert out =~ line("trie_hard 0.3.0", "REPLACED", "yes: ")
    assert out =~ line("trie_hard 0.3.0", "WARN", "NIF: resources opened before")

    Process.sleep(500)
    assert value("DeviceFixture.Prober.stats().errors[:trie_held] > 0") == "true"

    assert value("DeviceFixture.Prober.stats().last_error") =~
             ~r/^\{:trie_held, "\*\* \(ArgumentError\)/

    assert value(~s|t = TrieHard.new(); :ok = TrieHard.insert(t, "b", 2); TrieHard.get(t, "b")|) ==
             "2"

    # The same VM: no restart, no reboot.
    assert String.to_integer(value(up)) > before
    assert value(":init.get_status()") == "{:started, :started}"
  end

  test "8. the prober never saw a firmware file after a swap; property_table dependents keep their pids" do
    DeviceQemu.wait_online!()
    before = value(@dependents_snap)
    refute before =~ "nil"

    {out, v} = run("Precompiled.install(:property_table, replace_existing_code: :stripped_only)")
    assert v =~ "{:ok, [%Precompiled.Installed{app: :property_table"
    assert out =~ line("property_table 0.3.4", "REPLACED", "stripped_only: ")
    assert [warn] = Regex.run(~r/property_table 0\.3\.4\s+WARN\s+running dependents: .*$/m, out)
    assert warn =~ "vintage_net"
    assert warn =~ "nerves_uevent"

    Process.sleep(500)
    assert value(@dependents_snap) == before
    assert value(~s|VintageNet.get(["interface", "eth0", "state"])|) == ":configured"

    # Each module's files, oldest first: once in the store, never the firmware's again.
    assert value(~s"""
           for {mod, seen} <- DeviceFixture.Prober.stats().files,
               files = seen |> Enum.reverse() |> Enum.map(&elem(&1, 0)) |> Enum.reject(&is_nil/1),
               i = Enum.find_index(files, &String.starts_with?(&1, "#{@store}/")),
               i != nil,
               Enum.any?(Enum.drop(files, i), &String.starts_with?(&1, "/srv/")),
               do: mod
           """) == "[]"

    # The prober saw every app move into the store.
    assert value(~s"""
           files = DeviceFixture.Prober.stats().files
           for m <- [CircularBuffer, :recon, Circuits.GPIO, TrieHard, PropertyTable],
               do: files[m] |> hd() |> elem(0) |> String.starts_with?("#{@store}/")
           """) == "[true, true, true, true, true]"

    # Every loaded module of a replaced app runs from the store, but the
    # protocols the release consolidated.
    assert value(~s"""
           for app <- #{inspect(@replaced)},
               m <- Application.spec(app, :modules),
               {:file, f} <- [:code.is_loaded(m)],
               f = to_string(f),
               not String.starts_with?(f, "#{@store}/"),
               not String.contains?(f, "/consolidated/"),
               do: {m, f}
           """) == "[]"

    # Only the held trie ever failed.
    assert value("Map.keys(DeviceFixture.Prober.stats().errors)") == "[:trie_held]"
    assert value("DeviceFixture.Prober.stats().ok > 0") == "true"

    list = dev("Precompiled.list(); :done")
    assert list =~ line("property_table 0.3.4", "OK", ".*replaced \\(stripped_only\\)")
    assert list =~ line("trie_hard 0.3.0", "OK", ".*replaced \\(yes\\)")
  end

  test "9. refusals: protected apps, differing code, code in use" do
    assert value("Precompiled.install(:logger, replace_existing_code: :yes)") ==
             "{:error, {:replace_protected, :logger, :elixir}}"

    assert value("Precompiled.install(:precompiled, replace_existing_code: :yes)") ==
             "{:error, {:replace_protected, :precompiled, :installer}}"

    # A firmware whose code differs from the build, as a fork's would:
    # Toolshed.Impl, compiled here with the same exports and other bodies,
    # loaded from a file on /data in place of the firmware's.
    DeviceQemu.wait_online!()
    impl = ~s|~c"#{@differs}"|

    assert value("""
           [{m, bin}] = Code.compile_string(\"\"\"
           defmodule Toolshed.Impl do
             def process_proc(_, _, _), do: :differs
             def read_or_empty(_), do: :differs
           end
           \"\"\")
           File.mkdir_p!(Path.dirname(#{impl}))
           File.write!(#{impl}, bin)
           :code.purge(m)
           {:module, m} = :code.load_binary(m, #{impl}, bin)
           :code.purge(m)
           :code.which(m)
           """) == impl

    assert value("Precompiled.install(:toolshed, replace_existing_code: :stripped_only)") ==
             "{:error, {:code_differs, :toolshed, Toolshed.Impl}}"

    # Nothing changed; then the firmware's own copy again.
    assert value(":code.which(Toolshed.Impl)") == impl
    assert value(":code.lib_dir(:toolshed)") == ~s|~c"/srv/erlang/lib/toolshed-0.5.0"|

    assert value(
             "m = Toolshed.Impl; :code.purge(m); :code.delete(m); :code.purge(m); " <>
               ":code.load_file(m); :code.which(m)"
           ) == ~s|~c"/srv/erlang/lib/toolshed-0.5.0/ebin/Elixir.Toolshed.Impl.beam"|

    # recon back to the firmware copy, and a process outside it sleeping in
    # its code: no option overrides the refusal on install.
    assert value("Precompiled.uninstall(:recon)") == ":ok"
    assert value(":code.which(:recon)") == ~s|~c"/srv/erlang/lib/recon-2.5.6/ebin/recon.beam"|

    in_use =
      value("""
      holder = spawn(fn -> :recon.proc_window(:memory, 3, 60_000) end)
      Process.sleep(500)
      r = Precompiled.install(:recon, replace_existing_code: :missing_debug)
      f = Precompiled.install(:recon, replace_existing_code: :missing_debug, force: true)
      Process.exit(holder, :kill)
      {r, f, holder}
      """)

    assert [_, pid, holder] =
             Regex.run(
               ~r/^\{\{:error, \{:in_use, :recon(?:_lib)?, \[(#PID<[\d.]+>)\]\}\}, \{:error, \{:bad_option, :force\}\}, (#PID<[\d.]+>)\}$/,
               in_use
             )

    assert pid == holder
    assert value(":code.which(:recon)") == ~s|~c"/srv/erlang/lib/recon-2.5.6/ebin/recon.beam"|
    assert value("List.keymember?(Application.started_applications(), :recon, 0)") == "true"

    # With the holder gone the same call replaces it, from the store's copy.
    {out, v} = run("Precompiled.install(:recon, replace_existing_code: :missing_debug)")
    assert out =~ line("recon 2.5.6", "REPLACED", "missing_debug: ")
    assert v =~ "from_cache?: true"
  end

  test "10. uninstall/2 restores the firmware copy of every replaced app" do
    for app <- @replaced do
      assert value("Precompiled.uninstall(#{inspect(app)})") == ":ok"
    end

    assert value("for app <- #{inspect(@replaced)}, do: to_string(:code.lib_dir(app))") ==
             inspect([
               "/srv/erlang/lib/circular_buffer-1.1.0",
               "/srv/erlang/lib/recon-2.5.6",
               "/srv/erlang/lib/circuits_gpio-2.3.1",
               "/srv/erlang/lib/trie_hard-0.3.0",
               "/srv/erlang/lib/property_table-0.3.4"
             ])

    assert value(~s"""
           for app <- #{inspect(@replaced)},
               m <- Application.spec(app, :modules),
               {:file, f} <- [:code.is_loaded(m)],
               not String.starts_with?(to_string(f), "/srv/"),
               do: {m, f}
           """) == "[]"

    assert value(
             "started = for {a, _, _} <- Application.started_applications(), do: a; " <>
               "Enum.reject(#{inspect(@replaced)}, &(&1 in started))"
           ) == "[]"

    assert value("Enum.uniq(for i <- Precompiled.list(), do: i.loaded?)") == "[false]"
    assert value("function_exported?(CircularBuffer, :max_size, 1)") == "false"
    assert value("Circuits.GPIO.backend_info()") =~ "name: Circuits.GPIO.CDev"

    assert value(~s|t = TrieHard.new(); :ok = TrieHard.insert(t, "c", 3); TrieHard.get(t, "c")|) ==
             "3"
  end

  test "11. after a reboot every app runs the firmware copy; a second replace is cached" do
    DeviceQemu.reboot!()

    assert value("for app <- #{inspect(@replaced)}, do: to_string(:code.lib_dir(app))") =~
             ~r/^\["\/srv\/erlang\/lib\/circular_buffer-1\.1\.0", "\/srv\/erlang\/lib\/recon-/

    assert value(
             "for {m, f} <- :code.all_loaded(), is_list(f), " <>
               "String.starts_with?(to_string(f), \"#{@store}/\"), do: m"
           ) == "[]"

    assert value(
             "Enum.filter(:code.get_path(), &String.starts_with?(to_string(&1), \"#{@store}/\"))"
           ) == "[]"

    assert value(
             "started = for {a, _, _} <- Application.started_applications(), do: a; " <>
               "Enum.reject(#{inspect(@replaced)}, &(&1 in started))"
           ) == "[]"

    DeviceQemu.wait_online!()
    {out, v} = run("Precompiled.install(:recon, replace_existing_code: :missing_debug)")
    assert out =~ line("recon 2.5.6", "REPLACED", "missing_debug: ")
    assert v =~ "from_cache?: true"
    assert out =~ "(1 from cache)"
    assert value(":code.which(:recon)") == ~s|~c"#{@store}/recon-2.5.6/ebin/recon.beam"|
  end
end
