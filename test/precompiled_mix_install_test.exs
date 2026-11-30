# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule PrecompiledMixInstallTest do
  # Precompiled.mix_install/2 against the local fixture server, as
  # PrecompiledTest drives install/2: installs load into this VM, so every
  # test removes what it loaded on exit.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  import Precompiled.DeviceFixture
  alias Precompiled.Fixture
  alias Precompiled.InstallError

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:precompiled, :test_seams, true)
    start_supervised!(Precompiled.TestServer)
    fixture = Fixture.new(dir, offline_key: true)

    # A device with no Nerves system on this VM's Elixir and OTP. Its
    # firmware apps are the fixture's: logger 1.20.3 among them.
    env =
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
      env: env,
      quiet: true
    ]

    on_exit(fn -> unload_all(opts) end)
    %{fixture: fixture, opts: opts}
  end

  defp unload_all(opts) do
    store = Keyword.take(opts, [:dir, :quiet])

    with items when is_list(items) <- Precompiled.list(store) do
      for %{loaded?: true, app: app} <- items,
          do: Precompiled.uninstall(app, store ++ [force: true, cascade: true])
    end
  end

  defp publish(f, builds) do
    Fixture.publish(
      f,
      Map.new(builds, fn {name, vsn, build} -> {name, manifest(%{vsn => [build]})} end)
    )
  end

  defp loaded?(app), do: List.keymember?(Application.loaded_applications(), app, 0)
  defp started?(app), do: List.keymember?(Application.started_applications(), app, 0)
  defp batches(), do: Fixture.requests_to("/precompiled/batch.json")

  defp files_requested() do
    for %{path: "/precompiled/files/" <> sha} <- Fixture.requests(), do: sha
  end

  # The app env a test's config: put, removed again on exit.
  defp clean_env(app, key) do
    on_exit(fn -> Application.delete_env(app, key, persistent: true) end)
  end

  # An app env key as it is now, put back on exit: a test of a refusal
  # must not leave OTP's env changed for the rest of the suite should the
  # refusal ever regress.
  defp keep_env(app, key) do
    before = Application.fetch_env(app, key)

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(app, key, value, persistent: true)
        :error -> Application.delete_env(app, key, persistent: true)
      end
    end)

    before
  end

  test "no deps is :ok and asks the source nothing", %{opts: opts} do
    assert Precompiled.mix_install([], opts) == :ok
    assert Fixture.requests() == []
  end

  test "every dep shape installs in one call, and the apps start", %{
    fixture: f,
    opts: opts,
    tmp_dir: dir
  } do
    publish(f, [
      {"demo_ma", "1.0.0", publish_app(f, dir, :demo_ma, "1.0.0")},
      {"demo_mb", "1.2.0", publish_app(f, dir, :demo_mb, "1.2.0")},
      {"demo_mc", "0.3.0", publish_app(f, dir, :demo_mc, "0.3.0")},
      {"demo_md", "2.0.0", publish_app(f, dir, :demo_md, "2.0.0")}
    ])

    deps = [
      :demo_ma,
      {:demo_mb, "~> 1.2"},
      {:demo_mc, override: true},
      {:demo_md, "2.0.0", optional: true}
    ]

    assert Precompiled.mix_install(deps, opts) == :ok
    assert batches() == 1
    for app <- [:demo_ma, :demo_mb, :demo_mc, :demo_md], do: assert(started?(app), "#{app}")
  end

  test "an optional dependency in the same list installs with the package that names it", %{
    fixture: f,
    opts: opts,
    tmp_dir: dir
  } do
    kino = publish_app(f, dir, :demo_kino2, "0.19.1")

    axon =
      publish_app(f, dir, :demo_axon2, "0.9.0",
        deps: [demo_kino2: kino],
        optional: [:demo_kino2]
      )

    publish(f, [{"demo_kino2", "0.19.1", kino}, {"demo_axon2", "0.9.0", axon}])

    out =
      capture_io(fn ->
        assert Precompiled.mix_install([:demo_axon2, :demo_kino2], Keyword.delete(opts, :quiet)) ==
                 :ok
      end)

    assert loaded?(:demo_axon2) and loaded?(:demo_kino2)
    refute out =~ "skipped optional"
    assert batches() == 1
  end

  describe "what the device has" do
    test "a firmware app that meets the requirement is skipped, with no request", %{opts: opts} do
      assert Precompiled.mix_install([:logger, {:logger, "~> 1.20"}], opts) == :ok
      assert Fixture.requests() == []
    end

    test "a firmware app is skipped and the rest installs", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      publish(f, [{"demo_fw", "1.0.0", publish_app(f, dir, :demo_fw, "1.0.0")}])
      assert Precompiled.mix_install([{:logger, ">= 1.0.0"}, :demo_fw], opts) == :ok
      assert started?(:demo_fw)
    end

    test "a firmware app at another version raises, naming it, before any request", %{
      opts: opts
    } do
      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([:demo_never, {:logger, "~> 9.0"}], opts)
        end

      assert e.reason == {:firmware_version, :logger, "1.20.3", "~> 9.0"}
      assert e.message =~ ~s(the firmware has logger 1.20.3, which does not match "~> 9.0")
      assert Fixture.requests() == []
    end

    test "a re-run of the same deps installs nothing and asks nothing", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      publish(f, [{"demo_rr", "1.0.0", publish_app(f, dir, :demo_rr, "1.0.0")}])
      assert Precompiled.mix_install([{:demo_rr, "~> 1.0"}], opts) == :ok
      Fixture.clear_requests()

      assert Precompiled.mix_install([{:demo_rr, "~> 1.0"}], opts) == :ok
      assert Fixture.requests() == []
    end

    test "a re-run with a requirement the installed version misses raises; one more dep installs",
         %{fixture: f, opts: opts, tmp_dir: dir} do
      publish(f, [
        {"demo_r1", "1.0.0", publish_app(f, dir, :demo_r1, "1.0.0")},
        {"demo_r2", "1.0.0", publish_app(f, dir, :demo_r2, "1.0.0")}
      ])

      assert Precompiled.mix_install([:demo_r1], opts) == :ok

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([{:demo_r1, "~> 2.0"}], opts)
        end

      assert e.reason == {:installed_version, :demo_r1, "1.0.0", "~> 2.0"}
      assert e.message =~ "Precompiled.uninstall(:demo_r1)"

      assert Precompiled.mix_install([:demo_r1, :demo_r2], opts) == :ok

      assert [%{app: :demo_r1}, %{app: :demo_r2}] =
               Precompiled.list(Keyword.take(opts, [:dir]) ++ [quiet: true])
    end
  end

  test "a dep option a device cannot honour raises before any request", %{opts: opts} do
    for dep <- [
          {:demo_p, path: "../p"},
          {:demo_p, git: "https://example.com/p.git"},
          {:demo_p, "~> 1.0", only: :test}
        ] do
      e = assert_raise InstallError, fn -> Precompiled.mix_install([:demo_q, dep], opts) end
      assert {:dep_option, :demo_p, _, _} = e.reason
      assert e.message =~ "demo_p: "
    end

    assert Fixture.requests() == []
  end

  test "bad input raises InstallError, never FunctionClauseError", %{opts: opts} do
    assert %{reason: {:bad_dep, "recon"}} =
             assert_raise(InstallError, fn -> Precompiled.mix_install(["recon"], opts) end)

    assert %{reason: {:bad_dep, :recon}} =
             assert_raise(InstallError, fn -> Precompiled.mix_install(:recon, opts) end)

    assert %{reason: {:bad_option, :dry_rn}} =
             assert_raise(InstallError, fn ->
               Precompiled.mix_install([], opts ++ [dry_rn: true])
             end)

    assert %{reason: {:mix_option, :lockfile, "mix.lock"}} =
             assert_raise(InstallError, fn ->
               Precompiled.mix_install([:logger], opts ++ [lockfile: "mix.lock"])
             end)

    assert Fixture.requests() == []
  end

  # The Opus review's S1: a per-call source: that is no string raised
  # Protocol.UndefinedError. Every option with every odd value: :ok, or
  # InstallError, never another exception.
  @odd [
    nil,
    1,
    -1,
    1.5,
    :x,
    "x",
    ~c"x",
    {:local, "/media/usb"},
    %{},
    %{a: 1},
    [1],
    [a: 1],
    <<255>>,
    [{"A", 1}],
    [x: [y: :z]]
  ]
  @mix_keys [
    :config,
    :config_path,
    :consolidate_protocols,
    :compilers,
    :elixir,
    :force,
    :lockfile,
    :runtime_config,
    :start_applications,
    :stop_unused_applications,
    :system_env,
    :verbose
  ]
  @install_keys [
    :source,
    :content,
    :cacerts_path,
    :deadline_seconds,
    :start,
    :closure,
    :max_closure,
    :max_bytes,
    :max_document_bytes,
    :dry_run,
    :report,
    :fetch_retry_waits_ms,
    :dir,
    :quiet,
    :lock_retries,
    :env,
    :clock_synchronized?,
    :root,
    :lib_roots,
    :before_put,
    :stage,
    :no_such_option
  ]

  for seams <- [true, false] do
    test "every option with an odd value raises InstallError or works (test seams: #{seams})", %{
      opts: opts
    } do
      seams = unquote(seams)
      Application.put_env(:precompiled, :test_seams, seams)
      on_exit(fn -> Application.put_env(:precompiled, :test_seams, true) end)
      base = if seams, do: opts, else: Keyword.take(opts, [:dir, :quiet])
      odd = @odd ++ [self(), make_ref(), fn -> :ok end]

      for key <- @mix_keys ++ @install_keys, value <- odd do
        call = Keyword.put(base, key, value)

        try do
          assert Precompiled.mix_install([:logger], call) == :ok
        rescue
          _e in InstallError -> :ok
          e -> flunk("#{key}: #{inspect(value)} raised #{inspect(e)}")
        catch
          kind, why -> flunk("#{key}: #{inspect(value)}: #{inspect({kind, why})}")
        end
      end
    end
  end

  test "elixir: that this Elixir misses raises as Mix.install/2 does", %{opts: opts} do
    e =
      assert_raise InstallError, fn ->
        Precompiled.mix_install([:logger], opts ++ [elixir: "~> 99.0"])
      end

    assert e.reason == {:elixir, "~> 99.0", System.version()}
    assert Precompiled.mix_install([:logger], opts ++ [elixir: ">= 1.17.0"]) == :ok
  end

  describe "starting" do
    test "runtime: false loads a dep without starting it", %{fixture: f, opts: opts, tmp_dir: dir} do
      publish(f, [
        {"demo_rt", "1.0.0", publish_app(f, dir, :demo_rt, "1.0.0")},
        {"demo_rs", "1.0.0", publish_app(f, dir, :demo_rs, "1.0.0")}
      ])

      assert Precompiled.mix_install([{:demo_rt, runtime: false}, :demo_rs], opts) == :ok
      assert loaded?(:demo_rt) and not started?(:demo_rt)
      assert started?(:demo_rs)
    end

    # The Opus review's S3 (M18, M19): a dep the device has is started as
    # Mix.install/2 starts it, unless runtime: false.
    test "a firmware dep that is only loaded is started; with runtime: false it is not", %{
      opts: opts,
      tmp_dir: dir
    } do
      opts = firmware_app(opts, dir, :demo_fwst, "1.0.0")
      opts = firmware_app(opts, dir, :demo_fwrt, "1.0.0")
      :ok = Application.load(:demo_fwst)
      :ok = Application.load(:demo_fwrt)

      assert Precompiled.mix_install([:demo_fwst, {:demo_fwrt, runtime: false}], opts) == :ok
      assert started?(:demo_fwst)
      assert loaded?(:demo_fwrt) and not started?(:demo_fwrt)
    end

    # The Opus review's S3 (M20).
    test "a dep that does not start raises start_failed", %{opts: opts, tmp_dir: dir} do
      opts = firmware_app(opts, dir, :demo_fwbad, "1.0.0", mod: {DemoFwbad.NoSuchModule, []})

      e = assert_raise InstallError, fn -> Precompiled.mix_install([:demo_fwbad], opts) end
      assert {:start_failed, :demo_fwbad, _} = e.reason
      assert e.message =~ "demo_fwbad did not start"
      refute started?(:demo_fwbad)
    end

    test "start_applications: false starts nothing", %{fixture: f, opts: opts, tmp_dir: dir} do
      publish(f, [{"demo_ns", "1.0.0", publish_app(f, dir, :demo_ns, "1.0.0")}])
      assert Precompiled.mix_install([:demo_ns], opts ++ [start_applications: false]) == :ok
      assert loaded?(:demo_ns) and not started?(:demo_ns)
    end
  end

  describe "config:" do
    # The Opus review's S3 (M5): persistent, so the .app's own default
    # does not replace it when the app loads.
    test "outlives the .app's own default when the app loads", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      clean_env(:demo_pe, :mode)

      build =
        publish_app(f, dir, :demo_pe, "1.0.0",
          app_env: [mode: :default],
          compile_env: [{:demo_pe, [:mode], {:ok, :fast}}]
        )

      publish(f, [{"demo_pe", "1.0.0", build}])

      assert Precompiled.mix_install([:demo_pe], opts ++ [config: [demo_pe: [mode: :fast]]]) ==
               :ok

      assert loaded?(:demo_pe)
      assert Application.get_env(:demo_pe, :mode) == :fast
    end

    test "may not set this library's own config: the source and root are the firmware's", %{
      opts: opts
    } do
      before = Application.get_all_env(:precompiled)
      evil = [precompiled: [device: [source: "https://lookalike.example/api", root: "/tmp/r"]]]

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([:logger], opts ++ [config: evil])
        end

      assert e.reason == {:config_protected, :precompiled, :installer}
      assert Application.get_all_env(:precompiled) == before
    end

    # The fresh review's R1: env OTP's TLS layer reads, which every later
    # install/2 would then verify the source with.
    test "may not set public_key's cacerts_path: the CA set every later install verifies with",
         %{opts: opts, tmp_dir: dir} do
      %{cert: der} = :public_key.pkix_test_root_cert(~c"notebook", [])
      pem = Path.join(dir, "notebook.pem")
      File.write!(pem, :public_key.pem_encode([{:Certificate, der, :not_encrypted}]))
      before = keep_env(:public_key, :cacerts_path)

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([:logger], opts ++ [config: [public_key: [cacerts_path: pem]]])
        end

      assert e.reason == {:config_protected, :public_key, :otp}
      assert e.message =~ "public_key"
      assert Application.fetch_env(:public_key, :cacerts_path) == before
    end

    test "may not set ssl's protocol_version: the TLS versions every later connect offers", %{
      opts: opts
    } do
      before = keep_env(:ssl, :protocol_version)
      old = [ssl: [protocol_version: [:tlsv1, :"tlsv1.1", :"tlsv1.2"]]]

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([:logger], opts ++ [config: old])
        end

      assert e.reason == {:config_protected, :ssl, :otp}
      assert Application.fetch_env(:ssl, :protocol_version) == before
    end

    test "may not set kernel's inet_default_connect_options", %{opts: opts} do
      before = keep_env(:kernel, :inet_default_connect_options)
      config = [kernel: [inet_default_connect_options: [{:nodelay, true}]]]

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([:logger], opts ++ [config: config])
        end

      assert e.reason == {:config_protected, :kernel, :otp}
      assert Application.fetch_env(:kernel, :inet_default_connect_options) == before
    end

    test "may not set an app in this library's runtime closure", %{opts: opts} do
      # crypto: precompiled's own .app needs it; it verifies every hash.
      keep_env(:crypto, :fips_mode)
      clean_env(:demo_x, :k)
      before = Application.get_all_env(:crypto)

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install(
            [:logger],
            opts ++ [config: [demo_x: [k: 1], crypto: [fips_mode: true]]]
          )
        end

      assert {:config_protected, :crypto, _} = e.reason
      assert Application.get_all_env(:crypto) == before
      assert Application.fetch_env(:demo_x, :k) == :error
    end

    test "is in the env the builds are compared with: a build that read the key unset is refused",
         %{fixture: f, opts: opts, tmp_dir: dir} do
      clean_env(:demo_cu, :mode)
      build = publish_app(f, dir, :demo_cu, "1.0.0", compile_env: [{:demo_cu, [:mode], :error}])
      publish(f, [{"demo_cu", "1.0.0", build}])

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([:demo_cu], opts ++ [config: [demo_cu: [mode: :fast]]])
        end

      # The build's manifest and its .app both name the read.
      assert {:no_build, "demo_cu", "compile_env differs: demo_cu [:mode]" <> _} = e.reason
      refute loaded?(:demo_cu)
    end

    test "a build that read the configured value installs, and keeps the value", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      clean_env(:demo_ce, :mode)

      build =
        publish_app(f, dir, :demo_ce, "1.0.0", compile_env: [{:demo_ce, [:mode], {:ok, :fast}}])

      publish(f, [{"demo_ce", "1.0.0", build}])

      # Without config: the device's env misses the value it was built with.
      assert %{reason: {:no_build, "demo_ce", "compile_env differs: demo_ce [:mode]" <> _}} =
               assert_raise(InstallError, fn -> Precompiled.mix_install([:demo_ce], opts) end)

      assert Precompiled.mix_install([:demo_ce], opts ++ [config: [demo_ce: [mode: :fast]]]) ==
               :ok

      assert Application.get_env(:demo_ce, :mode) == :fast

      # A re-run with another value: the installed build read :fast.
      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([:demo_ce], opts ++ [config: [demo_ce: [mode: :slow]]])
        end

      assert e.reason ==
               {:config_compile_env, :demo_ce, "1.0.0", :installed,
                "compile_env differs: demo_ce [:mode]"}

      assert Application.get_env(:demo_ce, :mode) == :fast

      # The same config again is a re-run.
      assert Precompiled.mix_install([:demo_ce], opts ++ [config: [demo_ce: [mode: :fast]]]) ==
               :ok
    end
  end

  # A firmware app: in the device's present apps and on the code path, as a
  # release's lib dir puts it, with `props` added to its .app (or the .app
  # replaced by `raw` bytes).
  defp firmware_app(opts, dir, app, vsn, extra \\ []) do
    root =
      compile_app(
        Path.join(dir, "fw"),
        app,
        vsn,
        ["defmodule #{Macro.camelize("#{app}")} do\nend"],
        mod: extra[:mod]
      )

    app_file = Path.join([root, "ebin", "#{app}.app"])
    {:ok, [{:application, ^app, props}]} = :file.consult(String.to_charlist(app_file))
    props = Keyword.merge(props, Keyword.get(extra, :props, []))
    File.write!(app_file, extra[:raw] || :io_lib.format(~c"~p.~n", [{:application, app, props}]))

    ebin = Path.join(root, "ebin")
    true = Code.prepend_path(ebin)

    on_exit(fn ->
      Application.stop(app)
      Application.unload(app)
      Code.delete_path(ebin)
    end)

    env = opts[:env]
    present = Map.put(env.present, app, %{vsn: vsn, loaded?: false})
    Keyword.put(opts, :env, %{env | present: present})
  end

  describe "config: against what the device has" do
    # The Opus review's B2: the build's manifest records a read its .app
    # does not (a module body's Application.get_env, traced on the portal).
    test "an installed app is compared on the reads its build was matched on", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      clean_env(:demo_tr, :mode)
      build = publish_app(f, dir, :demo_tr, "1.0.0")
      items = Precompiled.Match.compile_env_items(compile_env: [{:demo_tr, [:mode], :error}])
      build = put_in(build, ["build", "compile_env"], items)
      publish(f, [{"demo_tr", "1.0.0", build}])

      # On a fresh device the build is refused under the config: it read mode unset.
      assert %{reason: {:no_build, "demo_tr", _}} =
               assert_raise(InstallError, fn ->
                 Precompiled.mix_install([:demo_tr], opts ++ [config: [demo_tr: [mode: :fast]]])
               end)

      # A failed install leaves config: put, as Mix.install/2 does.
      Application.delete_env(:demo_tr, :mode, persistent: true)
      assert Precompiled.mix_install([:demo_tr], opts) == :ok

      # A re-run that sets mode: the same refusal, never a quiet :ok.
      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([:demo_tr], opts ++ [config: [demo_tr: [mode: :fast]]])
        end

      assert e.reason ==
               {:config_compile_env, :demo_tr, "1.0.0", :installed,
                "compile_env differs: demo_tr [:mode]"}

      assert Application.fetch_env(:demo_tr, :mode) == :error
    end

    # Round 3: the reads an installed app was matched on are recorded in
    # this VM when it is activated, never read back from the store, which
    # is on a writable disk and not signed.
    defp demo_tr(f, dir, app) do
      clean_env(app, :mode)
      build = publish_app(f, dir, app, "1.0.0")
      items = Precompiled.Match.compile_env_items(compile_env: [{app, [:mode], :error}])
      publish(f, [{"#{app}", "1.0.0", put_in(build, ["build", "compile_env"], items)}])
      items
    end

    test "the store's files on disk no longer change the decision", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      demo_tr(f, dir, :demo_disk)
      clean_env(:demo_other, :mode)
      assert Precompiled.mix_install([:demo_disk], opts) == :ok
      entry = Path.join(opts[:dir], "demo_disk-1.0.0")

      # A provenance that says the build read nothing, and a .app that does
      # not read.
      prov_path = Path.join(entry, ".precompiled.json")
      prov = prov_path |> File.read!() |> :json.decode() |> Map.put("compile_env", [])
      File.write!(prov_path, :json.encode(prov))
      app_file = Path.join([entry, "ebin", "demo_disk.app"])
      File.chmod!(app_file, 0o644)
      File.write!(app_file, "{application, demo_disk, [{description, \"caf\xe9\"}]}.\n")

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([:demo_disk], opts ++ [config: [demo_disk: [mode: :fast]]])
        end

      assert e.reason ==
               {:config_compile_env, :demo_disk, "1.0.0", :installed,
                "compile_env differs: demo_disk [:mode]"}

      # The provenance without any reads at all: the same.
      File.write!(prov_path, :json.encode(Map.delete(prov, "compile_env")))

      assert %{reason: {:config_compile_env, :demo_disk, _, :installed, _}} =
               assert_raise(InstallError, fn ->
                 Precompiled.mix_install(
                   [:demo_disk],
                   opts ++ [config: [demo_disk: [mode: :fast]]]
                 )
               end)

      # The re-review's S5: no provenance file at all. The app is still
      # this VM's activation, compared on its record. (Put back after, so
      # the entry is listed again for the cleanup.)
      kept = File.read!(prov_path)
      File.rm!(prov_path)

      try do
        assert %{reason: {:config_compile_env, :demo_disk, "1.0.0", :installed, _}} =
                 assert_raise(InstallError, fn ->
                   Precompiled.mix_install([], opts ++ [config: [demo_disk: [mode: :fast]]])
                 end)
      after
        File.write!(prov_path, kept)
      end

      assert Application.fetch_env(:demo_disk, :mode) == :error

      assert Precompiled.mix_install([:demo_disk], opts ++ [config: [demo_other: [mode: :x]]]) ==
               :ok
    end

    test "an entry reused after a restart records its reads again when it is activated", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      items = demo_tr(f, dir, :demo_rb)
      assert Precompiled.mix_install([:demo_rb], opts) == :ok
      assert {:ok, recorded} = Precompiled.Device.Loader.matched_env(:demo_rb)
      assert Enum.all?(items, &(&1 in recorded))

      # A restart: nothing installed is loaded, the entry stays as a cache.
      store = Keyword.take(opts, [:dir, :quiet])
      assert Precompiled.uninstall(:demo_rb, store) == :ok
      assert Precompiled.Device.Loader.matched_env(:demo_rb) == :unknown
      assert [%{app: :demo_rb, loaded?: false}] = Precompiled.list(store)

      Fixture.clear_requests()
      assert Precompiled.mix_install([:demo_rb], opts) == :ok
      assert files_requested() == []
      assert {:ok, ^recorded} = Precompiled.Device.Loader.matched_env(:demo_rb)

      assert %{reason: {:config_compile_env, :demo_rb, "1.0.0", :installed, _}} =
               assert_raise(InstallError, fn ->
                 Precompiled.mix_install([:demo_rb], opts ++ [config: [demo_rb: [mode: :fast]]])
               end)
    end

    test "an app loaded from the store with no activation record refuses config: for it", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      demo_tr(f, dir, :demo_nr)
      clean_env(:demo_other, :mode)
      assert Precompiled.mix_install([:demo_nr], opts) == :ok

      # A record of another ebin than the one the app runs from is no record
      # of it.
      key = {Precompiled.Device.Loader, :demo_nr}
      rec = :persistent_term.get(key)
      assert {:ok, _} = Precompiled.Device.Loader.matched_env(:demo_nr)
      :persistent_term.put(key, %{rec | ebin: rec.ebin <> "-elsewhere"})
      assert Precompiled.Device.Loader.matched_env(:demo_nr) == :unknown
      :persistent_term.put(key, rec)

      # As if something else had loaded it: the loader's record names no reads.
      :persistent_term.put(key, Map.delete(rec, :matched_env))

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([:demo_nr], opts ++ [config: [demo_nr: [mode: :unset_too]]])
        end

      assert e.reason == {:config_unchecked, :demo_nr, "1.0.0", :installed}
      assert e.message =~ "reboot"
      assert e.message =~ "Precompiled.uninstall(:demo_nr)"
      assert Application.fetch_env(:demo_nr, :mode) == :error

      # Round 4 (S4, R7): its reads may be of any app's keys, so config:
      # for another app is refused too.
      assert %{reason: {:config_unchecked, :demo_nr, "1.0.0", :installed}} =
               assert_raise(InstallError, fn ->
                 Precompiled.mix_install([:demo_nr], opts ++ [config: [demo_other: [mode: :x]]])
               end)

      assert Application.fetch_env(:demo_other, :mode) == :error
      assert Precompiled.mix_install([:demo_nr], opts) == :ok
    end

    # The re-review's S4: an app with no record whose .app names a read of
    # another app's key.
    test "an installed app with no record refuses config: for the apps it may have read", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      clean_env(:demo_cfg2, :k)
      build = publish_app(f, dir, :demo_ux, "1.0.0", compile_env: [{:demo_cfg2, [:k], :error}])
      publish(f, [{"demo_ux", "1.0.0", build}])
      assert Precompiled.mix_install([:demo_ux], opts) == :ok

      assert %{reason: {:config_compile_env, :demo_ux, "1.0.0", :installed, _}} =
               assert_raise(InstallError, fn ->
                 Precompiled.mix_install([], opts ++ [config: [demo_cfg2: [k: 1]]])
               end)

      key = {Precompiled.Device.Loader, :demo_ux}
      rec = :persistent_term.get(key)
      :persistent_term.put(key, Map.delete(rec, :matched_env))

      try do
        e =
          assert_raise InstallError, fn ->
            Precompiled.mix_install([], opts ++ [config: [demo_cfg2: [k: 1]]])
          end

        assert e.reason == {:config_unchecked, :demo_ux, "1.0.0", :installed}
        assert Application.fetch_env(:demo_cfg2, :k) == :error

        # No record at all, the app still loaded from its store entry.
        :persistent_term.erase(key)

        assert %{reason: {:config_unchecked, :demo_ux, "1.0.0", :installed}} =
                 assert_raise(InstallError, fn ->
                   Precompiled.mix_install([], opts ++ [config: [demo_cfg2: [k: 1]]])
                 end)
      after
        :persistent_term.put(key, rec)
      end
    end

    # The re-review's B3: the VM record decides, whatever store dir: the
    # app was installed from.
    test "an app installed from another store dir is compared on its record", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      clean_env(:demo_dd, :mode)
      other = Keyword.put(opts, :dir, Path.join(dir, "other_store"))
      on_exit(fn -> unload_all(other) end)
      demo_tr(f, dir, :demo_dd)
      assert {:ok, [_]} = Precompiled.install(:demo_dd, other)

      for call <- [opts, other] do
        e =
          assert_raise InstallError, fn ->
            Precompiled.mix_install([], call ++ [config: [demo_dd: [mode: :fast]]])
          end

        assert e.reason ==
                 {:config_compile_env, :demo_dd, "1.0.0", :installed,
                  "compile_env differs: demo_dd [:mode]"}
      end

      assert Application.fetch_env(:demo_dd, :mode) == :error

      # And it is named as installed, not as the firmware's.
      assert %{reason: {:installed_version, :demo_dd, "1.0.0", "~> 2.0"}} =
               assert_raise(InstallError, fn ->
                 Precompiled.mix_install([{:demo_dd, "~> 2.0"}], opts)
               end)

      assert Precompiled.mix_install([:demo_dd], opts) == :ok
    end

    # The Opus review's S3 (M3b): through mix_install/2 and the real reader.
    test "a firmware app's .app read is compared", %{opts: opts, tmp_dir: dir} do
      clean_env(:demo_fwc, :mode)

      opts =
        firmware_app(opts, dir, :demo_fwc, "1.0.0",
          props: [compile_env: [{:demo_fwc, [:mode], {:ok, :fast}}]]
        )

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([], opts ++ [config: [demo_fwc: [mode: :slow]]])
        end

      assert e.reason ==
               {:config_compile_env, :demo_fwc, "1.0.0", :firmware,
                "compile_env differs: demo_fwc [:mode]"}

      assert Application.fetch_env(:demo_fwc, :mode) == :error
      assert Precompiled.mix_install([], opts ++ [config: [demo_fwc: [mode: :fast]]]) == :ok
    end

    test "a firmware app whose .app does not read refuses config: for that app", %{
      opts: opts,
      tmp_dir: dir
    } do
      clean_env(:demo_fwl, :mode)
      latin1 = "{application, demo_fwl, [{description, \"caf\xe9\"}, {vsn, \"1.0.0\"}]}.\n"
      opts = firmware_app(opts, dir, :demo_fwl, "1.0.0", raw: latin1)

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install([], opts ++ [config: [demo_fwl: [mode: :slow]]])
        end

      assert e.reason == {:config_unchecked, :demo_fwl, "1.0.0", :firmware}
      assert Application.fetch_env(:demo_fwl, :mode) == :error

      # Round 4: config: for any app is refused while one's reads are unknown.
      assert %{reason: {:config_unchecked, :demo_fwl, "1.0.0", :firmware}} =
               assert_raise(InstallError, fn ->
                 Precompiled.mix_install([], opts ++ [config: [demo_other_fw: [k: 1]]])
               end)

      assert Precompiled.mix_install([], opts) == :ok
    end
  end

  describe "the store's lock" do
    # The fresh review's R3: config: was put before the lock was taken, so a
    # call that never got the lock still changed the env.
    test "config: is put only under the store's lock: a busy call changes nothing", %{
      opts: opts
    } do
      clean_env(:demo_lk, :mode)
      test = self()

      holder =
        spawn_link(fn ->
          Precompiled.Device.Store.with_lock(fn ->
            send(test, :held)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :held

      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install(
            [:demo_lk_absent],
            opts ++ [config: [demo_lk: [mode: :fast]], lock_retries: 1]
          )
        end

      assert e.reason == :busy
      assert Application.fetch_env(:demo_lk, :mode) == :error
      send(holder, :release)
    end

    # The Opus review's B1: two notebooks at once. B checks while demo_race
    # is absent; A then installs demo_race, built reading mode: :fast; B
    # puts mode: :slow after. Under one lock, A waits for B, or B sees
    # what A installed: demo_race never runs under another value than the
    # one it was built with.
    test "the checks, the put and the install run in one locked section", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      clean_env(:demo_race, :mode)

      build =
        publish_app(f, dir, :demo_race, "1.0.0",
          compile_env: [{:demo_race, [:mode], {:ok, :fast}}]
        )

      publish(f, [{"demo_race", "1.0.0", build}])
      test = self()

      pause = fn ->
        send(test, :b_checked)
        receive do: (:go -> :ok)
      end

      b =
        Task.async(fn ->
          try do
            Precompiled.mix_install(
              [],
              opts ++ [config: [demo_race: [mode: :slow]], before_put: pause]
            )
          rescue
            e in InstallError -> {:raised, e.reason}
          end
        end)

      assert_receive :b_checked, 5_000

      a =
        Task.async(fn ->
          try do
            Precompiled.mix_install([:demo_race], opts ++ [config: [demo_race: [mode: :fast]]])
          rescue
            e in InstallError -> {:raised, e.reason}
          end
        end)

      # A may finish only when B does not hold the lock while it pauses.
      early = Task.yield(a, 1_000)
      send(b.pid, :go)
      b_result = Task.await(b, 30_000)
      a_result = if early, do: elem(early, 1), else: Task.await(a, 60_000)
      results = {b_result, a_result}

      if loaded?(:demo_race) do
        assert Application.get_env(:demo_race, :mode) == :fast, inspect(results)
      end
    end
  end

  describe "output" do
    test "a failed install raises the miss's text and prints no tuple", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      publish(f, [{"demo_nb", "1.0.0", publish_app(f, dir, :demo_nb, "1.0.0")}])

      out =
        capture_io(fn ->
          e =
            assert_raise InstallError, fn ->
              Precompiled.mix_install([{:demo_nb, "~> 9.0"}], Keyword.delete(opts, :quiet))
            end

          assert e.reason == {:no_build, "demo_nb", "no version matches ~> 9.0"}

          assert e.message ==
                   "no build of demo_nb matches this device: no version matches ~> 9.0"
        end)

      refute out =~ "{:"
    end

    test "prints install/2's lines, and with verbose: true the deps it skips", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      publish(f, [{"demo_vb", "1.0.0", publish_app(f, dir, :demo_vb, "1.0.0")}])
      loud = Keyword.delete(opts, :quiet)

      out = capture_io(fn -> assert Precompiled.mix_install([:logger, :demo_vb], loud) == :ok end)
      assert out =~ ~r/precompiled: demo_vb 1.0.0 +OK/
      refute out =~ "logger"

      out =
        capture_io(fn ->
          assert Precompiled.mix_install([:logger, :demo_vb], loud ++ [verbose: true]) == :ok
        end)

      assert out =~ ~r/precompiled: logger 1.20.3 +OK +in the firmware/
      assert out =~ ~r/precompiled: demo_vb 1.0.0 +OK +installed earlier/
    end
  end

  test "a call refused before it installs records that no install ran", %{
    fixture: f,
    opts: opts,
    tmp_dir: dir
  } do
    publish(f, [
      {"demo_rec", "1.0.0", publish_app(f, dir, :demo_rec, "1.0.0")},
      {"demo_rec2", "1.0.0", publish_app(f, dir, :demo_rec2, "1.0.0")}
    ])

    assert Precompiled.mix_install([:demo_rec], opts) == :ok
    assert {:ok, _} = Precompiled.Device.Outcome.read(opts[:dir])

    assert_raise InstallError, fn -> Precompiled.mix_install([{:demo_rec, path: "x"}], opts) end
    assert Precompiled.Device.Outcome.read(opts[:dir]) == {:error, :no_install}

    # The Opus review's N5: dry_run: is refused, and recorded all the same.
    assert Precompiled.mix_install([:demo_rec2], opts) == :ok
    assert {:ok, _} = Precompiled.Device.Outcome.read(opts[:dir])

    assert %{reason: {:mix_option, :dry_run, true}} =
             assert_raise(InstallError, fn ->
               Precompiled.mix_install([:demo_rec], opts ++ [dry_run: true])
             end)

    assert Precompiled.Device.Outcome.read(opts[:dir]) == {:error, :no_install}
  end

  # The re-review's N6: an unsafe store is a refusal of the call, found
  # before the put.
  test "config: is not put when the store is unsafe", %{opts: opts} do
    clean_env(:demo_n6, :mode)
    File.mkdir_p!(opts[:dir])
    File.chmod!(opts[:dir], 0o777)
    on_exit(fn -> File.chmod(opts[:dir], 0o700) end)

    e =
      assert_raise InstallError, fn ->
        Precompiled.mix_install([:demo_n6_absent], opts ++ [config: [demo_n6: [mode: :fast]]])
      end

    assert e.reason == {:unsafe_store, :writable_by_others}
    assert Application.fetch_env(:demo_n6, :mode) == :error
    assert Fixture.requests() == []
  end

  # The re-review's N7: as install/2 refuses every call on an unsafe store,
  # so does a call that installs nothing.
  test "an unsafe store is refused when every dep is present too", %{opts: opts} do
    clean_env(:demo_n7, :mode)
    File.mkdir_p!(opts[:dir])
    File.chmod!(opts[:dir], 0o777)
    on_exit(fn -> File.chmod(opts[:dir], 0o700) end)

    for deps <- [[:logger], []] do
      e =
        assert_raise InstallError, fn ->
          Precompiled.mix_install(deps, opts ++ [config: [demo_n7: [mode: :fast]]])
        end

      assert e.reason == {:unsafe_store, :writable_by_others}
    end

    assert Application.fetch_env(:demo_n7, :mode) == :error
    assert Fixture.requests() == []
  end

  # The Opus review's N1: a refusal of the call puts nothing.
  test "config: is not put when the firmware turned installing off", %{opts: opts} do
    clean_env(:demo_off, :mode)
    Application.put_env(:precompiled, :device, enabled: false)
    on_exit(fn -> Application.delete_env(:precompiled, :device) end)

    e =
      assert_raise InstallError, fn ->
        Precompiled.mix_install([:demo_off_absent], opts ++ [config: [demo_off: [mode: :fast]]])
      end

    assert e.reason == :disabled
    assert Application.fetch_env(:demo_off, :mode) == :error
  end

  test "a notebook run again in a new VM reads its manifests from the store", %{
    fixture: f,
    opts: opts,
    tmp_dir: dir
  } do
    publish(f, [{"demo_rerun", "1.0.0", publish_app(f, dir, :demo_rerun, "1.0.0")}])
    assert Precompiled.mix_install([:demo_rerun], opts) == :ok
    assert Fixture.requests_to("/precompiled/v2/manifests/demo_rerun.json") == 1

    # A reboot: nothing loaded, the store kept.
    assert :ok = Precompiled.uninstall(:demo_rerun, Keyword.take(opts, [:dir, :quiet]))
    assert Precompiled.mix_install([:demo_rerun], opts) == :ok
    assert Fixture.requests_to("/precompiled/v2/manifests/demo_rerun.json") == 1
    assert started?(:demo_rerun)
  end

  test "each run prints what it downloaded and what the store gave it", %{
    fixture: f,
    opts: opts,
    tmp_dir: dir
  } do
    publish(f, [{"demo_dlm", "1.0.0", publish_app(f, dir, :demo_dlm, "1.0.0")}])
    loud = Keyword.delete(opts, :quiet)

    out = capture_io(fn -> assert Precompiled.mix_install([:demo_dlm], loud) == :ok end)

    assert out =~
             ~r/precompiled: downloaded \d+ KB \(documents [1-9]\d* KB, files \d+ KB\), reused 0 KB/

    assert :ok = Precompiled.uninstall(:demo_dlm, Keyword.take(opts, [:dir, :quiet]))
    out = capture_io(fn -> assert Precompiled.mix_install([:demo_dlm], loud) == :ok end)
    assert out =~ ~r/precompiled: downloaded 0 KB \(documents 0 KB, files 0 KB\), reused [1-9]/
  end

  test "the documents a run keeps are written inside its locked section", %{
    fixture: f,
    opts: opts,
    tmp_dir: dir
  } do
    publish(f, [{"demo_dlk", "1.0.0", publish_app(f, dir, :demo_dlk, "1.0.0")}])
    sha = Fixture.sha(Fixture.get(:manifests_v2)["demo_dlk"])
    docs = Precompiled.Device.Store.documents_dir(opts[:dir])
    test = self()

    pause = fn ->
      send(test, :a_locked)
      receive do: (:go -> :ok)
    end

    a = Task.async(fn -> Precompiled.mix_install([:demo_dlk], opts ++ [before_put: pause]) end)
    assert_receive :a_locked, 5_000

    # Waits for the store's lock, which A holds from its checks to the end
    # of its install: whatever A keeps is on disk when the lock is free.
    reader =
      Task.async(fn ->
        Precompiled.Device.Store.with_lock(fn -> File.ls(docs) end, :infinity)
      end)

    refute Task.yield(reader, 200)
    send(a.pid, :go)
    assert Task.await(a, 30_000) == :ok
    assert Task.await(reader, 30_000) == {:ok, [sha]}
  end
end
