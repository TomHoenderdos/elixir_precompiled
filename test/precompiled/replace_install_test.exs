# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.ReplaceInstallTest do
  # Installs load into this VM, so every test removes what it loaded on exit.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  import Precompiled.DeviceFixture
  alias Precompiled.Device.Loader
  alias Precompiled.Device.Outcome
  alias Precompiled.Fixture
  alias Precompiled.ReplaceFixture

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup %{tmp_dir: dir} do
    Application.put_env(:precompiled, :test_seams, true)
    start_supervised!(Precompiled.TestServer)
    fixture = Fixture.new(dir, offline_key: true)

    host_env =
      env(
        system: nil,
        otp: System.otp_release(),
        elixir: System.version(),
        cpu: to_string(:erlang.system_info(:system_architecture))
      )

    opts = [
      source: Fixture.base_url(),
      root: fixture.root_path,
      dir: Path.join(dir, "store"),
      env: host_env,
      quiet: true
    ]

    on_exit(fn -> unload_all(opts) end)
    %{fixture: fixture, opts: opts}
  end

  defp unload_all(opts) do
    with items when is_list(items) <- Precompiled.list(store(opts)) do
      for %{loaded?: true, app: app} <- items,
          do: Precompiled.uninstall(app, store(opts) ++ [force: true, cascade: true])
    end
  end

  defp store(opts), do: Keyword.take(opts, [:dir, :quiet])

  defp put_device_env(kw) do
    Application.put_env(:precompiled, :device, kw)
    on_exit(fn -> Application.delete_env(:precompiled, :device) end)
  end

  defp files_requested() do
    for %{path: "/precompiled/files/" <> sha} <- Fixture.requests(), do: sha
  end

  # The app's main module answers; its Sup starts it, and when the app env
  # names :fail_start, removes that file and fails (a restore then fails);
  # {:once, path} fails only while that file is there, removing it.
  # With :notify, each start sends {:started, app, monotonic integer}.
  defp sources(mod, app) do
    [
      """
      defmodule #{inspect(mod)} do
        @moduledoc "The app under replacement."
        @doc "Answers."
        def ping, do: :pong
        def loop, do: receive(do: (:stop -> :ok))
      end
      """,
      """
      defmodule #{inspect(mod)}.Sup do
        use Application
        def start(_type, _args) do
          if pid = Application.get_env(#{inspect(app)}, :notify),
            do: send(pid, {:started, #{inspect(app)}, :erlang.unique_integer([:monotonic])})

          case Application.get_env(#{inspect(app)}, :fail_start) do
            nil ->
              Supervisor.start_link([], strategy: :one_for_one)

            {:once, path} ->
              if File.exists?(path),
                do: (File.rm!(path); {:error, :boom}),
                else: Supervisor.start_link([], strategy: :one_for_one)

            path ->
              File.rm!(path)
              {:error, :boom}
          end
        end
      end
      """
    ]
  end

  # A firmware copy of `app` 1.0.0 on this VM's code path, loaded and
  # started (unless start: false), and its full build, ready to publish.
  defp firmware_app(%{tmp_dir: dir, fixture: f}, app, opts \\ []) do
    mod = Module.concat(["Rep#{System.unique_integer([:positive])}"])
    root = Path.join(dir, Atom.to_string(app))

    pair_opts =
      case Keyword.get(opts, :firmware, :stripped) do
        :extra_export -> [firmware: {:extra_export, mod, {:extra, 0}}]
        firmware -> [firmware: firmware]
      end

    only = if src = opts[:firmware_only], do: [firmware_only: [src]], else: []

    pair =
      ReplaceFixture.pair(
        root,
        app,
        "1.0.0",
        sources(mod, app),
        pair_opts ++ only ++ [mod: Module.concat(mod, Sup)]
      )

    true = :code.add_pathz(String.to_charlist(Path.join(pair.firmware, "ebin")))
    on_exit(fn -> drop(app, dir) end)
    :ok = Application.load(app)
    if Keyword.get(opts, :start, true), do: {:ok, _} = Application.ensure_all_started(app)
    %{app: app, mod: mod, pair: pair, build: publish_build(f, pair.build, app)}
  end

  # Whatever the test left of `app`: its record, the app, every path and
  # module under the test's dir.
  defp drop(app, dir) do
    :persistent_term.erase({Loader, app})

    ExUnit.CaptureLog.capture_log(fn ->
      _ = Application.stop(app)
      _ = :application.unload(app)
    end)

    for p <- :code.get_path(), String.starts_with?(List.to_string(p), dir), do: :code.del_path(p)

    for {mod, file} <- :code.all_loaded(),
        is_list(file),
        String.starts_with?(List.to_string(file), dir) do
      :code.purge(mod)
      :code.delete(mod)
      :code.purge(mod)
    end
  end

  defp publish_build(f, root, app) do
    entries = for e <- files(root), do: %{e | "mode" => 420}
    for e <- entries, do: Fixture.file(f, File.read!(Path.join(root, e["path"])))
    {ebin, priv} = Enum.split_with(entries, &String.starts_with?(&1["path"], "ebin/"))

    build(
      elixir: System.version(),
      otp: System.otp_release(),
      checksum: "sum-#{app}",
      run_id: "r-#{app}",
      ebin: ebin,
      priv: priv
    )
  end

  defp publish(f, builds) do
    Fixture.publish(
      f,
      Map.new(builds, fn {app, build} ->
        {Atom.to_string(app), manifest(%{"1.0.0" => [build]})}
      end)
    )
  end

  # The device has `apps` (app => vsn) in its firmware.
  defp present(opts, apps) do
    env = opts[:env]
    more = Map.new(apps, fn {app, vsn} -> {app, %{vsn: vsn, loaded?: true}} end)
    Keyword.put(opts, :env, %{env | present: Map.merge(env.present, more)})
  end

  defp from_firmware?(%{mod: mod, pair: pair}),
    do: String.starts_with?(to_string(:code.which(mod)), pair.firmware)

  defp from_store?(%{mod: mod}, opts),
    do: String.starts_with?(to_string(:code.which(mod)), opts[:dir])

  defp started?(app), do: List.keymember?(Application.started_applications(), app, 0)
  defp loaded?(app), do: List.keymember?(Application.loaded_applications(), app, 0)

  defp loud(opts), do: Keyword.put(opts, :quiet, false)

  describe "the option" do
    test "bad values are refused from the call and from the config", %{opts: opts} do
      assert {:error, {:bad_option, :replace_existing_code}} =
               Precompiled.install(:recon, opts ++ [replace_existing_code: :always])

      assert {:error, {:bad_option, :replace_existing_code}} =
               Precompiled.install(:recon, opts ++ [replace_existing_code: true])

      put_device_env(replace_existing_code: :never)
      assert {:error, {:bad_option, :replace_existing_code}} = Precompiled.install(:recon, opts)
    end

    test "force: is not an install option", %{opts: opts} do
      assert {:error, {:bad_option, :force}} = Precompiled.install(:recon, opts ++ [force: true])
    end

    test "dry run accepts every mode", %{opts: opts} do
      for m <- [:no, :yes, :stripped_only, :missing_docs, :missing_debug] do
        refute match?(
                 {:error, {:bad_option, _}},
                 Precompiled.install(:recon, opts ++ [dry_run: true, replace_existing_code: m])
               )
      end
    end
  end

  describe "install/2" do
    setup ctx do
      a = firmware_app(ctx, :rep_a)
      publish(ctx.fixture, [{:rep_a, a.build}])
      %{a: a, opts: present(ctx.opts, rep_a: "1.0.0")}
    end

    test ":no keeps today's refusal", %{opts: opts} do
      assert {:error, {:already_present, :rep_a, "1.0.0"}} = Precompiled.install(:rep_a, opts)
    end

    test ":stripped_only replaces a stripped app and returns role :replacement", %{
      opts: opts,
      a: a
    } do
      assert {:error, _} = Code.fetch_docs(a.mod)

      out =
        capture_io(fn ->
          assert {:ok, [%Precompiled.Installed{app: :rep_a, role: :replacement}]} =
                   Precompiled.install(
                     :rep_a,
                     loud(opts) ++ [replace_existing_code: :stripped_only]
                   )
        end)

      assert {:docs_v1, _, _, _, _, _, _} = Code.fetch_docs(a.mod)
      assert from_store?(a, opts)
      assert started?(:rep_a)
      assert a.mod.ping() == :pong
      assert %{mode: :stripped_only, classes: %{}} = Loader.replacement(:rep_a)
      assert out =~ ~r/rep_a 1\.0\.0 +REPLACED  stripped_only: stripped 2/
      refute out =~ "code changed"
    end

    test "the config default applies and the call overrides it", %{opts: opts} do
      put_device_env(replace_existing_code: :yes)

      assert {:error, {:already_present, _, _}} =
               Precompiled.install(:rep_a, opts ++ [replace_existing_code: :no])

      assert {:ok, [%{role: :replacement}]} = Precompiled.install(:rep_a, opts)
    end

    test "another version is already_present even with :yes", %{opts: opts} do
      assert {:error, {:already_present, :rep_a, "1.0.0"}} =
               Precompiled.install({:rep_a, "2.0.0"}, opts ++ [replace_existing_code: :yes])

      assert Fixture.requests() == []
    end

    test "a protected app is replace_protected", %{opts: opts} do
      assert {:error, {:replace_protected, :logger, :elixir}} =
               Precompiled.install(:logger, opts ++ [replace_existing_code: :yes])
    end

    # Review Focus 2: an evaluator whose group leader belongs to the app.
    test "the caller's own app is replace_protected :caller", %{opts: opts, a: a} do
      master = :application_controller.get_master(:rep_a)
      proxy = spawn(fn -> receive(do: (:stop -> :ok)) end)
      Process.group_leader(proxy, master)
      test = self()

      spawn(fn ->
        Process.group_leader(self(), proxy)
        result = Precompiled.install(:rep_a, opts ++ [replace_existing_code: :yes])
        send(test, {:result, result})
      end)

      assert_receive {:result, {:error, {:replace_protected, :rep_a, :caller}}}, 10_000
      send(proxy, :stop)
      assert Fixture.requests() == []
      assert Loader.replacement(:rep_a) == nil
      assert from_firmware?(a)
      assert started?(:rep_a)
    end

    test "the report document lists replacements", %{opts: opts} do
      assert {:ok, [_]} = Precompiled.install(:rep_a, opts ++ [replace_existing_code: :yes])
      assert {:ok, doc} = Outcome.read(opts[:dir])

      assert doc["replacements"] == [
               %{
                 "app" => "rep_a",
                 "version" => "1.0.0",
                 "mode" => "yes",
                 "verdict" => "replace",
                 "classes" => %{"stripped" => 2}
               }
             ]
    end

    test "dry run reports role replacement and installs nothing", %{
      opts: opts,
      a: a,
      tmp_dir: dir
    } do
      report = Path.join(dir, "report.json")
      call = opts ++ [replace_existing_code: :stripped_only, dry_run: true, report: report]

      assert {:ok, %Precompiled.Plan{installs: [%{app: :rep_a, role: :replacement}]}} =
               Precompiled.install(:rep_a, call)

      assert Loader.replacement(:rep_a) == nil
      assert from_firmware?(a)

      assert [%{"app" => "rep_a", "role" => "replacement", "verdict" => "replace"}] =
               File.read!(report) |> :json.decode() |> get_in(["plan", "installs"])
    end

    test "a later reboot-equivalent leaves the store entry as cache: the second replace is from_cache?",
         %{opts: opts, a: a} do
      call = opts ++ [replace_existing_code: :stripped_only]
      assert {:ok, [%{from_cache?: false}]} = Precompiled.install(:rep_a, call)
      assert :ok = Precompiled.uninstall(:rep_a, store(opts))
      assert from_firmware?(a)

      assert {:ok, [%{role: :replacement, from_cache?: true}]} = Precompiled.install(:rep_a, call)
      assert from_store?(a, opts)
    end

    # Review Focus 5.
    test "asked twice: the second call is {:ok, []}; uninstall restores; list shows the state",
         %{opts: opts, a: a} do
      call = opts ++ [replace_existing_code: :stripped_only]
      assert {:ok, [%{role: :replacement}]} = Precompiled.install(:rep_a, call)
      assert {:ok, []} = Precompiled.install(:rep_a, call)
      assert from_store?(a, opts)

      out =
        capture_io(fn ->
          assert [%{app: :rep_a, role: :replacement, loaded?: true}] =
                   Precompiled.list(loud(store(opts)))
        end)

      assert out =~ ~r/rep_a 1\.0\.0 +OK +.*replaced \(stripped_only\)/

      assert :ok = Precompiled.uninstall(:rep_a, store(opts))
      assert from_firmware?(a)
      assert started?(:rep_a)
      assert Loader.replacement(:rep_a) == nil

      out =
        capture_io(fn ->
          assert [%{app: :rep_a, loaded?: false}] = Precompiled.list(loud(store(opts)))
        end)

      assert out =~ "cached"
      refute out =~ "replaced"

      # Nothing to do the second time; only remove: true lets go of the entry.
      assert :ok = Precompiled.uninstall(:rep_a, store(opts))
      assert from_firmware?(a)
      assert started?(:rep_a)
      assert :ok = Precompiled.uninstall(:rep_a, store(opts) ++ [remove: true])
      assert {:error, {:not_installed, :rep_a}} = Precompiled.uninstall(:rep_a, store(opts))
      assert from_firmware?(a)
    end

    test "uninstall with remove: true restores, then the app is not installed", %{
      opts: opts,
      a: a
    } do
      assert {:ok, [_]} = Precompiled.install(:rep_a, opts ++ [replace_existing_code: :yes])
      assert :ok = Precompiled.uninstall(:rep_a, store(opts) ++ [remove: true])
      assert from_firmware?(a)
      assert {:error, {:not_installed, :rep_a}} = Precompiled.uninstall(:rep_a, store(opts))
    end

    test "uninstall restores a replaced app that a store install needs, without cascade:",
         %{opts: opts, a: a} = ctx do
      user =
        publish_app(ctx.fixture, Path.join(ctx.tmp_dir, "rep_user"), :rep_user, "1.0.0",
          deps: [rep_a: a.build]
        )

      on_exit(fn -> drop(:rep_user, ctx.tmp_dir) end)
      publish(ctx.fixture, [{:rep_a, a.build}, {:rep_user, user}])
      assert {:ok, [_]} = Precompiled.install(:rep_a, opts ++ [replace_existing_code: :yes])
      assert {:ok, [%{app: :rep_user}]} = Precompiled.install(:rep_user, opts)

      assert :ok = Precompiled.uninstall(:rep_a, store(opts))
      assert from_firmware?(a)
      assert started?(:rep_a)
      assert started?(:rep_user)
    end

    test "uninstall of a replaced app in use refuses without force: and restores with it", %{
      opts: opts,
      a: a
    } do
      assert {:ok, [_]} = Precompiled.install(:rep_a, opts ++ [replace_existing_code: :yes])
      mod = a.mod
      pid = spawn(fn -> mod.loop() end)
      wait_in(pid, {mod, :loop, 0})

      out =
        capture_io(fn ->
          assert {:error, {:in_use, ^mod, [^pid]}} =
                   Precompiled.uninstall(:rep_a, loud(store(opts)))
        end)

      assert out =~ "in use by other processes, unchanged; retry with force: true"
      assert Loader.replacement(:rep_a) != nil
      assert from_store?(a, opts)
      assert started?(:rep_a)

      assert :ok = Precompiled.uninstall(:rep_a, store(opts) ++ [force: true])
      refute Process.alive?(pid)
      assert from_firmware?(a)
      assert started?(:rep_a)
    end

    test "an uninstall whose restore fails is restore_failed and says reboot", %{
      opts: opts,
      a: a
    } do
      assert {:ok, [_]} = Precompiled.install(:rep_a, opts ++ [replace_existing_code: :yes])
      File.rm!(Path.join([a.pair.firmware, "ebin", "#{a.mod}.beam"]))
      mod = a.mod

      out =
        capture_io(fn ->
          assert {:error, {:restore_failed, :rep_a, {:firmware_read, ^mod, :enoent}}} =
                   Precompiled.uninstall(:rep_a, loud(store(opts)))
        end)

      assert out =~ "rep_a: restore failed ({:firmware_read, #{inspect(mod)}, :enoent})"
      assert out =~ "reboot to restore the firmware code"
    end
  end

  describe "verdicts" do
    test ":missing_docs on a firmware copy that has Docs keeps it without asking the source",
         ctx do
      firmware_app(ctx, :rep_a, firmware: :keep_docs)
      opts = present(ctx.opts, rep_a: "1.0.0")

      out =
        capture_io(fn ->
          assert {:ok, []} =
                   Precompiled.install(
                     :rep_a,
                     loud(opts) ++ [replace_existing_code: :missing_docs]
                   )
        end)

      assert Fixture.requests() == []
      assert files_requested() == []
      assert Loader.replacement(:rep_a) == nil
      assert {:ok, doc} = Outcome.read(opts[:dir])
      assert doc["lines"] == []
      assert [%{"app" => "rep_a", "verdict" => "keep", "classes" => %{}}] = doc["replacements"]

      assert {:ok, %Precompiled.Plan{installs: [], present: [{:rep_a, "1.0.0"}]}} =
               Precompiled.install(
                 :rep_a,
                 opts ++ [replace_existing_code: :missing_docs, dry_run: true]
               )

      assert Fixture.requests() == []
      assert out =~ ~r/rep_a 1\.0\.0 +KEEP  firmware copy already has what the build has/
    end

    test "a :differs module under :stripped_only is code_differs; :yes replaces it", ctx do
      a = firmware_app(ctx, :rep_a, firmware: :extra_export)
      publish(ctx.fixture, [{:rep_a, a.build}])
      opts = present(ctx.opts, rep_a: "1.0.0")
      mod = a.mod

      assert {:error, {:code_differs, :rep_a, ^mod}} =
               Precompiled.install(:rep_a, opts ++ [replace_existing_code: :stripped_only])

      assert Loader.replacement(:rep_a) == nil
      assert from_firmware?(a)
      assert {:ok, doc} = Outcome.read(opts[:dir])
      assert [%{"app" => "rep_a", "verdict" => "refused"}] = doc["replacements"]

      out =
        capture_io(fn ->
          assert {:ok, [%{role: :replacement}]} =
                   Precompiled.install(:rep_a, loud(opts) ++ [replace_existing_code: :yes])
        end)

      assert from_store?(a, opts)
      assert out =~ ~r/REPLACED  yes: /

      assert out =~
               "WARN  code changed: funs of the old code held elsewhere may fail"
    end

    test ":yes drops a firmware-only module and names it", ctx do
      fw_only = Module.concat(["FwOnly#{System.unique_integer([:positive])}"])
      only = "defmodule #{inspect(fw_only)} do\n def x, do: 1\nend"
      a = firmware_app(ctx, :rep_a, firmware: :full, firmware_only: only)
      publish(ctx.fixture, [{:rep_a, a.build}])
      opts = present(ctx.opts, rep_a: "1.0.0")

      out =
        capture_io(fn ->
          assert {:ok, [%{role: :replacement}]} =
                   Precompiled.install(:rep_a, loud(opts) ++ [replace_existing_code: :yes])
        end)

      assert out =~ ~r/REPLACED  yes: same 2, differs 1; dropped #{inspect(fw_only)}$/m
      assert :code.is_loaded(fw_only) == false
    end

    test "a firmware-only module is code_differs before any download", ctx do
      only = "defmodule FwOnly#{System.unique_integer([:positive])} do\n def x, do: 1\nend"
      a = firmware_app(ctx, :rep_a, firmware: :full, firmware_only: only)
      publish(ctx.fixture, [{:rep_a, a.build}])
      opts = present(ctx.opts, rep_a: "1.0.0")

      assert {:error, {:code_differs, :rep_a, _}} =
               Precompiled.install(:rep_a, opts ++ [replace_existing_code: :stripped_only])

      # Only the .app the plan reads, no beam.
      app_sha = Enum.find(a.build["ebin"], &String.ends_with?(&1["path"], ".app"))["sha256"]
      assert files_requested() == [app_sha]
      assert from_firmware?(a)
      assert {:ok, doc} = Outcome.read(opts[:dir])
      assert doc["lines"] == []
      assert [%{"app" => "rep_a", "verdict" => "refused"}] = doc["replacements"]
    end

    test "a keep after download records no line; a co-requested install does", ctx do
      k = firmware_app(ctx, :rep_k, firmware: :full)
      new = new_build(ctx, :rep_new)
      publish(ctx.fixture, [{:rep_k, k.build}, {:rep_new, new}])
      opts = present(ctx.opts, rep_k: "1.0.0")

      assert {:ok, [%{app: :rep_new}]} =
               Precompiled.install(
                 [:rep_k, :rep_new],
                 opts ++ [replace_existing_code: :stripped_only]
               )

      assert {:ok, doc} = Outcome.read(opts[:dir])
      assert [%{"name" => "rep_new", "status" => "hit"}] = doc["lines"]
      refute Enum.any?(doc["lock"], &(&1["name"] == "rep_k"))

      assert [%{"app" => "rep_k", "verdict" => "keep", "classes" => %{"same" => 2}}] =
               doc["replacements"]
    end

    test "a refusal after download blames no co-requested install", ctx do
      a = firmware_app(ctx, :rep_a, firmware: :extra_export)
      new = new_build(ctx, :rep_new)
      publish(ctx.fixture, [{:rep_a, a.build}, {:rep_new, new}])
      opts = present(ctx.opts, rep_a: "1.0.0")

      assert {:error, {:code_differs, :rep_a, _}} =
               Precompiled.install(
                 [:rep_a, :rep_new],
                 opts ++ [replace_existing_code: :stripped_only]
               )

      refute loaded?(:rep_new)
      assert {:ok, doc} = Outcome.read(opts[:dir])
      assert doc["lines"] == []
      assert [%{"app" => "rep_a", "verdict" => "refused"}] = doc["replacements"]
    end

    test "an in-use refusal records no line and blames no co-requested install", ctx do
      a = firmware_app(ctx, :rep_a)
      new = new_build(ctx, :rep_new)
      publish(ctx.fixture, [{:rep_a, a.build}, {:rep_new, new}])
      opts = present(ctx.opts, rep_a: "1.0.0")
      mod = a.mod
      pid = spawn(fn -> mod.loop() end)
      wait_in(pid, {mod, :loop, 0})

      assert {:error, {:in_use, ^mod, [^pid]}} =
               Precompiled.install([:rep_new, :rep_a], opts ++ [replace_existing_code: :yes])

      send(pid, :stop)
      refute loaded?(:rep_new)
      assert from_firmware?(a)
      assert {:ok, doc} = Outcome.read(opts[:dir])
      assert doc["lines"] == []

      assert [%{"app" => "rep_a", "verdict" => "refused", "classes" => %{"stripped" => 2}}] =
               doc["replacements"]
    end

    test "a firmware module with no file refuses before the swap: no line, verdict refused",
         ctx do
      a = firmware_app(ctx, :rep_a)
      publish(ctx.fixture, [{:rep_a, a.build}])
      opts = present(ctx.opts, rep_a: "1.0.0")
      mod = a.mod
      File.rm!(Path.join([a.pair.firmware, "ebin", "#{mod}.beam"]))

      assert {:error, {:replace_failed, :rep_a, {:no_firmware_file, ^mod}}} =
               Precompiled.install(:rep_a, opts ++ [replace_existing_code: :yes])

      assert {:ok, doc} = Outcome.read(opts[:dir])
      assert doc["lines"] == []
      assert [%{"app" => "rep_a", "verdict" => "refused"}] = doc["replacements"]
    end

    test "a swap that fails blames only its app; the others read not installed", ctx do
      a = firmware_app(ctx, :rep_a)
      new = new_build(ctx, :rep_new)
      publish(ctx.fixture, [{:rep_a, a.build}, {:rep_new, new}])
      opts = present(ctx.opts, rep_a: "1.0.0")
      once = Path.join(ctx.tmp_dir, "fail-once")
      File.write!(once, "")
      Application.put_env(:rep_a, :fail_start, {:once, once})

      assert {:error, {:replace_failed, :rep_a, {:start_failed, :rep_a, _}}} =
               Precompiled.install([:rep_new, :rep_a], opts ++ [replace_existing_code: :yes])

      assert from_firmware?(a)
      assert started?(:rep_a)
      refute loaded?(:rep_new)
      assert {:ok, doc} = Outcome.read(opts[:dir])

      assert [
               %{"name" => "rep_a", "status" => "fail", "reason_code" => "install_failed"},
               %{
                 "name" => "rep_new",
                 "status" => "fail",
                 "detail" => "not installed: rep_a failed"
               }
             ] = Enum.sort_by(doc["lines"], & &1["name"])

      assert [%{"app" => "rep_a", "verdict" => "failed"}] = doc["replacements"]
    end

    test "a dry run report names each selected app's verdict", ctx do
      a = firmware_app(ctx, :rep_a)
      k = firmware_app(ctx, :rep_k, firmware: :keep_docs)
      publish(ctx.fixture, [{:rep_a, a.build}, {:rep_k, k.build}])
      opts = present(ctx.opts, rep_a: "1.0.0", rep_k: "1.0.0")
      report = Path.join(ctx.tmp_dir, "report.json")

      assert {:ok, %Precompiled.Plan{installs: [%{app: :rep_a}]}} =
               Precompiled.install(
                 [:rep_a, :rep_k],
                 opts ++ [replace_existing_code: :missing_docs, dry_run: true, report: report]
               )

      plan = File.read!(report) |> :json.decode() |> Map.fetch!("plan")

      assert plan["replacements"] == [
               %{
                 "app" => "rep_a",
                 "version" => "1.0.0",
                 "mode" => "missing_docs",
                 "verdict" => "replace"
               },
               %{
                 "app" => "rep_k",
                 "version" => "1.0.0",
                 "mode" => "missing_docs",
                 "verdict" => "keep"
               }
             ]

      # Every request kept: the report is still written, the source not asked.
      Fixture.clear_requests()

      assert {:ok, %Precompiled.Plan{installs: []}} =
               Precompiled.install(
                 :rep_k,
                 opts ++ [replace_existing_code: :missing_docs, dry_run: true, report: report]
               )

      assert Fixture.requests() == []

      assert [%{"app" => "rep_k", "verdict" => "keep"}] =
               File.read!(report) |> :json.decode() |> get_in(["plan", "replacements"])
    end

    # Review Focus 3.
    test "a call mixing replacements, a keep and a failing new install restores every replacement, newest first",
         ctx do
      a = firmware_app(ctx, :rep_a)
      b = firmware_app(ctx, :rep_b)
      k = firmware_app(ctx, :rep_k, firmware: :full)
      boom = boom_build(ctx, :rep_boom, nil)

      publish(ctx.fixture, [
        {:rep_a, a.build},
        {:rep_b, b.build},
        {:rep_k, k.build},
        {:rep_boom, boom}
      ])

      opts = present(ctx.opts, rep_a: "1.0.0", rep_b: "1.0.0", rep_k: "1.0.0")
      for app <- [:rep_a, :rep_b], do: Application.put_env(app, :notify, self())

      out =
        capture_io(fn ->
          assert {:error, {:start_failed, :rep_boom, _}} =
                   Precompiled.install(
                     [:rep_a, :rep_b, :rep_k, :rep_boom],
                     loud(opts) ++ [replace_existing_code: :stripped_only]
                   )
        end)

      assert out =~ ~r/rep_k 1\.0\.0 +KEEP  firmware copy already has what the build has/
      assert out =~ ~r/rep_a 1\.0\.0 +REPLACED/
      assert out =~ ~r/rep_b 1\.0\.0 +REPLACED/

      # Replaced in plan order, restored in reverse.
      starts =
        for _ <- 1..4 do
          assert_receive {:started, app, at}
          {at, app}
        end

      assert starts |> Enum.sort() |> Enum.map(&elem(&1, 1)) == [:rep_a, :rep_b, :rep_b, :rep_a]
      refute_receive {:started, _, _}

      for {app, r} <- [rep_a: a, rep_b: b] do
        assert Loader.replacement(app) == nil
        assert from_firmware?(r)
        assert started?(app)
      end

      assert from_firmware?(k)
      refute loaded?(:rep_boom)
      refute Loader.activated?(:rep_boom)

      # Restored with the rest: not replaced.
      assert {:ok, doc} = Outcome.read(opts[:dir])

      assert [
               %{"app" => "rep_a", "verdict" => "failed"},
               %{"app" => "rep_b", "verdict" => "failed"},
               %{"app" => "rep_k", "verdict" => "keep"}
             ] = doc["replacements"]
    end

    test "a replacement whose rollback restore fails returns the call's error and says reboot",
         ctx do
      a = firmware_app(ctx, :rep_a)
      gone = Path.join([a.pair.firmware, "ebin", "#{a.mod}.beam"])
      boom = boom_build(ctx, :rep_boom, gone)
      publish(ctx.fixture, [{:rep_a, a.build}, {:rep_boom, boom}])
      opts = present(ctx.opts, rep_a: "1.0.0")

      out =
        capture_io(fn ->
          assert {:error, {:start_failed, :rep_boom, _}} =
                   Precompiled.install(
                     [:rep_a, :rep_boom],
                     loud(opts) ++ [replace_existing_code: :stripped_only]
                   )
        end)

      assert out =~ "rep_a: restore failed ({:firmware_read, #{inspect(a.mod)}, :enoent})"
      assert out =~ "reboot to restore the firmware code"
      refute loaded?(:rep_boom)
    end

    test "a replace whose own restore fails is restore_failed and says reboot once", ctx do
      a = firmware_app(ctx, :rep_a)
      publish(ctx.fixture, [{:rep_a, a.build}])
      opts = present(ctx.opts, rep_a: "1.0.0")

      Application.put_env(
        :rep_a,
        :fail_start,
        Path.join([a.pair.firmware, "ebin", "#{a.mod}.beam"])
      )

      mod = a.mod

      out =
        capture_io(fn ->
          assert {:error, {:restore_failed, :rep_a, {:firmware_read, ^mod, :enoent}}} =
                   Precompiled.install(
                     :rep_a,
                     loud(opts) ++ [replace_existing_code: :stripped_only]
                   )
        end)

      lines = for l <- String.split(out, "\n"), l =~ "reboot to restore the firmware code", do: l
      assert [line] = lines
      assert line =~ "rep_a: restore failed ({:firmware_read, #{inspect(mod)}, :enoent})"

      assert {:ok, doc} = Outcome.read(opts[:dir])

      assert [%{"name" => "rep_a", "status" => "fail", "reason_code" => "install_failed"}] =
               doc["lines"]

      assert [%{"app" => "rep_a", "verdict" => "failed"}] = doc["replacements"]
    end
  end

  # A new app whose start fails; with `gone`, it removes that file first.
  defp boom_build(%{tmp_dir: dir, fixture: f}, app, gone) do
    mod = Module.concat(["Boom#{System.unique_integer([:positive])}"])
    rm = if gone, do: "File.rm!(#{inspect(gone)})", else: ":ok"

    source = """
    defmodule #{inspect(mod)} do
      use Application
      def start(_type, _args) do
        #{rm}
        {:error, :boom}
      end
    end
    """

    on_exit(fn -> drop(app, dir) end)

    publish_app(f, Path.join(dir, Atom.to_string(app)), app, "1.0.0",
      source: source,
      mod: {mod, []}
    )
  end

  describe "mix_install/2" do
    setup ctx do
      a = firmware_app(ctx, :rep_a)
      publish(ctx.fixture, [{:rep_a, a.build}])
      %{a: a, opts: present(ctx.opts, rep_a: "1.0.0")}
    end

    test "a firmware dep under the config is replaced, not skipped", %{opts: opts, a: a} do
      put_device_env(replace_existing_code: :stripped_only)
      assert :ok = Precompiled.mix_install([:rep_a], opts)
      assert Loader.replacement(:rep_a) != nil
      assert from_store?(a, opts)
      assert started?(:rep_a)
    end

    test "under the config a protected firmware dep stays skipped", %{opts: opts, a: a} do
      put_device_env(replace_existing_code: :stripped_only)
      vsn = &to_string(Application.spec(&1, :vsn))
      opts = present(opts, logger: vsn.(:logger), precompiled: vsn.(:precompiled))

      assert :ok = Precompiled.mix_install([:logger, :precompiled, :rep_a], opts)
      assert from_store?(a, opts)
      assert Loader.replacement(:logger) == nil
      assert Loader.replacement(:precompiled) == nil

      # install/2 still refuses it.
      assert {:error, {:replace_protected, :logger, :elixir}} =
               Precompiled.install(:logger, opts)
    end

    test "without the option the firmware dep is skipped as before", %{opts: opts, a: a} do
      assert :ok = Precompiled.mix_install([:rep_a], opts)
      assert Loader.replacement(:rep_a) == nil
      assert from_firmware?(a)
    end

    test "the call option overrides the config", %{opts: opts} do
      put_device_env(replace_existing_code: :yes)
      assert :ok = Precompiled.mix_install([:rep_a], opts ++ [replace_existing_code: :no])
      assert Loader.replacement(:rep_a) == nil

      assert :ok = Precompiled.mix_install([:rep_a], opts)
      assert Loader.replacement(:rep_a) != nil
    end

    test "a bad value is refused", %{opts: opts} do
      assert_raise Precompiled.InstallError, fn ->
        Precompiled.mix_install([:rep_a], opts ++ [replace_existing_code: :never])
      end
    end

    test "an in-use firmware app is refused with in_use, even with force:", %{opts: opts, a: a} do
      mod = a.mod
      pid = spawn(fn -> mod.loop() end)
      wait_in(pid, {mod, :loop, 0})

      error =
        assert_raise Precompiled.InstallError, fn ->
          Precompiled.mix_install([:rep_a], opts ++ [replace_existing_code: :yes, force: true])
        end

      assert error.reason == {:in_use, mod, [pid]}
      assert Loader.replacement(:rep_a) == nil
      assert from_firmware?(a)
      assert started?(:rep_a)
      send(pid, :stop)
    end

    test "a notebook evaluator inside the app gets replace_protected :caller", %{
      opts: opts,
      a: a
    } do
      master = :application_controller.get_master(:rep_a)
      proxy = spawn(fn -> receive(do: (:stop -> :ok)) end)
      Process.group_leader(proxy, master)
      test = self()

      spawn(fn ->
        Process.group_leader(self(), proxy)

        result =
          try do
            Precompiled.mix_install([:rep_a], opts ++ [replace_existing_code: :yes])
          rescue
            e in Precompiled.InstallError -> {:error, e.reason}
          end

        send(test, {:result, result})
      end)

      assert_receive {:result, {:error, {:replace_protected, :rep_a, :caller}}}, 10_000
      send(proxy, :stop)
      assert Loader.replacement(:rep_a) == nil
      assert from_firmware?(a)
    end
  end

  describe "mix_install/2 and the run state" do
    test "a replaced dep loaded but not started stays not started", ctx do
      a = firmware_app(ctx, :rep_a, start: false)
      new = new_build(ctx, :rep_new)
      publish(ctx.fixture, [{:rep_a, a.build}, {:rep_new, new}])
      opts = present(ctx.opts, rep_a: "1.0.0") ++ [replace_existing_code: :yes]

      # runtime: false makes the call load only, and start the rest after.
      assert :ok = Precompiled.mix_install([:rep_a, {:rep_new, runtime: false}], opts)
      assert Loader.replacement(:rep_a) != nil
      assert from_store?(a, opts)
      assert loaded?(:rep_a)
      refute started?(:rep_a)
      refute started?(:rep_new)
    end
  end

  # A plain new app.
  defp new_build(%{tmp_dir: dir, fixture: f}, app) do
    mod = Module.concat(["New#{System.unique_integer([:positive])}"])
    on_exit(fn -> drop(app, dir) end)
    source = "defmodule #{inspect(mod)} do\n  def hello, do: :hello\nend\n"
    publish_app(f, Path.join(dir, Atom.to_string(app)), app, "1.0.0", source: source)
  end

  defp wait_in(pid, mfa, tries \\ 100) do
    case Process.info(pid, :current_function) do
      {:current_function, ^mfa} ->
        :ok

      _ when tries > 0 ->
        Process.sleep(5)
        wait_in(pid, mfa, tries - 1)
    end
  end
end
