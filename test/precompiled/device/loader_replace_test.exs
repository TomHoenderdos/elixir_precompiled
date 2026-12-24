# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.LoaderReplaceTest do
  # A firmware app swapped for its store build and back, in a peer per
  # code loading mode, never in this VM.
  use ExUnit.Case, async: false
  import Precompiled.DeviceFixture, only: [files: 1]
  alias Precompiled.Device.Loader
  alias Precompiled.Device.Replace
  alias Precompiled.ReplaceFixture
  alias Precompiled.TestPeer

  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  @main """
  defmodule RepApp do
    @moduledoc "The app under replacement."
    @doc "Answers."
    def ping, do: :pong
    def loop, do: receive(do: (:stop -> :ok))
    def extra, do: :extra
  end
  """

  @helper "defmodule RepApp.Helper do\n def x, do: 1\nend"

  @sup """
  defmodule RepApp.Sup do
    use Application
    def start(_type, _args) do
      Supervisor.start_link([%{id: :loop, start: {Task, :start_link, [RepApp, :loop, []]}}],
        strategy: :one_for_one
      )
    end
  end
  """

  @proto """
  defprotocol RepApp.Proto do
    def go(x)
  end

  defimpl RepApp.Proto, for: Atom do
    def go(_), do: :went
  end
  """

  # RepApp.Proto consolidated for `types` from the build's beam (it has
  # the debug info consolidation reads), in a consolidated dir ahead of
  # everything on the peer's path, as a release has it.
  defp consolidate(peer, dir, pair, types) do
    consolidated = Path.join([dir, "rel", "consolidated"])
    File.mkdir_p!(consolidated)
    true = rpc(peer, :code, :add_patha, [ebin(pair.build)])
    {:ok, bin} = rpc(peer, Protocol, :consolidate, [RepApp.Proto, types])
    true = rpc(peer, :code, :del_path, [ebin(pair.build)])
    File.write!(Path.join(consolidated, "Elixir.RepApp.Proto.beam"), bin)
    true = rpc(peer, :code, :add_patha, [String.to_charlist(consolidated)])
    consolidated
  end

  setup ctx do
    {peer, _node} =
      if ctx[:peer_mode] == :interactive,
        do: TestPeer.start_interactive(),
        else: TestPeer.start_embedded()

    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        _, _ -> :ok
      end
    end)

    %{peer: peer}
  end

  defp call(peer, fun, args), do: :peer.call(peer, Loader, fun, args, 30_000)
  defp rpc(peer, m, f, a), do: :peer.call(peer, m, f, a, 30_000)

  defp peer_fun(peer, source) do
    {fun, _binding} = rpc(peer, Code, :eval_string, [source])
    fun
  end

  defp started?(peer, app) do
    rpc(peer, Application, :started_applications, []) |> List.keymember?(app, 0)
  end

  defp start_type(peer, app) do
    case rpc(peer, :application, :info, [])[:started] |> List.keyfind(app, 0) do
      {^app, type} -> type
      nil -> nil
    end
  end

  defp loaded_from(peer, mod) do
    case rpc(peer, :code, :is_loaded, [mod]) do
      {:file, file} -> to_string(file)
      false -> nil
    end
  end

  defp file({:file, file}), do: to_string(file)
  defp file(_), do: ""

  defp ebin(path), do: String.to_charlist(Path.join(path, "ebin"))
  defp code_path?(peer, path), do: ebin(path) in rpc(peer, :code, :get_path, [])

  defp app_modules(root, app) do
    {:ok, [{:application, ^app, props}]} =
      :file.consult(String.to_charlist(Path.join([root, "ebin", "#{app}.app"])))

    props[:modules]
  end

  # The firmware copy on the peer's code path, loaded, and started with
  # `type` unless it is :loaded.
  defp boot(peer, pair, app, type \\ :temporary) do
    true = rpc(peer, :code, :add_pathz, [ebin(pair.firmware)])
    :ok = rpc(peer, :code, :ensure_modules_loaded, [app_modules(pair.firmware, app)])
    :ok = rpc(peer, :application, :load, [app])
    if type != :loaded, do: :ok = rpc(peer, :application, :start, [app, type])
    :ok
  end

  defp replace_opts(peer, app, pair, extra \\ []) do
    {:ok, fw} = rpc(peer, Replace, :firmware, [app])
    classes = rpc(peer, Replace, :classify, [fw, ReplaceFixture.beams(pair.build, app)])
    [files: files(pair.build), firmware: fw, mode: :stripped_only, classes: classes] ++ extra
  end

  defp rep_app(peer, dir, opts \\ []) do
    {type, opts} = Keyword.pop(opts, :type, :temporary)
    {sources, opts} = Keyword.pop(opts, :sources, [@main, @helper, @sup])
    pair = ReplaceFixture.pair(dir, :rep_app, "1.0.0", sources, opts ++ [mod: RepApp.Sup])
    :ok = boot(peer, pair, :rep_app, type)
    pair
  end

  # Every firmware module back from the firmware dir, the app as `type`,
  # no record and no store path.
  defp firmware_loaded!(peer, app, pair, type \\ :temporary) do
    for mod <- app_modules(pair.firmware, app) do
      file = loaded_from(peer, mod)
      assert file && String.starts_with?(file, pair.firmware), "#{inspect(mod)} from #{file}"
    end

    assert start_type(peer, app) == type
    assert call(peer, :replacement, [app]) == nil
    refute call(peer, :activated?, [app])
    refute code_path?(peer, pair.build)
  end

  defp store_loaded!(peer, app, pair) do
    for mod <- app_modules(pair.build, app) do
      file = loaded_from(peer, mod)
      assert file && String.starts_with?(file, pair.build), "#{inspect(mod)} from #{file}"
    end

    assert code_path?(peer, pair.build)
  end

  defp nif_counts(peer), do: rpc(peer, RepNif, :counts, [])

  for mode <- [:embedded, :interactive] do
    describe "replace/3 (#{mode})" do
      @describetag peer_mode: mode

      test "a stripped app comes back with Docs and Dbgi, from the store path", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair = rep_app(peer, dir, firmware: :stripped)
        assert rpc(peer, Code, :fetch_docs, [RepApp]) == {:error, :chunk_not_found}
        task = loop_task(peer)

        assert {:ok, %{nif?: false, warnings: [], dependents: []}} =
                 call(peer, :replace, [:rep_app, pair.build, replace_opts(peer, :rep_app, pair)])

        assert rpc(peer, Code, :fetch_docs, [RepApp]) |> elem(0) == :docs_v1
        which = rpc(peer, :code, :which, [RepApp])

        assert {:ok, {_, [debug_info: {:debug_info_v1, _, _}]}} =
                 rpc(peer, :beam_lib, :chunks, [which, [:debug_info]])

        assert to_string(which) =~ pair.build
        store_loaded!(peer, :rep_app, pair)
        assert started?(peer, :rep_app)
        assert rpc(peer, RepApp, :ping, []) == :pong
        # The app restarted: its own process was not in the way.
        refute rpc(peer, Process, :alive?, [task])
        assert rpc(peer, Process, :alive?, [loop_task(peer)])
        assert rpc(peer, :code, :lib_dir, [:rep_app]) == String.to_charlist(pair.build)

        assert %{mode: :stripped_only, classes: %{RepApp => :stripped}, lib_dir: lib_dir} =
                 call(peer, :replacement, [:rep_app])

        assert lib_dir == pair.firmware
      end

      test "a shaken function exists again", %{peer: peer, tmp_dir: dir} do
        pair = rep_app(peer, dir, firmware: {:shaken, RepApp, {:extra, 0}})
        refute rpc(peer, Kernel, :function_exported?, [RepApp, :extra, 0])
        opts = replace_opts(peer, :rep_app, pair)
        assert opts[:classes][RepApp] == :shaken

        assert {:ok, _} = call(peer, :replace, [:rep_app, pair.build, opts])
        assert rpc(peer, RepApp, :extra, []) == :extra
      end

      test "the firmware copy never loads during the swap: prober sees no firmware file", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair = rep_app(peer, dir, firmware: :stripped)

        prober =
          peer_fun(peer, """
          fn ->
            tab = :ets.new(:rep_probe, [:named_table, :public, :duplicate_bag])
            loop = fn loop ->
              path = :persistent_term.get(:rep_path_added, false)
              dropped = :persistent_term.get(:rep_dropped, false)
              loaded = :code.is_loaded(RepApp)
              which = :code.which(RepApp)
              ok = try do RepApp.ping() == :pong catch _, _ -> false end
              :ets.insert(tab, {path, dropped, loaded, which, ok})
              Process.sleep(2)
              loop.(loop)
            end
            loop.(loop)
          end
          """)

        # Marks the path and the drop, then widens the window before the load to 30 ms.
        hook =
          peer_fun(peer, """
          fn
            :path_added ->
              :persistent_term.put(:rep_path_added, true)
            :dropped ->
              :persistent_term.put(:rep_dropped, true)
              Process.sleep(30)
            _ ->
              :ok
          end
          """)

        pid = rpc(peer, :erlang, :spawn, [prober])
        wait_rows(peer, 5)
        opts = replace_opts(peer, :rep_app, pair, hook: hook)
        assert {:ok, _} = call(peer, :replace, [:rep_app, pair.build, opts])
        Process.sleep(20)
        rows = rpc(peer, :ets, :tab2list, [:rep_probe])
        rpc(peer, Process, :exit, [pid, :kill])
        # Every sample from the drop on: neither loaded from nor resolved to
        # the firmware dir.
        window =
          for {_, true, loaded, which, ok} <- rows, do: {file(loaded), to_string(which), ok}

        assert length(window) > 5

        for {loaded, which, _ok} <- window do
          refute which =~ pair.firmware
          refute loaded =~ pair.firmware
        end

        # Embedded mode does not autoload: calls in the window fail.
        if unquote(mode) == :embedded,
          do: assert(Enum.any?(window, &(elem(&1, 2) == false)))

        # Before the path changed every call answered.
        assert Enum.all?(rows, fn {path?, _, _, _, ok} -> ok or path? end)
        store_loaded!(peer, :rep_app, pair)
      end

      test "a process outside the app running its code: {:in_use, mod, pids}, app still running, nothing changed",
           %{peer: peer, tmp_dir: dir} do
        pair = rep_app(peer, dir, firmware: :stripped)
        pid = rpc(peer, :erlang, :spawn, [RepApp, :loop, []])
        Process.sleep(50)

        assert {:error, {:in_use, RepApp, [^pid]}} =
                 call(peer, :replace, [:rep_app, pair.build, replace_opts(peer, :rep_app, pair)])

        firmware_loaded!(peer, :rep_app, pair)
        assert rpc(peer, Process, :alive?, [pid])
      end

      test "a firmware module with no file on disk is refused before anything changes", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair = rep_app(peer, dir, firmware: :stripped)
        opts = replace_opts(peer, :rep_app, pair)
        opts = Keyword.update!(opts, :firmware, &put_in(&1, [:files, RepApp.Helper], nil))

        assert {:error, {:replace_failed, :rep_app, {:no_firmware_file, RepApp.Helper}}} =
                 call(peer, :replace, [:rep_app, pair.build, opts])

        firmware_loaded!(peer, :rep_app, pair)
      end

      test "firmware and files are required", %{peer: peer, tmp_dir: dir} do
        pair = rep_app(peer, dir)
        opts = replace_opts(peer, :rep_app, pair)

        assert {:error, {:bad_option, :files}} =
                 call(peer, :replace, [:rep_app, pair.build, Keyword.delete(opts, :files)])

        assert {:error, {:bad_option, :firmware}} =
                 call(peer, :replace, [:rep_app, pair.build, Keyword.delete(opts, :firmware)])

        firmware_loaded!(peer, :rep_app, pair)
      end

      test "inject at each B stage restores the firmware copy and returns replace_failed", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair = rep_app(peer, dir, firmware: :stripped)
        opts = replace_opts(peer, :rep_app, pair)

        for stage <- [:decided, :stopped, :path_added, :dropped, :loaded, :app_loaded] do
          assert {:error, {:replace_failed, :rep_app, :boom}} =
                   call(peer, :replace, [:rep_app, pair.build, opts ++ [inject: {stage, :boom}]])

          firmware_loaded!(peer, :rep_app, pair)
          assert rpc(peer, RepApp, :ping, []) == :pong
        end

        # A clean replace still works afterwards.
        assert {:ok, _} = call(peer, :replace, [:rep_app, pair.build, opts])
        store_loaded!(peer, :rep_app, pair)
      end

      test "runtime env set before the replace survives it", %{peer: peer, tmp_dir: dir} do
        pair = rep_app(peer, dir, firmware: :stripped)
        :ok = rpc(peer, Application, :put_env, [:rep_app, :runtime, 42])

        assert {:ok, _} =
                 call(peer, :replace, [:rep_app, pair.build, replace_opts(peer, :rep_app, pair)])

        assert rpc(peer, Application, :get_env, [:rep_app, :runtime]) == 42
        assert :ok = call(peer, :deactivate, [:rep_app, pair.build, false])
        assert rpc(peer, Application, :get_env, [:rep_app, :runtime]) == 42
      end

      test "a consolidated protocol stays the release's copy", %{peer: peer, tmp_dir: dir} do
        proto = """
        defprotocol RepApp.Proto do
          def go(x)
        end

        defimpl RepApp.Proto, for: Atom do
          def go(_), do: :went
        end
        """

        pair =
          ReplaceFixture.pair(dir, :rep_app, "1.0.0", [@main, proto], firmware: :stripped)

        # A release's consolidated dir, ahead of the app's own ebin.
        consolidated = Path.join([dir, "rel", "consolidated"])
        File.mkdir_p!(consolidated)
        beam = "Elixir.RepApp.Proto.beam"
        File.cp!(Path.join([pair.firmware, "ebin", beam]), Path.join(consolidated, beam))
        true = rpc(peer, :code, :add_patha, [String.to_charlist(consolidated)])
        :ok = boot(peer, pair, :rep_app)

        opts = replace_opts(peer, :rep_app, pair)
        assert opts[:firmware].kept == [RepApp.Proto]
        refute Map.has_key?(opts[:classes], RepApp.Proto)

        assert {:ok, _} = call(peer, :replace, [:rep_app, pair.build, opts])
        assert loaded_from(peer, RepApp.Proto) == Path.join(consolidated, beam)
        assert loaded_from(peer, RepApp.Proto.Atom) =~ pair.build
        assert rpc(peer, RepApp.Proto, :go, [:a]) == :went

        assert :ok = call(peer, :deactivate, [:rep_app, pair.build, false])
        assert loaded_from(peer, RepApp.Proto) == Path.join(consolidated, beam)
        assert loaded_from(peer, RepApp.Proto.Atom) =~ pair.firmware
      end

      test "a consolidated protocol loaded after the replace is the release's copy", %{
        peer: peer,
        tmp_dir: dir
      } do
        proto = """
        defprotocol RepApp.Proto do
          def go(x)
        end

        defimpl RepApp.Proto, for: Atom do
          def go(_), do: :went
        end
        """

        pair =
          ReplaceFixture.pair(dir, :rep_app, "1.0.0", [@main, proto], firmware: :stripped)

        consolidated = Path.join([dir, "rel", "consolidated"])
        File.mkdir_p!(consolidated)
        beam = "Elixir.RepApp.Proto.beam"
        File.cp!(Path.join([pair.firmware, "ebin", beam]), Path.join(consolidated, beam))
        true = rpc(peer, :code, :add_patha, [String.to_charlist(consolidated)])
        :ok = boot(peer, pair, :rep_app)

        # A release loads its protocols lazily: not loaded when the replace starts.
        rpc(peer, :code, :purge, [RepApp.Proto])
        true = rpc(peer, :code, :delete, [RepApp.Proto])
        rpc(peer, :code, :purge, [RepApp.Proto])

        opts = replace_opts(peer, :rep_app, pair)
        assert opts[:firmware].kept == [RepApp.Proto]

        assert {:ok, _} = call(peer, :replace, [:rep_app, pair.build, opts])
        assert rpc(peer, RepApp.Proto, :go, [:a]) == :went
        assert loaded_from(peer, RepApp.Proto) == Path.join(consolidated, beam)
      end

      test "an impl the consolidated protocol lists gives no dispatch warning", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair = ReplaceFixture.pair(dir, :rep_app, "1.0.0", [@main, @proto], firmware: :stripped)
        consolidate(peer, dir, pair, [Atom])
        :ok = boot(peer, pair, :rep_app)
        assert rpc(peer, Protocol, :consolidated?, [RepApp.Proto])

        opts = replace_opts(peer, :rep_app, pair)
        assert opts[:firmware].kept == [RepApp.Proto]
        assert {:ok, %{warnings: []}} = call(peer, :replace, [:rep_app, pair.build, opts])
        assert rpc(peer, RepApp.Proto, :go, [:a]) == :went
      end

      test "an impl the consolidated protocol does not list gives the dispatch warning", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair = ReplaceFixture.pair(dir, :rep_app, "1.0.0", [@main, @proto], firmware: :stripped)
        consolidate(peer, dir, pair, [])
        :ok = boot(peer, pair, :rep_app)

        opts = replace_opts(peer, :rep_app, pair)

        assert {:ok, %{warnings: warnings}} =
                 call(peer, :replace, [:rep_app, pair.build, opts])

        assert warnings == [
                 "RepApp.Proto impl for Atom is not dispatched: " <>
                   "protocols are consolidated in this release"
               ]
      end

      test "a kept protocol that cannot load refuses the replace before anything changes", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair =
          ReplaceFixture.pair(dir, :rep_app, "1.0.0", [@main, @helper, @sup, @proto],
            firmware: :stripped,
            mod: RepApp.Sup
          )

        consolidated = consolidate(peer, dir, pair, [Atom])
        :ok = boot(peer, pair, :rep_app)
        master = rpc(peer, :application_controller, :get_master, [:rep_app])
        assert is_pid(master)
        rpc(peer, :code, :purge, [RepApp.Proto])
        true = rpc(peer, :code, :delete, [RepApp.Proto])
        rpc(peer, :code, :purge, [RepApp.Proto])

        opts = replace_opts(peer, :rep_app, pair)
        File.rm!(Path.join(consolidated, "Elixir.RepApp.Proto.beam"))

        assert {:error, {:replace_failed, :rep_app, {:kept_load_failed, RepApp.Proto, :enoent}}} =
                 call(peer, :replace, [:rep_app, pair.build, opts])

        # Never stopped: the same application master.
        assert rpc(peer, :application_controller, :get_master, [:rep_app]) == master
        assert loaded_from(peer, RepApp) =~ pair.firmware
        refute code_path?(peer, pair.build)
      end

      test "a :permanent app stays :permanent; a loaded-not-started app stays not started", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair = rep_app(peer, Path.join(dir, "a"), firmware: :stripped, type: :permanent)

        assert {:ok, _} =
                 call(peer, :replace, [:rep_app, pair.build, replace_opts(peer, :rep_app, pair)])

        assert start_type(peer, :rep_app) == :permanent
        assert :ok = call(peer, :deactivate, [:rep_app, pair.build, false])
        firmware_loaded!(peer, :rep_app, pair, :permanent)

        idle =
          ReplaceFixture.pair(
            Path.join(dir, "b"),
            :rep_idle,
            "1.0.0",
            [
              "defmodule RepIdle do\n @doc \"x\"\n def x, do: 1\nend"
            ],
            firmware: :stripped
          )

        :ok = boot(peer, idle, :rep_idle, :loaded)

        assert {:ok, _} =
                 call(peer, :replace, [:rep_idle, idle.build, replace_opts(peer, :rep_idle, idle)])

        refute started?(peer, :rep_idle)
        assert rpc(peer, :application, :get_key, [:rep_idle, :vsn]) == {:ok, ~c"1.0.0"}
        store_loaded!(peer, :rep_idle, idle)

        assert :ok = call(peer, :deactivate, [:rep_idle, idle.build, false])
        firmware_loaded!(peer, :rep_idle, idle, nil)
        assert rpc(peer, :application, :get_key, [:rep_idle, :vsn]) == {:ok, ~c"1.0.0"}
      end

      test "an on_load module loads last; a failing on_load restores and returns replace_failed",
           %{peer: peer, tmp_dir: dir} do
        on_load = """
        defmodule RepOn do
          @on_load :init
          def init do
            cond do
              not :erlang.module_loaded(RepOn.Helper) -> :helper_first
              :persistent_term.get(:rep_on_fail, false) and
                  String.ends_with?(List.to_string(:code.lib_dir(:rep_on)), "/build/rep_on-1.0.0") ->
                :failed
              true -> :ok
            end
          end
          def ok?, do: true
        end
        """

        pair =
          ReplaceFixture.pair(dir, :rep_on, "1.0.0", [on_load, "defmodule RepOn.Helper do\nend"],
            firmware: :stripped
          )

        assert app_modules(pair.build, :rep_on) == [RepOn, RepOn.Helper]
        true = rpc(peer, :code, :add_pathz, [ebin(pair.firmware)])
        :ok = rpc(peer, :code, :ensure_modules_loaded, [[RepOn.Helper]])
        :ok = rpc(peer, :code, :ensure_modules_loaded, [[RepOn]])
        :ok = rpc(peer, :application, :start, [:rep_on])
        opts = replace_opts(peer, :rep_on, pair)

        assert {:ok, %{nif?: true}} = call(peer, :replace, [:rep_on, pair.build, opts])
        store_loaded!(peer, :rep_on, pair)
        assert :ok = call(peer, :deactivate, [:rep_on, pair.build, false])
        firmware_loaded!(peer, :rep_on, pair)

        rpc(peer, :persistent_term, :put, [:rep_on_fail, true])

        assert {:error, {:replace_failed, :rep_on, {:on_load_failed, RepOn, _}}} =
                 call(peer, :replace, [:rep_on, pair.build, opts])

        firmware_loaded!(peer, :rep_on, pair)
        assert rpc(peer, RepOn, :ok?, []) == true
      end

      test "a module of another app in the build is refused by replace_conflicts/3", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair =
          rep_app(peer, dir, firmware: :stripped, build_only: ["defmodule Logger do\nend"])

        {:file, logger} = rpc(peer, :code, :is_loaded, [Logger])
        opts = replace_opts(peer, :rep_app, pair)
        ebin = Path.join(pair.build, "ebin")

        assert {:error, {:module_loaded, Logger, _}} =
                 call(peer, :replace_conflicts, [:rep_app, ebin, opts[:firmware].modules])

        assert {:error, {:module_loaded, Logger, _}} =
                 call(peer, :replace, [:rep_app, pair.build, opts])

        assert rpc(peer, :code, :is_loaded, [Logger]) == {:file, logger}
        firmware_loaded!(peer, :rep_app, pair)

        clean = ReplaceFixture.pair(Path.join(dir, "c"), :rep_c, "1.0.0", [@helper])
        fw_mods = app_modules(clean.firmware, :rep_c)

        assert :ok =
                 call(peer, :replace_conflicts, [:rep_c, Path.join(clean.build, "ebin"), fw_mods])
      end
    end

    describe "restore (#{mode})" do
      @describetag peer_mode: mode

      test "deactivate/3 of a replaced app loads the firmware copy back and starts it with its type",
           %{peer: peer, tmp_dir: dir} do
        pair = rep_app(peer, dir, firmware: :stripped, type: :permanent)

        assert {:ok, _} =
                 call(peer, :replace, [:rep_app, pair.build, replace_opts(peer, :rep_app, pair)])

        assert :ok = call(peer, :deactivate, [:rep_app, pair.build, false])
        firmware_loaded!(peer, :rep_app, pair, :permanent)
        assert rpc(peer, Code, :fetch_docs, [RepApp]) == {:error, :chunk_not_found}
        assert rpc(peer, :code, :lib_dir, [:rep_app]) == String.to_charlist(pair.firmware)
        assert rpc(peer, RepApp, :ping, []) == :pong

        # Another path is not this replacement.
        assert {:ok, _} =
                 call(peer, :replace, [:rep_app, pair.build, replace_opts(peer, :rep_app, pair)])

        assert :ok = call(peer, :deactivate, [:rep_app, Path.join(dir, "elsewhere"), true])
        store_loaded!(peer, :rep_app, pair)
      end

      test "deactivate/3 refuses in-use without force and changes nothing", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair = rep_app(peer, dir, firmware: :stripped)

        assert {:ok, _} =
                 call(peer, :replace, [:rep_app, pair.build, replace_opts(peer, :rep_app, pair)])

        pid = rpc(peer, :erlang, :spawn, [RepApp, :loop, []])
        Process.sleep(50)

        assert {:error, {:in_use, RepApp, [^pid]}} =
                 call(peer, :deactivate, [:rep_app, pair.build, false])

        store_loaded!(peer, :rep_app, pair)
        assert started?(peer, :rep_app)
        assert call(peer, :replacement, [:rep_app]) != nil
        assert rpc(peer, Process, :alive?, [pid])

        assert :ok = call(peer, :deactivate, [:rep_app, pair.build, true])
        firmware_loaded!(peer, :rep_app, pair)
        refute rpc(peer, Process, :alive?, [pid])
      end

      test "rollback/1 restores a replacement with force", %{peer: peer, tmp_dir: dir} do
        pair = rep_app(peer, dir, firmware: :stripped)

        assert {:ok, _} =
                 call(peer, :replace, [:rep_app, pair.build, replace_opts(peer, :rep_app, pair)])

        pid = rpc(peer, :erlang, :spawn, [RepApp, :loop, []])
        Process.sleep(50)

        assert :ok = call(peer, :rollback, [[{:rep_app, pair.build}]])
        firmware_loaded!(peer, :rep_app, pair)
        refute rpc(peer, Process, :alive?, [pid])
      end

      test "rollback/1 lists a replacement whose restore failed and still undoes the rest", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair = rep_app(peer, Path.join(dir, "a"), firmware: :stripped)

        idle =
          ReplaceFixture.pair(
            Path.join(dir, "b"),
            :rep_idle,
            "1.0.0",
            ["defmodule RepIdle do\n @doc \"x\"\n def x, do: 1\nend"],
            firmware: :stripped
          )

        :ok = boot(peer, idle, :rep_idle)

        assert {:ok, _} =
                 call(peer, :replace, [:rep_app, pair.build, replace_opts(peer, :rep_app, pair)])

        assert {:ok, _} =
                 call(peer, :replace, [:rep_idle, idle.build, replace_opts(peer, :rep_idle, idle)])

        # The restore cannot read a dropped module's firmware file back.
        File.rm!(Path.join([pair.firmware, "ebin", "Elixir.RepApp.Helper.beam"]))

        assert {:error,
                [
                  {:rep_app,
                   {:restore_failed, :rep_app, {:firmware_read, RepApp.Helper, :enoent}}}
                ]} =
                 call(peer, :rollback, [[{:rep_app, pair.build}, {:rep_idle, idle.build}]])

        assert %{mode: :stripped_only} = call(peer, :replacement, [:rep_app])
        firmware_loaded!(peer, :rep_idle, idle)
      end

      test "replacement/1 is nil after restore", %{peer: peer, tmp_dir: dir} do
        pair = rep_app(peer, dir, firmware: :stripped)
        assert call(peer, :replacement, [:rep_app]) == nil

        assert {:ok, _} =
                 call(peer, :replace, [:rep_app, pair.build, replace_opts(peer, :rep_app, pair)])

        assert %{mode: :stripped_only} = call(peer, :replacement, [:rep_app])
        assert call(peer, :activated?, [:rep_app])

        # Asked again while replaced: present, nothing changes.
        assert {:error, {:already_present, :rep_app, "1.0.0"}} =
                 call(peer, :replace, [:rep_app, pair.build, replace_opts(peer, :rep_app, pair)])

        store_loaded!(peer, :rep_app, pair)
        assert :ok = call(peer, :deactivate, [:rep_app, pair.build, false])
        assert call(peer, :replacement, [:rep_app]) == nil
        # A second restore has no record to act on.
        assert :ok = call(peer, :deactivate, [:rep_app, pair.build, false])
        firmware_loaded!(peer, :rep_app, pair)
      end
    end

    describe "a host NIF (#{mode})" do
      @describetag peer_mode: mode
      @describetag :cc

      test "replace runs load, not upgrade; restore runs load again", %{peer: peer, tmp_dir: dir} do
        pair = rep_nif(peer, dir)

        # Failed before the drop: the firmware NIF stays loaded, never loaded again.
        for stage <- [:stopped, :path_added] do
          opts = replace_opts(peer, :rep_nif, pair, inject: {stage, :boom})

          assert {:error, {:replace_failed, :rep_nif, :boom}} =
                   call(peer, :replace, [:rep_nif, pair.build, opts])

          assert nif_counts(peer) == {1, 0, 0}
          assert rpc(peer, RepNif, :hi, []) == :hi
          firmware_loaded!(peer, :rep_nif, pair)
        end

        assert {:ok, %{nif?: true}} =
                 call(peer, :replace, [:rep_nif, pair.build, replace_opts(peer, :rep_nif, pair)])

        assert rpc(peer, RepNif, :hi, []) == :hi
        assert nif_counts(peer) == {2, 0, 1}

        assert :ok = call(peer, :deactivate, [:rep_nif, pair.build, false])
        assert rpc(peer, RepNif, :hi, []) == :hi
        assert nif_counts(peer) == {3, 0, 2}
        firmware_loaded!(peer, :rep_nif, pair)
      end

      test "a module loaded between the drop and the load: dropped again, the verified bytes load, never as an upgrade",
           %{peer: peer, tmp_dir: dir} do
        pair = rep_nif(peer, dir)
        # The first window autoloads RepNif from the store ebin, as a busy caller can.
        opts = replace_opts(peer, :rep_nif, pair, inject: {:window, window(peer, [1])})

        assert {:ok, %{nif?: true}} = call(peer, :replace, [:rep_nif, pair.build, opts])
        assert rpc(peer, RepNif, :hi, []) == :hi
        store_loaded!(peer, :rep_nif, pair)
        assert md5(peer, RepNif) == beam_md5(pair.build, RepNif)

        if unquote(mode) == :interactive do
          # Loads: firmware, the autoload, the final one; the one upgrade is the
          # refused attempt over the autoloaded copy.
          assert window_attempts(peer) == [1, 2]
          assert nif_counts(peer) == {3, 1, 2}
        else
          # Embedded mode never autoloads: no window to lose.
          assert window_attempts(peer) == [1]
          assert nif_counts(peer) == {2, 0, 1}
        end

        assert :ok = call(peer, :deactivate, [:rep_nif, pair.build, false])
        assert rpc(peer, RepNif, :hi, []) == :hi
        firmware_loaded!(peer, :rep_nif, pair)
      end

      test "a load that fails with the module not loaded fails at once", %{
        peer: peer,
        tmp_dir: dir
      } do
        pair = rep_nif(peer, dir, build_so?: false)
        opts = replace_opts(peer, :rep_nif, pair, inject: {:window, window(peer, [])})

        assert {:error, {:replace_failed, :rep_nif, {:on_load_failed, RepNif, :on_load_failure}}} =
                 call(peer, :replace, [:rep_nif, pair.build, opts])

        assert window_attempts(peer) == [1]
        assert rpc(peer, RepNif, :hi, []) == :hi
        firmware_loaded!(peer, :rep_nif, pair)
      end

      if mode == :interactive do
        test "an autoload in every window: refused after the last attempt, firmware restored",
             %{peer: peer, tmp_dir: dir} do
          pair = rep_nif(peer, dir)
          opts = replace_opts(peer, :rep_nif, pair, inject: {:window, window(peer, :all)})

          assert {:error,
                  {:replace_failed, :rep_nif, {:on_load_failed, RepNif, :on_load_failure}}} =
                   call(peer, :replace, [:rep_nif, pair.build, opts])

          assert window_attempts(peer) == [1, 2, 3]
          assert rpc(peer, RepNif, :hi, []) == :hi
          firmware_loaded!(peer, :rep_nif, pair)
        end
      end
    end
  end

  # The app's own process, which runs RepApp.loop/0.
  defp loop_task(peer) do
    master = rpc(peer, :application_controller, :get_master, [:rep_app])
    {sup, _mod} = rpc(peer, :application_master, :get_child, [master])
    [{:loop, pid, _, _}] = rpc(peer, Supervisor, :which_children, [sup])
    pid
  end

  defp wait_rows(peer, n, tries \\ 100) do
    size = rpc(peer, :ets, :info, [:rep_probe, :size])

    cond do
      is_integer(size) and size >= n -> :ok
      tries == 0 -> flunk("the prober did not run")
      true -> Process.sleep(10) && wait_rows(peer, n, tries - 1)
    end
  end

  # RepNif, whose NIF counts its callbacks, booted from the firmware copy.
  # build_so?: false leaves the .so out of the build, so its on_load fails.
  defp rep_nif(peer, dir, opts \\ []) do
    build_so? = Keyword.get(opts, :build_so?, true)

    src = """
    defmodule RepNif do
      @on_load :init
      # Compiling the fixture loads it in this VM, which has no :rep_nif.
      def init do
        case :code.priv_dir(:rep_nif) do
          {:error, :bad_name} -> :ok
          dir -> :erlang.load_nif(String.to_charlist(Path.join(List.to_string(dir), "rep_nif")), 0)
        end
      end
      def hi, do: :erlang.nif_error(:not_loaded)
      def counts, do: :erlang.nif_error(:not_loaded)
    end
    """

    pair = ReplaceFixture.pair(dir, :rep_nif, "1.0.0", [src], firmware: :stripped)
    so = build_nif(dir)

    for root <- [pair.firmware | if(build_so?, do: [pair.build], else: [])] do
      File.mkdir_p!(Path.join(root, "priv"))
      File.cp!(so, Path.join([root, "priv", "rep_nif.so"]))
    end

    :ok = boot(peer, pair, :rep_nif)
    assert rpc(peer, RepNif, :hi, []) == :hi
    assert nif_counts(peer) == {1, 0, 0}
    pair
  end

  # The window fun for inject: records each RepNif attempt and autoloads
  # RepNif from the code path on the attempts in `race` (:all for every one).
  defp window(peer, race) do
    race? = if race == :all, do: "true", else: "attempt in #{inspect(race)}"

    peer_fun(peer, """
    fn
      RepNif, attempt ->
        :persistent_term.put(:rep_window, :persistent_term.get(:rep_window, []) ++ [attempt])
        if #{race?}, do: :code.ensure_loaded(RepNif)
      _, _ ->
        :ok
    end
    """)
  end

  defp window_attempts(peer), do: rpc(peer, :persistent_term, :get, [:rep_window, []])

  defp md5(peer, mod), do: rpc(peer, mod, :module_info, [:md5])

  defp beam_md5(root, mod) do
    {:ok, {^mod, md5}} = :beam_lib.md5(File.read!(Path.join([root, "ebin", "#{mod}.beam"])))
    md5
  end

  # load/upgrade/unload count into the OS environment, which both copies
  # of the library share (ERTS keeps its own copy, so counts/0 reads it in
  # C); upgrade refuses.
  defp build_nif(dir) do
    c = Path.join(dir, "rep_nif.c")
    so = Path.join(dir, "rep_nif.so")

    File.write!(c, """
    #include <erl_nif.h>
    #include <stdio.h>
    #include <stdlib.h>

    static void bump(const char *name) {
      const char *v = getenv(name);
      char buf[16];
      snprintf(buf, sizeof buf, "%d", (v ? atoi(v) : 0) + 1);
      setenv(name, buf, 1);
    }

    static int load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info) {
      bump("REP_NIF_LOAD");
      return 0;
    }

    static int upgrade(ErlNifEnv *env, void **priv, void **old, ERL_NIF_TERM info) {
      bump("REP_NIF_UPGRADE");
      return -1;
    }

    static void unload(ErlNifEnv *env, void *priv) { bump("REP_NIF_UNLOAD"); }

    static ERL_NIF_TERM hi(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
      return enif_make_atom(env, "hi");
    }

    static ERL_NIF_TERM count(ErlNifEnv *env, const char *name) {
      const char *v = getenv(name);
      return enif_make_int(env, v ? atoi(v) : 0);
    }

    static ERL_NIF_TERM counts(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
      return enif_make_tuple3(env, count(env, "REP_NIF_LOAD"), count(env, "REP_NIF_UPGRADE"),
                              count(env, "REP_NIF_UNLOAD"));
    }

    static ErlNifFunc funcs[] = {{"hi", 0, hi, 0}, {"counts", 0, counts, 0}};

    ERL_NIF_INIT(Elixir.RepNif, funcs, load, NULL, upgrade, unload)
    """)

    include = Path.join([to_string(:code.root_dir()), "usr", "include"])

    flags =
      case :os.type() do
        {:unix, :darwin} -> ["-bundle", "-undefined", "dynamic_lookup"]
        _ -> ["-shared", "-fPIC"]
      end

    {out, status} =
      System.cmd("cc", flags ++ ["-I", include, "-o", so, c], stderr_to_stdout: true)

    assert status == 0, out
    so
  end
end
