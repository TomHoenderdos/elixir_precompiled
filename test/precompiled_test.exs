# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule PrecompiledTest do
  # Installs load into this VM, so every test removes what it loaded on exit.
  use ExUnit.Case, async: false
  import Precompiled.DeviceFixture
  alias Precompiled.Device.Source
  alias Precompiled.Device.Store
  alias Precompiled.Fixture

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # Other suites reset this app's env; the seams (env:, ...) need it.
    Application.put_env(:precompiled, :test_seams, true)
    start_supervised!(Precompiled.TestServer)
    fixture = Fixture.new(dir, offline_key: true)

    host_env = host_env()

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

  # Fixture.publish/3 times: issued and expires, in seconds before now.
  defp ago(issued, expires) do
    at = &(DateTime.utc_now() |> DateTime.add(-&1, :second) |> DateTime.to_iso8601())
    [issued: at.(issued), expires: at.(expires)]
  end

  defp files_requested() do
    for %{path: "/precompiled/files/" <> sha} <- Fixture.requests(), do: sha
  end

  # The bytes the fixture server sends for :root or :batch.
  defp served_bytes(key) do
    case Fixture.get(key) do
      bytes when is_binary(bytes) -> byte_size(bytes)
      doc -> byte_size(IO.iodata_to_binary(:json.encode(doc)))
    end
  end

  # What the last install recorded it moved, as Device.Transfer counts it.
  defp recorded_transfer(opts) do
    {:ok, %{"transfer" => t}} = Precompiled.Device.Outcome.read(opts[:dir])

    for {kind, counts} <- t, into: %{} do
      {String.to_existing_atom(kind),
       for({how, n} <- counts, into: %{}, do: {String.to_existing_atom(how), n})}
    end
  end

  defp last_line(out), do: out |> String.split("\n", trim: true) |> List.last()

  # Every path under the store with its bytes (a dir or link by its type),
  # but the names under `skip`.
  defp store_tree(root, skip) do
    for p <- Path.wildcard(Path.join(root, "**"), match_dot: true),
        rel = Path.relative_to(p, root),
        not Enum.any?(skip, &String.starts_with?(rel, &1)),
        into: %{} do
      case File.lstat!(p) do
        %File.Stat{type: :regular} -> {rel, File.read!(p)}
        %File.Stat{type: type} -> {rel, type}
      end
    end
  end

  # `n` documents of 4 KB each in the store's document cache.
  defp seed_documents(opts, n) do
    :ok = Store.ensure_root(opts[:dir])
    docs = Store.documents_dir(opts[:dir])
    File.mkdir_p!(docs)

    for i <- 1..n,
        doc = :binary.copy(<<i>>, 4096),
        do: File.write!(Path.join(docs, Fixture.sha(doc)), doc)

    docs
  end

  # The names in the store's document cache.
  defp documents(opts) do
    case File.ls(Store.documents_dir(opts[:dir])) do
      {:ok, names} -> Enum.sort(names)
      {:error, _} -> []
    end
  end

  defp documents_requested() do
    for %{path: p} <- Fixture.requests(),
        String.contains?(p, "/manifests/") or String.contains?(p, "/systems/"),
        do: p
  end

  defp manifest_sha(name), do: Fixture.sha(Fixture.get(:manifests)[name])

  # A systems table naming nerves_system_rpi4 1.0.0, served by its sha.
  defp rpi4_systems() do
    table = %{"nerves_system_rpi4" => %{"1.0.0" => %{"libs" => :null, "otp" => :null}}}
    doc = %{"format" => 1, "systems" => table} |> :json.encode() |> IO.iodata_to_binary()
    {Fixture.systems(doc), doc}
  end

  defp on_rpi4(opts),
    do: Keyword.put(opts, :env, %{opts[:env] | system: {"nerves_system_rpi4", "1.0.0"}})

  defp app_sha(build),
    do: Enum.find(build["ebin"], &String.ends_with?(&1["path"], ".app"))["sha256"]

  @tc "nerves_toolchain_aarch64_nerves_linux_gnu"
  @libz Path.expand("fixtures/elf/libz_aarch64.so.1", __DIR__)

  # The batch's systems table: nerves_system_rpi4 2.2.0 on this OTP major,
  # below every compiler floor (Precompiled.OtpFloor), as native_for/4's.
  defp systems_table(otp, libs) do
    %{
      "nerves_system_rpi4" => %{
        "2.2.0" => %{
          "toolchain" => %{"package" => @tc, "version" => "15.3.2", "series" => "15.3"},
          "otp" => "#{otp}.0.1",
          "libs" => libs
        }
      }
    }
  end

  # A fake device root: lib/libz.so.1.3.2 and its symlink lib/libz.so.1,
  # and an empty usr/lib.
  defp device_root(dir) do
    lib = Path.join([dir, "device", "lib"])
    usr = Path.join([dir, "device", "usr", "lib"])
    File.mkdir_p!(lib)
    File.mkdir_p!(usr)
    File.cp!(@libz, Path.join(lib, "libz.so.1.3.2"))
    File.ln_s!("libz.so.1.3.2", Path.join(lib, "libz.so.1"))
    [lib, usr]
  end

  defp host_machine(opts),
    do: if(String.starts_with?(opts[:env].cpu, "aarch64"), do: :aarch64, else: :x86_64)

  # A portable native build of the rpi4 system at `release`.
  defp native_for(build, release, otp, needs) do
    %{
      build
      | "target" => "nerves_system_rpi4",
        "build" =>
          Map.merge(build["build"], %{
            "system_version" => release,
            "native" => true,
            "portable" => true,
            "otp_full" => "#{otp}.0",
            "toolchain" => %{"package" => @tc, "version" => "15.3.1"},
            "elf" => %{"needs" => needs}
          })
    }
  end

  defp report_where(app) do
    sum = String.duplicate("a", 64)
    %{lock: %{app => {:hex, app, "1.0.0", "i", [:mix], [], "hexpm", sum}}}
  end

  # A report.json with the device's miss as its one line.
  defp report_of(%Precompiled.Reason{} = reason) do
    %{
      "format" => 1,
      "built_at" => "2026-11-12T12:00:00Z",
      "context" => %{
        "elixir" => System.version(),
        "otp" => System.otp_release(),
        "target" => "rpi4",
        "system" => "nerves_system_rpi4",
        "system_version" => "2.2.0"
      },
      "lines" => [
        %{
          "name" => "demo_ssl",
          "version" => "1.0.0",
          "status" => "miss",
          "detail" => reason.text,
          "reason_code" => Atom.to_string(reason.code),
          "reason_args" => reason.args
        }
      ]
    }
  end

  # The code path, the loaded apps and every name in the store but the
  # trust state, the (empty) staging dir, the record of the last install
  # (which every install writes, for Precompiled.report/1) and the
  # document cache (which keeps what a call verified, failed or not).
  defp snapshot(opts) do
    dir = opts[:dir]

    tree =
      for p <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
          rel = Path.relative_to(p, dir),
          not String.starts_with?(rel, ".trust"),
          not String.starts_with?(rel, ".documents"),
          rel != ".staging",
          rel != ".last-install.json",
          do: rel

    {:code.get_path(), Enum.sort(for({a, _, _} <- Application.loaded_applications(), do: a)),
     Enum.sort(tree)}
  end

  # A group leader whose writes fail for the OK line of `name_vsn` and
  # succeed (discarded) for everything else.
  defp failing_io(name_vsn) do
    spawn_link(fn -> io_loop(name_vsn) end)
  end

  defp io_loop(name_vsn) do
    receive do
      {:io_request, from, ref, {:put_chars, _encoding, chars}} ->
        line = IO.chardata_to_string(chars)
        ok_line? = String.contains?(line, name_vsn) and String.contains?(line, " OK ")
        send(from, {:io_reply, ref, if(ok_line?, do: {:error, :closed}, else: :ok)})
        io_loop(name_vsn)

      {:io_request, from, ref, _request} ->
        send(from, {:io_reply, ref, {:error, :request}})
        io_loop(name_vsn)
    end
  end

  defp put_device_env(kw) do
    Application.put_env(:precompiled, :device, kw)
    on_exit(fn -> Application.delete_env(:precompiled, :device) end)
  end

  defp new_key() do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    %{keyid: Fixture.sha(public), public: public, private: private}
  end

  describe "switches and sources" do
    test "available by default; only the firmware's kill switch turns it off", %{opts: opts} do
      put_device_env(enabled: false)
      assert Precompiled.install(:demo_a, opts) == {:error, :disabled}
      assert Fixture.requests() == []
    end

    test "the default source is the official API, checked against the shipped root" do
      assert {:ok,
              %{
                source: "https://compatibility.nerves-project.org/api/precompiled",
                root_path: root
              }} =
               Source.config(dir: System.tmp_dir!())

      assert root == Path.join(Precompiled.Config.priv_dir(), "precompiled/root.json")
    end

    test "another source must be named: config or option, never guessed", %{opts: opts} do
      put_device_env(source: "https://mirror.example/api/precompiled")

      assert {:ok, %{source: "https://mirror.example/api/precompiled"}} =
               Source.config(dir: opts[:dir])

      assert {:error, {:bad_source, "ftp://x"}} =
               Source.config(source: "ftp://x", dir: opts[:dir])

      assert {:error, {:bad_source, "http://example.com"}} =
               Source.config(source: "http://example.com")

      assert {:error, {:bad_source, "file://relative"}} = Source.config(source: "file://relative")
    end

    test "a file:// source reads the disk only: never offline-gated, no content origins", %{
      tmp_dir: dir
    } do
      bundle = Path.join(dir, "b")
      File.mkdir_p!(bundle)
      File.ln_s!(bundle, Path.join(dir, "link"))

      assert {:ok, config} =
               Source.config(source: "file://" <> Path.join(dir, "link") <> "/", dir: dir)

      assert config.source == "file://" <> bundle
      assert %{bundle: true, offline: false, cache: false, content: [], by_sha: false} = config
      assert config.state_key == "device"
      assert config.home == Path.join(dir, ".trust")
      assert is_integer(config.deadline_at)
    end

    test "persist: and deps_identity: are not options", %{opts: opts} do
      assert Precompiled.install(:demo_a, opts ++ [persist: true]) ==
               {:error, {:bad_option, :persist}}

      assert Precompiled.install(:demo_a, opts ++ [deps_identity: :version]) ==
               {:error, {:bad_option, :deps_identity}}

      assert Fixture.requests() == []
    end

    test "bad input never raises" do
      assert {:error, {:bad_request, "nope"}} = Precompiled.install("nope", [])
      assert {:error, {:bad_request, {:recon, :x}}} = Precompiled.install({:recon, :x}, [])
      assert {:error, {:bad_request, [1]}} = Precompiled.install([1], [])
      assert {:error, {:bad_request, "x"}} = Precompiled.uninstall("x", [])
    end

    test "a missing network app is named before any request" do
      assert Precompiled.missing_app([:crypto, :no_such_app_here]) ==
               {:error, {:missing_app, :no_such_app_here}}

      assert Precompiled.missing_app([:crypto]) == :ok
    end

    test "an unsynchronized clock installs when the batch's times hold", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_ntp, "1.0.0")
      Fixture.publish(f, %{"demo_ntp" => manifest(%{"1.0.0" => [build]})})

      assert {:ok, [%{app: :demo_ntp}]} =
               Precompiled.install(:demo_ntp, opts ++ [clock_synchronized?: fn -> false end])
    end

    @ntp_line "precompiled: the batch looks expired or not yet valid, and the clock is " <>
                "not NTP-synchronized yet; wait for NTP, then retry\n"

    test "an unsynchronized clock and a batch that looks expired: wait for NTP", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_old, "1.0.0")
      Fixture.publish(f, %{"demo_old" => manifest(%{"1.0.0" => [build]})}, ago(7200, 3600))
      call = Keyword.put(opts, :quiet, false) ++ [clock_synchronized?: fn -> false end]

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:error, {:clock_unsynchronized, %DateTime{}}} =
                   Precompiled.install(:demo_old, call)
        end)

      assert out =~ @ntp_line
      assert files_requested() == []
    end

    test "an unsynchronized clock and a stale batch: wait for NTP", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_stale, "1.0.0")
      # Issued two days ago and not expired: only the 24 h rule refuses it.
      Fixture.publish(
        f,
        %{"demo_stale" => manifest(%{"1.0.0" => [build]})},
        ago(2 * 86_400, -86_400)
      )

      call = Keyword.put(opts, :quiet, false) ++ [clock_synchronized?: fn -> false end]

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:error, {:clock_unsynchronized, %DateTime{}}} =
                   Precompiled.install(:demo_stale, call)
        end)

      assert out =~ @ntp_line
      assert files_requested() == []
    end

    test "an unsynchronized clock and a batch issued in the future: wait for NTP", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_new, "1.0.0")
      Fixture.publish(f, %{"demo_new" => manifest(%{"1.0.0" => [build]})}, ago(-3600, -7200))
      call = Keyword.put(opts, :quiet, false) ++ [clock_synchronized?: fn -> false end]

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:error, {:clock_unsynchronized, %DateTime{}}} =
                   Precompiled.install(:demo_new, call)
        end)

      assert out =~ @ntp_line
      assert files_requested() == []
    end

    test "a synchronized clock and an expired batch fail as a batch refusal", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_exp, "1.0.0")
      Fixture.publish(f, %{"demo_exp" => manifest(%{"1.0.0" => [build]})}, ago(7200, 3600))
      call = Keyword.put(opts, :quiet, false) ++ [clock_synchronized?: fn -> true end]

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:error, {:batch, "batch expired at " <> _}} =
                   Precompiled.install(:demo_exp, call)
        end)

      refute out =~ "NTP"
    end

    test "an unsafe store is refused before any request", %{opts: opts} do
      File.mkdir_p!(opts[:dir])
      File.chmod!(opts[:dir], 0o777)
      assert {:error, {:unsafe_store, :writable_by_others}} = Precompiled.install(:demo_a, opts)
      assert Fixture.requests() == []
    end

    test "the test seams are refused per call unless the test env enables them", %{opts: opts} do
      Application.delete_env(:precompiled, :test_seams)
      on_exit(fn -> Application.put_env(:precompiled, :test_seams, true) end)
      plain = Keyword.drop(opts, [:env, :root])

      assert Precompiled.install(:demo_a, Keyword.drop(opts, [:root])) ==
               {:error, {:bad_option, :env}}

      # A per-call root would swap the trust anchor: firmware config only.
      assert Precompiled.install(:demo_a, Keyword.drop(opts, [:env])) ==
               {:error, {:bad_option, :root}}

      assert Precompiled.install(:demo_a, plain ++ [clock_synchronized?: fn -> true end]) ==
               {:error, {:bad_option, :clock_synchronized?}}

      # The seams for a full disk and for mix_install/2's lock.
      stage = fn _, _, _, _, _ -> {:ok, %{}} end

      assert Precompiled.install(:demo_a, plain ++ [stage: stage]) ==
               {:error, {:bad_option, :stage}}

      assert Precompiled.install(:demo_a, plain ++ [before_put: fn -> :ok end]) ==
               {:error, {:bad_option, :before_put}}

      assert_raise Precompiled.InstallError, fn ->
        Precompiled.mix_install([:demo_a], plain ++ [stage: stage])
      end

      assert_raise Precompiled.InstallError, fn ->
        Precompiled.mix_install([:demo_a], plain ++ [before_put: fn -> :ok end])
      end

      # The store lock's retries and the download retry waits (1.0.0: no
      # longer options).
      for {key, value} <- [lock_retries: 1, fetch_retry_waits_ms: [0, 0]] do
        assert Precompiled.install(:demo_a, plain ++ [{key, value}]) ==
                 {:error, {:bad_option, key}}

        assert_raise Precompiled.InstallError, fn ->
          Precompiled.mix_install([:demo_a], plain ++ [{key, value}])
        end
      end

      for call <- [&Precompiled.list/1, &Precompiled.clean/1] do
        assert call.(store(opts) ++ [lock_retries: 1]) == {:error, {:bad_option, :lock_retries}}
      end

      assert Precompiled.uninstall(:demo_a, store(opts) ++ [lock_retries: 1]) ==
               {:error, {:bad_option, :lock_retries}}

      # Nor through the firmware's config: those keys are not read from it.
      put_device_env(
        env: opts[:env],
        clock_synchronized?: fn -> true end,
        home: "/tmp/x",
        stage: stage,
        before_put: fn -> :ok end,
        lock_retries: 1,
        fetch_retry_waits_ms: [0]
      )

      assert Source.device_config() == []
      assert Fixture.requests() == []
    end

    test "a call may name a file:// bundle, never a network source", %{opts: opts, tmp_dir: dir} do
      Application.delete_env(:precompiled, :test_seams)
      on_exit(fn -> Application.put_env(:precompiled, :test_seams, true) end)
      plain = Keyword.drop(opts, [:env, :root, :source])

      for source <- [
            "https://compatibility.nervs-project.org/api/precompiled",
            "https://compatibility.nerves-project.org/api/precompiled",
            Fixture.base_url()
          ] do
        assert Precompiled.install(:demo_a, plain ++ [source: source]) ==
                 {:error, {:source_not_allowed, source}}
      end

      assert Fixture.requests() == []

      # A network source in the firmware's config is the way to name one.
      put_device_env(source: "https://mirror.example/api/precompiled")
      assert {:ok, %{source: "https://mirror.example/api/precompiled"}} = Source.config(plain)

      # A file:// bundle per call gets past the source check (it is empty,
      # so the trust chain refuses it).
      bundle = Path.join(dir, "bundle")
      File.mkdir_p!(bundle)

      assert {:error, {:batch, _}} =
               Precompiled.install(:demo_a, plain ++ [source: "file://" <> bundle])
    end

    test "a call may not name content origins; the firmware's config may", %{opts: opts} do
      plain = Keyword.drop(opts, [:env, :root, :source])

      for seams <- [true, false] do
        Application.put_env(:precompiled, :test_seams, seams)

        assert Precompiled.install(:demo_a, plain ++ [content: ["https://cdn.example.test"]]) ==
                 {:error, {:content_not_allowed, ["https://cdn.example.test"]}}
      end

      Application.put_env(:precompiled, :test_seams, true)
      assert Fixture.requests() == []

      put_device_env(content: ["https://cdn.example.test/p/"])
      assert {:ok, %{content_override: ["https://cdn.example.test/p"]}} = Source.config(plain)
    end

    test "a cacerts_path that is not a path is refused", %{opts: opts} do
      assert Precompiled.install(:demo_a, opts ++ [cacerts_path: :system]) ==
               {:error, {:bad_option, :cacerts_path}}

      assert Fixture.requests() == []
    end

    test "fetch_retry_waits_ms must be a list of waits", %{opts: opts} do
      for bad <- [:none, [-1], [0.5], 500] do
        assert Precompiled.install(:demo_a, opts ++ [fetch_retry_waits_ms: bad]) ==
                 {:error, {:bad_option, :fetch_retry_waits_ms}}
      end

      assert Fixture.requests() == []
    end

    test "a file the source answers 502 for once still installs", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_retry, "1.0.0")
      Fixture.publish(f, %{"demo_retry" => manifest(%{"1.0.0" => [build]})})
      # A beam, which only the install fetches (the plan fetches the .app too).
      beam = Enum.find(build["ebin"], &String.ends_with?(&1["path"], ".beam"))
      path = "/precompiled/files/" <> beam["sha256"]
      Fixture.fail_next(path, [502])

      assert {:ok, [%Precompiled.Installed{app: :demo_retry}]} =
               Precompiled.install(:demo_retry, opts ++ [fetch_retry_waits_ms: [0, 0]])

      assert Fixture.requests_to(path) == 2
    end

    test "a signed priv entry with no mode is a fetch error", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_nm, "1.0.0", priv: [{"priv/data.bin", "x"}])
      build = %{build | "priv" => Enum.map(build["priv"], &Map.delete(&1, "mode"))}
      Fixture.publish(f, %{"demo_nm" => manifest(%{"1.0.0" => [build]})})

      assert {:error, {:fetch, "demo_nm", "unsafe path or mode" <> _}} =
               Precompiled.install(:demo_nm, opts)
    end

    test "a full disk while staging is enospc, not an internal error" do
      assert Precompiled.stage_reason("x", %File.Error{reason: :enospc, action: "write"}, "/d") ==
               {:enospc, "/d"}

      assert Precompiled.stage_reason("x", "install failed: no space left on device", "/d") ==
               {:enospc, "/d"}

      assert Precompiled.stage_reason("x", "size mismatch", "/d") ==
               {:fetch, "x", "size mismatch"}
    end

    test "an unknown option is refused, never ignored", %{opts: opts} do
      assert Precompiled.install(:demo_a, opts ++ [dry_rn: true]) ==
               {:error, {:bad_option, :dry_rn}}

      assert Precompiled.uninstall(:demo_a, store(opts) ++ [cascde: true]) ==
               {:error, {:bad_option, :cascde}}

      assert Precompiled.uninstall(:demo_a, opts) == {:error, {:bad_option, :source}}
      assert Precompiled.list(store(opts) ++ [force: true]) == []
      assert Fixture.requests() == []
    end

    test "the firmware's allowlist cannot be widened or cleared by a call", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      a = publish_app(f, dir, :demo_al, "1.0.0")
      Fixture.publish(f, %{"demo_al" => manifest(%{"1.0.0" => [a]})})
      put_device_env(allow: [:other])

      assert Precompiled.install(:demo_al, opts ++ [allow: nil]) ==
               {:error, {:bad_option, :allow}}

      assert Precompiled.install(:demo_al, opts ++ [allow: [:demo_al]]) ==
               {:error, {:bad_option, :allow}}

      assert Precompiled.install(:demo_al, opts ++ [enabled: true]) ==
               {:error, {:bad_option, :enabled}}

      assert {:error, {:not_allowed, :demo_al}} = Precompiled.install(:demo_al, opts)
    end

    test "uninstall and list check the store like install does", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_us, "1.0.0")
      Fixture.publish(f, %{"demo_us" => manifest(%{"1.0.0" => [build]})})
      assert {:ok, [_]} = Precompiled.install(:demo_us, opts ++ [start: false])
      File.chmod!(opts[:dir], 0o777)

      assert Precompiled.uninstall(:demo_us, store(opts)) ==
               {:error, {:unsafe_store, :writable_by_others}}

      assert Precompiled.list(store(opts)) == {:error, {:unsafe_store, :writable_by_others}}
      File.chmod!(opts[:dir], 0o700)
      assert [%{app: :demo_us}] = Precompiled.list(store(opts))

      assert Precompiled.uninstall(:demo_us, dir: Path.join(dir, "none")) ==
               {:error, {:not_installed, :demo_us}}

      refute File.exists?(Path.join(dir, "none"))
    end

    test "a busy store answers :busy after bounded retries", %{opts: opts} do
      test = self()

      holder =
        spawn(fn ->
          Store.with_lock(fn ->
            send(test, :held)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :held
      assert Precompiled.install(:demo_a, opts ++ [lock_retries: 0]) == {:error, :busy}
      assert Precompiled.uninstall(:demo_a, store(opts) ++ [lock_retries: 0]) == {:error, :busy}
      send(holder, :release)
    end
  end

  describe "online installs" do
    test "a systems table the batch names is fetched on a Nerves system, kept by its sha only",
         %{
           fixture: f,
           opts: opts,
           tmp_dir: dir
         } do
      table = %{"nerves_system_rpi4" => %{"1.0.0" => %{"libs" => :null, "otp" => :null}}}
      doc = %{"format" => 1, "systems" => table} |> :json.encode() |> IO.iodata_to_binary()
      sha = Fixture.systems(doc)
      build = publish_app(f, dir, :demo_sys, "1.0.0")

      Fixture.publish(f, %{"demo_sys" => manifest(%{"1.0.0" => [build]})},
        batch_extra: %{"systems" => sha}
      )

      # A device that is not on a Nerves system never fetches it.
      Fixture.clear_requests()

      assert {:ok, _plan} = Precompiled.install(:demo_sys, Keyword.put(opts, :dry_run, true))

      assert [] == for(%{path: "/precompiled/systems/" <> _ = p} <- Fixture.requests(), do: p)

      Fixture.clear_requests()
      opts = Keyword.put(opts, :env, %{opts[:env] | system: {"nerves_system_rpi4", "1.0.0"}})

      assert {:ok, [%Precompiled.Installed{app: :demo_sys}]} =
               Precompiled.install(:demo_sys, opts)

      assert ["/precompiled/systems/by-sha/#{sha}.json"] ==
               for(%{path: "/precompiled/systems/" <> _ = p} <- Fixture.requests(), do: p)

      assert Path.wildcard(Path.join([opts[:dir], "**", "systems"]), match_dot: true) == []
      assert File.read!(Path.join(Store.documents_dir(opts[:dir]), sha)) == doc
    end

    test "installs, loads and starts a pure app; a second call is idempotent", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_a, "1.0.0")
      Fixture.publish(f, %{"demo_a" => manifest(%{"1.0.0" => [build]})})

      assert {:ok,
              [
                %Precompiled.Installed{
                  app: :demo_a,
                  version: "1.0.0",
                  role: :requested,
                  from_cache?: false
                } = i
              ]} =
               Precompiled.install(:demo_a, opts)

      assert i.loaded? and i.batch_sequence == 1 and i.target == "pure_elixir"
      assert i.path == Path.join(opts[:dir], "demo_a-1.0.0")
      assert apply(DemoA, :hello, []) == :hello
      assert {:demo_a, _, _} = List.keyfind(Application.started_applications(), :demo_a, 0)

      assert [
               %Precompiled.Installed{
                 app: :demo_a,
                 loaded?: true,
                 role: :requested,
                 batch_sequence: 1
               }
             ] =
               Precompiled.list(store(opts))

      Fixture.clear_requests()

      loaded = %{
        opts[:env]
        | present: Map.put(opts[:env].present, :demo_a, %{vsn: "1.0.0", loaded?: true})
      }

      assert {:ok, []} = Precompiled.install(:demo_a, Keyword.put(opts, :env, loaded))
      refute Enum.any?(Fixture.requests(), &String.contains?(&1.path, "/files/"))
      assert :ok = Precompiled.uninstall(:demo_a, store(opts))
      assert :code.is_loaded(DemoA) == false
      refute List.keymember?(Application.loaded_applications(), :demo_a, 0)
      assert [%{app: :demo_a, loaded?: false}] = Precompiled.list(store(opts))
    end

    test "an app the firmware has is already_present, before any request", %{opts: opts} do
      assert {:error, {:already_present, :logger, _}} = Precompiled.install(:logger, opts)
      assert Fixture.requests() == []
    end

    test "dry_run fetches manifests and .app files only, writes the report, installs nothing", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_b, "1.0.0")
      Fixture.publish(f, %{"demo_b" => manifest(%{"1.0.0" => [build]})})
      report = Path.join(dir, "report.json")
      File.mkdir_p!(Path.join(opts[:dir], "junk-1.0.0"))
      :ok = Store.ensure_root(opts[:dir])
      before = snapshot(opts)

      assert {:ok, %Precompiled.Plan{installs: [%{app: :demo_b}]}} =
               Precompiled.install(:demo_b, opts ++ [dry_run: true, report: report])

      assert files_requested() == [app_sha(build)]

      assert %{
               "format" => 1,
               "env" => %{"otp" => _},
               "plan" => %{"installs" => [%{"app" => "demo_b"}]}
             } =
               report |> File.read!() |> :json.decode()

      refute File.exists?(Path.join([opts[:dir], "demo_b-1.0.0"]))
      # No sweep on a dry run: the stray dir is still there.
      assert snapshot(opts) == before
    end

    test "a real call sweeps the store under the lock", %{fixture: f, opts: opts, tmp_dir: dir} do
      build = publish_app(f, dir, :demo_sw, "1.0.0")
      Fixture.publish(f, %{"demo_sw" => manifest(%{"1.0.0" => [build]})})
      :ok = Store.ensure_root(opts[:dir])
      File.mkdir_p!(Path.join(opts[:dir], "junk-1.0.0"))
      assert {:ok, [_]} = Precompiled.install(:demo_sw, opts)
      refute File.exists?(Path.join(opts[:dir], "junk-1.0.0"))
    end

    test "a closure: the absent dependency is installed first; uninstall respects dependants", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      dep = publish_app(f, dir, :demo_dep, "1.0.0")
      top = publish_app(f, dir, :demo_top, "1.0.0", deps: [demo_dep: dep])

      Fixture.publish(f, %{
        "demo_dep" => manifest(%{"1.0.0" => [dep]}),
        "demo_top" => manifest(%{"1.0.0" => [top]})
      })

      assert {:error, {:needs, [{:demo_dep, "1.0.0"}]}} =
               Precompiled.install(:demo_top, opts ++ [closure: false])

      assert {:ok, [%{app: :demo_dep, role: :dependency}, %{app: :demo_top, role: :requested}]} =
               Precompiled.install(:demo_top, opts)

      assert {:error, {:in_use_by, [:demo_top]}} = Precompiled.uninstall(:demo_dep, store(opts))
      assert :code.is_loaded(DemoDep) != false
      assert :ok = Precompiled.uninstall(:demo_dep, store(opts) ++ [cascade: true])
      assert :code.is_loaded(DemoDep) == false
      assert :code.is_loaded(DemoTop) == false
    end

    test "uninstall counts an app that only includes it as a dependant", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      dep = publish_app(f, dir, :demo_inc, "1.0.0")
      top = publish_app(f, dir, :demo_incl, "1.0.0", deps: [demo_inc: dep], included: [:demo_inc])

      Fixture.publish(f, %{
        "demo_inc" => manifest(%{"1.0.0" => [dep]}),
        "demo_incl" => manifest(%{"1.0.0" => [top]})
      })

      assert {:ok, [%{app: :demo_inc}, %{app: :demo_incl}]} =
               Precompiled.install(:demo_incl, opts)

      assert Application.spec(:demo_incl, :included_applications) == [:demo_inc]
      assert {:error, {:in_use_by, [:demo_incl]}} = Precompiled.uninstall(:demo_inc, store(opts))
      assert :code.is_loaded(DemoInc) != false
      assert :ok = Precompiled.uninstall(:demo_inc, store(opts) ++ [cascade: true])
      assert :code.is_loaded(DemoIncl) == false
    end

    test "uninstall refuses while another process runs the app's code, and says what changed", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      source = """
      defmodule DemoBusy do
        def wait, do: receive(do: (:stop -> :ok))
      end
      """

      build = publish_app(f, dir, :demo_busy, "1.0.0", source: source)
      Fixture.publish(f, %{"demo_busy" => manifest(%{"1.0.0" => [build]})})
      assert {:ok, [_]} = Precompiled.install(:demo_busy, opts)
      pid = spawn(fn -> apply(DemoBusy, :wait, []) end)
      Process.sleep(50)

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          send(
            self(),
            {:result, Precompiled.uninstall(:demo_busy, Keyword.put(store(opts), :quiet, false))}
          )
        end)

      assert_received {:result, {:error, {:in_use, DemoBusy, [^pid]}}}
      assert out =~ "unchanged; retry with force: true"
      assert List.keymember?(Application.started_applications(), :demo_busy, 0)
      send(pid, :stop)
      assert :ok = Precompiled.uninstall(:demo_busy, store(opts) ++ [force: true])
    end

    test "uninstall of an app that is not ours", %{opts: opts} do
      assert {:error, {:not_installed, :logger}} = Precompiled.uninstall(:logger, store(opts))
    end

    test "uninstall remove: true also drops the cache entry", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_rm, "1.0.0")
      Fixture.publish(f, %{"demo_rm" => manifest(%{"1.0.0" => [build]})})
      assert {:ok, [_]} = Precompiled.install(:demo_rm, opts)
      assert :ok = Precompiled.uninstall(:demo_rm, store(opts) ++ [remove: true])
      refute File.exists?(Path.join(opts[:dir], "demo_rm-1.0.0"))
      assert Precompiled.list(store(opts)) == []
    end

    test "an on_load failure of the second app removes the first too", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      dep = publish_app(f, dir, :demo_ok, "1.0.0")
      bad = publish_app(f, dir, :demo_fail, "1.0.0", deps: [demo_ok: dep], on_load_fails: true)

      Fixture.publish(f, %{
        "demo_ok" => manifest(%{"1.0.0" => [dep]}),
        "demo_fail" => manifest(%{"1.0.0" => [bad]})
      })

      path = :code.get_path()
      loaded = Application.loaded_applications()

      assert {:error, {:on_load_failed, DemoFail.Nif, _}} = Precompiled.install(:demo_fail, opts)
      assert :code.is_loaded(DemoOk) == false
      assert :code.is_loaded(DemoFail) == false
      assert Enum.all?(Precompiled.list(store(opts)), &(not &1.loaded?))
      assert :code.get_path() == path
      assert Enum.sort(Application.loaded_applications()) == Enum.sort(loaded)
    end

    test "a start failure rolls the whole call back", %{fixture: f, opts: opts, tmp_dir: dir} do
      source = """
      defmodule DemoSf do
        use Application
        def start(_type, _args), do: {:error, :nope}
      end
      """

      build = publish_app(f, dir, :demo_sf, "1.0.0", source: source, mod: {DemoSf, []})
      Fixture.publish(f, %{"demo_sf" => manifest(%{"1.0.0" => [build]})})
      path = :code.get_path()

      assert {:error, {:start_failed, :demo_sf, _}} = Precompiled.install(:demo_sf, opts)
      assert :code.is_loaded(DemoSf) == false
      assert :code.get_path() == path
      refute List.keymember?(Application.loaded_applications(), :demo_sf, 0)
    end

    test "a failure after an app activated rolls that app back too", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_late, "1.0.0")
      Fixture.publish(f, %{"demo_late" => manifest(%{"1.0.0" => [build]})})
      path = :code.get_path()
      loaded = Application.loaded_applications()

      # The loader activated the app; printing its OK line then fails.
      io = failing_io("demo_late 1.0.0")
      gl = Process.group_leader()
      Process.group_leader(self(), io)

      result =
        try do
          Precompiled.install(:demo_late, Keyword.put(opts, :quiet, false))
        after
          Process.group_leader(self(), gl)
        end

      assert {:error, {:internal, _}} = result
      assert :code.is_loaded(DemoLate) == false
      assert :code.get_path() == path
      assert Enum.sort(Application.loaded_applications()) == Enum.sort(loaded)
      assert [%{app: :demo_late, loaded?: false}] = Precompiled.list(store(opts))
    end

    test "a call killed mid-activation: the next call copes and uninstall recovers", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      test = self()
      :persistent_term.put(:demo_km_test, test)
      on_exit(fn -> :persistent_term.erase(:demo_km_test) end)

      # start/2 waits for the test while the first call is killed.
      source = """
      defmodule DemoKm do
        use Application

        def start(_type, _args) do
          case :persistent_term.get(:demo_km_test, nil) do
            pid when is_pid(pid) ->
              send(pid, {:starting, self()})
              receive do: (:go -> :ok)

            nil ->
              :ok
          end

          Supervisor.start_link([], strategy: :one_for_one)
        end
      end
      """

      build = publish_app(f, dir, :demo_km, "1.0.0", source: source, mod: {DemoKm, []})
      Fixture.publish(f, %{"demo_km" => manifest(%{"1.0.0" => [build]})})
      ebin = String.to_charlist(Path.join([opts[:dir], "demo_km-1.0.0", "ebin"]))

      {caller, ref} = spawn_monitor(fn -> Precompiled.install(:demo_km, opts) end)
      assert_receive {:starting, starter}, 10_000
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
      :persistent_term.erase(:demo_km_test)
      send(starter, :go)
      assert ebin in :code.get_path()

      # The lock died with the caller. The start finished on its own, from
      # the committed entry: the next call finds the app there.
      assert {:ok, []} = Precompiled.install(:demo_km, opts)
      assert [%{app: :demo_km, loaded?: true}] = Precompiled.list(store(opts))

      assert :ok = Precompiled.uninstall(:demo_km, store(opts) ++ [force: true])
      refute ebin in :code.get_path()
      assert :code.is_loaded(DemoKm) == false
      refute List.keymember?(Application.loaded_applications(), :demo_km, 0)

      assert {:ok, [%Precompiled.Installed{app: :demo_km, from_cache?: true}]} =
               Precompiled.install(:demo_km, opts)

      assert {:demo_km, _, _} = List.keyfind(Application.started_applications(), :demo_km, 0)
    end

    test "a file with the wrong bytes fails the install and leaves the device as it was", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_c, "1.0.0")
      [beam | _] = Enum.filter(build["ebin"], &String.ends_with?(&1["path"], ".beam"))
      Fixture.put_in_map(:files, beam["sha256"], "tampered")
      Fixture.publish(f, %{"demo_c" => manifest(%{"1.0.0" => [build]})})
      :ok = Store.ensure_root(opts[:dir])
      before = snapshot(opts)

      assert {:error, {:fetch, "demo_c", "size mismatch" <> _}} =
               Precompiled.install(:demo_c, opts)

      assert File.ls!(Path.join(opts[:dir], ".staging")) == []
      assert snapshot(opts) == before
    end

    test "every install stages into a fresh dir, never one left behind", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_l2, "1.0.0")
      Fixture.publish(f, %{"demo_l2" => manifest(%{"1.0.0" => [build]})})
      :ok = Store.ensure_root(opts[:dir])
      planted = Path.join([opts[:dir], ".staging", "demo_l2-1.0.0"])
      File.mkdir_p!(Path.join(planted, "ebin"))
      File.write!(Path.join([planted, "ebin", "Elixir.Evil.beam"]), "x")

      assert {:ok, [_]} = Precompiled.install(:demo_l2, opts)
      on_disk = File.ls!(Path.join([opts[:dir], "demo_l2-1.0.0", "ebin"])) |> Enum.sort()
      assert on_disk == Enum.sort(for e <- build["ebin"], do: Path.basename(e["path"]))
    end

    test "an ELF built for another CPU is refused before the rename", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      wrong = if String.starts_with?(opts[:env].cpu, "aarch64"), do: :x86_64, else: :aarch64

      build =
        publish_app(f, dir, :demo_so, "1.0.0", priv: [{"priv/demo.so", elf_header(64, wrong)}])

      Fixture.publish(f, %{"demo_so" => manifest(%{"1.0.0" => [build]})})
      :ok = Store.ensure_root(opts[:dir])
      before = snapshot(opts)

      assert {:error, {:elf, "priv/demo.so is " <> _}} = Precompiled.install(:demo_so, opts)
      assert snapshot(opts) == before
    end

    test "rootfs versus device: a library the table lists but the device lacks", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      otp = System.otp_release()
      table = systems_table(otp, %{"libssl.so.3" => ["OPENSSL_3.0.0"], "libz.so.1" => []})
      doc = %{"format" => 1, "systems" => table} |> :json.encode() |> IO.iodata_to_binary()
      sha = Fixture.systems(doc)
      roots = device_root(dir)

      build =
        f
        |> publish_app(dir, :demo_ssl, "1.0.0",
          priv: [{"priv/demo.so", elf_header(64, host_machine(opts))}]
        )
        |> native_for("2.1.0", otp, %{"libssl.so.3" => ["OPENSSL_3.0.0"]})

      # The host's target rule: the table makes this build match 2.2.0.
      assert Precompiled.Match.target_reason(
               "nerves_system_rpi4",
               build["build"],
               {"nerves_system_rpi4", "2.2.0"},
               %{systems: table}
             ) == :ok

      env = %{opts[:env] | system: {"nerves_system_rpi4", "2.2.0"}}
      opts = Keyword.merge(opts, env: env, lib_roots: roots)

      # Without the table the build for 2.1.0 is never planned.
      Fixture.publish(f, %{"demo_ssl" => manifest(%{"1.0.0" => [build]})})

      assert {:error, {:no_build, "demo_ssl", "built for nerves_system_rpi4 2.1.0, " <> _}} =
               Precompiled.install(:demo_ssl, opts)

      Fixture.publish(f, %{"demo_ssl" => manifest(%{"1.0.0" => [build]})},
        batch_extra: %{"systems" => sha}
      )

      :ok = Store.ensure_root(opts[:dir])
      before = snapshot(opts)

      assert {:error, {:libs, :demo_ssl, %Precompiled.Reason{} = reason}} =
               Precompiled.install(:demo_ssl, opts)

      assert {reason.code, reason.args} == {:needed_lib_missing, ["libssl.so.3"]}
      assert reason.text == "libssl.so.3 missing on target"
      assert snapshot(opts) == before

      # The install's record has the miss, coded, for Precompiled.report/1.
      assert {:ok, %{"lines" => [line]}} = Precompiled.Device.Outcome.read(opts[:dir])

      assert %{
               "name" => "demo_ssl",
               "status" => "miss",
               "reason_code" => "needed_lib_missing",
               "reason_args" => ["libssl.so.3"]
             } = line

      # The report built from that miss carries the code.
      payload = Precompiled.Report.payload(report_where(:demo_ssl), report_of(reason), nil)

      assert [
               %{
                 "name" => "demo_ssl",
                 "status" => "miss",
                 "reason_code" => "needed_lib_missing",
                 "reason_args" => ["libssl.so.3"],
                 "reason" => "libssl.so.3 missing on target"
               }
             ] = payload["lines"]
    end

    test "the device's libraries are checked for an exact-release native build too", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      otp = System.otp_release()
      roots = device_root(dir)

      build =
        f
        |> publish_app(dir, :demo_zv, "1.0.0",
          priv: [{"priv/demo.so", elf_header(64, host_machine(opts))}]
        )
        |> native_for("2.2.0", otp, %{"libz.so.1" => ["ZLIB_1.2.9", "ZLIB_9.9"]})

      Fixture.publish(f, %{"demo_zv" => manifest(%{"1.0.0" => [build]})})
      env = %{opts[:env] | system: {"nerves_system_rpi4", "2.2.0"}}
      opts = Keyword.merge(opts, env: env, lib_roots: roots)
      :ok = Store.ensure_root(opts[:dir])
      before = snapshot(opts)

      assert {:error, {:libs, :demo_zv, %Precompiled.Reason{code: :symbol_version_missing} = r}} =
               Precompiled.install(:demo_zv, opts)

      assert r.args == ["libz.so.1", "ZLIB_9.9"]
      assert snapshot(opts) == before
    end

    test "a native build whose needs the device has installs; one with no elf is not checked",
         %{fixture: f, opts: opts, tmp_dir: dir} do
      otp = System.otp_release()
      roots = device_root(dir)
      so = [{"priv/demo.so", elf_header(64, host_machine(opts))}]

      ok =
        f
        |> publish_app(dir, :demo_zok, "1.0.0", priv: so)
        |> native_for("2.2.0", otp, %{"libz.so.1" => ["ZLIB_1.2.9", "GLIBC_PRIVATE"]})

      no_elf =
        f
        |> publish_app(dir, :demo_znoelf, "1.0.0", priv: so)
        |> native_for("2.2.0", otp, %{"libnothere.so.1" => []})
        |> update_in(["build"], &Map.delete(&1, "elf"))

      Fixture.publish(f, %{
        "demo_zok" => manifest(%{"1.0.0" => [ok]}),
        "demo_znoelf" => manifest(%{"1.0.0" => [no_elf]})
      })

      env = %{opts[:env] | system: {"nerves_system_rpi4", "2.2.0"}}
      opts = Keyword.merge(opts, env: env, lib_roots: roots)

      assert {:ok, [%Precompiled.Installed{app: :demo_zok}]} =
               Precompiled.install(:demo_zok, opts)

      assert {:ok, [%Precompiled.Installed{app: :demo_znoelf}]} =
               Precompiled.install(:demo_znoelf, opts)
    end

    test "a noexec store refuses a plan with a .so before any download", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build =
        publish_app(f, dir, :demo_so2, "1.0.0",
          priv: [{"priv/demo.so", elf_header(64, :aarch64)}]
        )

      Fixture.publish(f, %{"demo_so2" => manifest(%{"1.0.0" => [build]})})
      env = %{opts[:env] | mounts: [{"/", ["rw", "noexec"]}]}

      assert {:error, {:noexec, "/"}} =
               Precompiled.install(:demo_so2, Keyword.put(opts, :env, env))

      assert files_requested() == [app_sha(build)]
    end

    test "too big for max_bytes is refused before any download", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_d, "1.0.0")
      Fixture.publish(f, %{"demo_d" => manifest(%{"1.0.0" => [build]})})
      call = Keyword.put(opts, :quiet, false) ++ [max_bytes: 10]

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:error, {:too_big, needed, 10}} = Precompiled.install(:demo_d, call)
          send(self(), {:needed, needed})
        end)

      assert_received {:needed, needed}
      assert files_requested() == [app_sha(build)]
      kb = "#{round(needed / 1024)} KB"

      assert out =~
               "precompiled: not enough space: needs #{kb}, 0 KB free under the store limit " <>
                 "of 0 KB in #{opts[:dir]}; " <>
                 "largest: demo_d 1.0.0 (#{kb})\n"

      refute out =~ "{:too_big"
    end

    test "an optional dependency absent from the device is skipped, with one line", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      # demo_rustler has no build at all, as rustler has none for rpi4.
      rustler = publish_app(f, dir, :demo_rustler, "0.38.0")
      kino = publish_app(f, dir, :demo_kino, "0.19.1")

      top =
        publish_app(f, dir, :demo_axon, "0.9.0",
          deps: [demo_rustler: rustler, demo_kino: kino],
          optional: [:demo_rustler, :demo_kino]
        )

      Fixture.publish(f, %{
        "demo_kino" => manifest(%{"0.19.1" => [kino]}),
        "demo_axon" => manifest(%{"0.9.0" => [top]})
      })

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, [%{app: :demo_axon, role: :requested}]} =
                   Precompiled.install(:demo_axon, Keyword.put(opts, :quiet, false))
        end)

      assert out =~ "precompiled: demo_axon: skipped optional demo_rustler (not on this device)\n"
      assert out =~ "precompiled: demo_axon: skipped optional demo_kino (not on this device)\n"
      assert :code.is_loaded(DemoKino) == false
    end

    test "allowlist covers closure members", %{fixture: f, opts: opts, tmp_dir: dir} do
      dep = publish_app(f, dir, :demo_x, "1.0.0")
      top = publish_app(f, dir, :demo_y, "1.0.0", deps: [demo_x: dep])

      Fixture.publish(f, %{
        "demo_x" => manifest(%{"1.0.0" => [dep]}),
        "demo_y" => manifest(%{"1.0.0" => [top]})
      })

      put_device_env(allow: [:demo_y])
      assert {:error, {:not_allowed, :demo_x}} = Precompiled.install(:demo_y, opts)
    end

    test "the .app files read while planning are bounded and fetched once each", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      builds =
        for n <- 1..20 do
          publish_app(f, dir, :demo_many, "1.0.0",
            apps: [:not_in_this_firmware],
            description: ~c"d#{n}"
          )
        end

      Fixture.publish(f, %{"demo_many" => manifest(%{"1.0.0" => builds ++ builds})})

      assert {:error, {:no_build, "demo_many", _}} =
               Precompiled.install(:demo_many, opts ++ [max_closure: 2])

      requested = files_requested()
      assert length(requested) <= 8
      assert requested == Enum.uniq(requested)
    end

    test "idempotence and concurrency: two concurrent calls serialize", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_cc, "1.0.0")
      Fixture.publish(f, %{"demo_cc" => manifest(%{"1.0.0" => [build]})})

      results =
        Task.await_many(
          [
            Task.async(fn -> Precompiled.install(:demo_cc, opts) end),
            Task.async(fn -> Precompiled.install(:demo_cc, opts) end)
          ],
          30_000
        )

      assert Enum.sort(Enum.map(results, &elem(&1, 0))) == [:ok, :ok]
      assert [[], [%{app: :demo_cc}]] = results |> Enum.map(&elem(&1, 1)) |> Enum.sort()
      assert [%{app: :demo_cc, loaded?: true}] = Precompiled.list(store(opts))
    end

    test "a store dir spelled another way still finds what it loaded", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_m2, "1.0.0")
      Fixture.publish(f, %{"demo_m2" => manifest(%{"1.0.0" => [build]})})
      odd = Keyword.put(opts, :dir, Path.join([dir, "x", "..", "store"]) <> "/")
      File.mkdir_p!(Path.join(dir, "x"))

      assert {:ok, [_]} = Precompiled.install(:demo_m2, odd)
      assert [%{loaded?: true}] = Precompiled.list(store(opts))
      assert {:ok, []} = Precompiled.install(:demo_m2, opts)
      assert Store.remove(opts[:dir], :demo_m2) == {:error, {:in_use, :demo_m2}}
    end
  end

  describe "the document cache" do
    test "clean/1 empties it too, and says how many documents went", %{opts: opts} do
      :ok = Store.ensure_root(opts[:dir])
      docs = Store.documents_dir(opts[:dir])
      File.mkdir_p!(docs)

      for doc <- [:binary.copy("a", 2048), :binary.copy("b", 2048)],
          do: File.write!(Path.join(docs, Fixture.sha(doc)), doc)

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, result} = Precompiled.clean(dir: opts[:dir])
          assert result == %{removed: [], kept: [], bytes: 4096}
        end)

      assert out == "precompiled: cache cleaned, 0 removed, 2 documents (4 KB)\n"
      refute File.exists?(docs)

      out = ExUnit.CaptureIO.capture_io(fn -> Precompiled.clean(dir: opts[:dir]) end)
      assert out == "precompiled: cache cleaned, 0 removed (0 KB)\n"
    end

    test "a call keeps the manifests and the systems table; the next reads them from the store",
         %{fixture: f, opts: opts, tmp_dir: dir} do
      {systems, _doc} = rpi4_systems()
      build = publish_app(f, dir, :demo_dc, "1.0.0")

      # "content": [] signs by-sha paths in, as the portal does.
      Fixture.publish(f, %{"demo_dc" => manifest(%{"1.0.0" => [build]})},
        batch_extra: %{"systems" => systems, "content" => []}
      )

      opts = on_rpi4(opts)
      sha = manifest_sha("demo_dc")

      assert {:ok, [%{from_cache?: false}]} = Precompiled.install(:demo_dc, opts)

      assert documents_requested() == [
               "/precompiled/systems/by-sha/#{systems}.json",
               "/precompiled/manifests/by-sha/#{sha}.json"
             ]

      assert documents(opts) == Enum.sort([sha, systems])
      assert :ok = Precompiled.uninstall(:demo_dc, store(opts))
      Fixture.clear_requests()

      assert {:ok, [%{from_cache?: true}]} = Precompiled.install(:demo_dc, opts)
      assert documents_requested() == []
      assert files_requested() == []
      assert apply(DemoDc, :hello, []) == :hello
    end

    test "a manifest fetched by its name is kept by the sha the batch names", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_dn, "1.0.0")
      Fixture.publish(f, %{"demo_dn" => manifest(%{"1.0.0" => [build]})})

      assert {:ok, [_]} = Precompiled.install(:demo_dn, opts)
      assert documents_requested() == ["/precompiled/manifests/demo_dn.json"]
      assert documents(opts) == [manifest_sha("demo_dn")]
    end

    test "a failed install keeps the documents it verified", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_fk, "1.0.0")
      [beam | _] = Enum.filter(build["ebin"], &String.ends_with?(&1["path"], ".beam"))
      Fixture.put_in_map(:files, beam["sha256"], "tampered")
      Fixture.publish(f, %{"demo_fk" => manifest(%{"1.0.0" => [build]})})

      assert {:error, {:fetch, "demo_fk", _}} = Precompiled.install(:demo_fk, opts)
      assert documents(opts) == [manifest_sha("demo_fk")]
    end

    test "a staging that runs out of space empties the document cache and tries once more", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_ns, "1.0.0")
      Fixture.publish(f, %{"demo_ns" => manifest(%{"1.0.0" => [build]})})
      docs = seed_documents(opts, 3)
      test = self()

      # A /data that the kept documents fill: staging has no room while
      # any document is left, and writes a partial file first.
      full = fn config, app, entry, staging, o ->
        send(test, {:staged, staging})

        if match?({:ok, [_ | _]}, File.ls(docs)) do
          File.write!(Path.join(staging, "partial"), "x")
          {:fail, "install failed: no space left on device"}
        else
          Precompiled.Fetch.stage_verified(config, app, entry, staging, o)
        end
      end

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, [%{app: :demo_ns}]} =
                   Precompiled.install(:demo_ns, Keyword.merge(opts, stage: full, quiet: false))
        end)

      assert_received {:staged, first}
      assert_received {:staged, second}
      refute_received {:staged, _}
      assert first != second
      assert out =~ "precompiled: no space left while staging; emptied the document cache (12 KB)"
      # The disk is tight: this call keeps no documents either.
      assert documents(opts) == []
    end

    test "a full disk with no documents to free fails at once, as before", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_nf, "1.0.0")
      Fixture.publish(f, %{"demo_nf" => manifest(%{"1.0.0" => [build]})})
      test = self()

      full = fn _config, _app, _entry, staging, _o ->
        send(test, {:staged, staging})
        {:fail, "install failed: no space left on device"}
      end

      assert {:error, {:enospc, _}} =
               Precompiled.install(:demo_nf, opts ++ [stage: full, max_document_bytes: 0])

      assert_received {:staged, _}
      refute_received {:staged, _}

      # Documents freed but still no room: one more try, then the error.
      seed_documents(opts, 1)
      assert {:error, {:enospc, _}} = Precompiled.install(:demo_nf, opts ++ [stage: full])
      assert_received {:staged, _}
      assert_received {:staged, _}
      refute_received {:staged, _}
      assert documents(opts) == []
    end

    test "the full-disk retry removes only .documents and the failed staging", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      a = publish_app(f, dir, :demo_k1, "1.0.0")
      b = publish_app(f, dir, :demo_k2, "1.0.0")
      c = publish_app(f, dir, :demo_k3, "1.0.0")

      Fixture.publish(f, %{
        "demo_k1" => manifest(%{"1.0.0" => [a]}),
        "demo_k2" => manifest(%{"1.0.0" => [b]}),
        "demo_k3" => manifest(%{"1.0.0" => [c]})
      })

      # demo_k1 installed and loaded, demo_k2 in the store and not loaded.
      assert {:ok, [_]} = Precompiled.install(:demo_k1, opts)
      assert {:ok, [_]} = Precompiled.install(:demo_k2, opts)
      assert :ok = Precompiled.uninstall(:demo_k2, store(opts))
      docs = seed_documents(opts, 3)
      root = opts[:dir]
      before = store_tree(root, [".documents", ".staging", ".last-install.json"])
      assert Map.has_key?(before, ".trust")
      assert Enum.any?(Map.keys(before), &String.starts_with?(&1, "demo_k1-1.0.0/"))
      assert Enum.any?(Map.keys(before), &String.starts_with?(&1, "demo_k2-1.0.0/"))
      test = self()

      full = fn config, app, entry, staging, o ->
        send(test, {:staged, staging})

        if match?({:ok, [_ | _]}, File.ls(docs)) do
          File.write!(Path.join(staging, "partial"), "x")
          {:fail, "install failed: no space left on device"}
        else
          Precompiled.Fetch.stage_verified(config, app, entry, staging, o)
        end
      end

      assert {:ok, [%{app: :demo_k3}]} = Precompiled.install(:demo_k3, opts ++ [stage: full])
      assert_received {:staged, first}
      refute File.exists?(first)
      after_ = store_tree(root, [".documents", ".staging", ".last-install.json", "demo_k3-1.0.0"])
      trust? = &String.starts_with?(&1, ".trust")
      # Every entry byte for byte as before; .trust keeps every name (its
      # files may be rewritten with the same bytes on a 304).
      assert Map.reject(after_, fn {k, _} -> trust?.(k) end) ==
               Map.reject(before, fn {k, _} -> trust?.(k) end)

      assert Enum.filter(Map.keys(after_), trust?) == Enum.filter(Map.keys(before), trust?)
      assert Enum.sort(for(e <- Store.list(root), do: e.app)) == [:demo_k1, :demo_k2, :demo_k3]
    end

    test "the failed staging is removed before the second try", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_nr, "1.0.0")
      Fixture.publish(f, %{"demo_nr" => manifest(%{"1.0.0" => [build]})})
      docs = seed_documents(opts, 1)

      # The stage runs in this process: the process dictionary carries
      # the first try's staging dir to the second.
      full = fn config, app, entry, staging, o ->
        if match?({:ok, [_ | _]}, File.ls(docs)) do
          File.write!(Path.join(staging, "partial"), "x")
          Process.put(:first_staging, staging)
          {:fail, "install failed: no space left on device"}
        else
          Process.put(:first_left?, File.exists?(Process.get(:first_staging)))
          Precompiled.Fetch.stage_verified(config, app, entry, staging, o)
        end
      end

      assert {:ok, [_]} = Precompiled.install(:demo_nr, opts ++ [stage: full])
      assert Process.get(:first_left?) == false
    end

    test "a tampered copy of a manifest is never used: it is fetched and replaced", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      real = publish_app(f, dir, :demo_tm, "1.0.0")
      evil = publish_app(f, dir, :demo_tm, "6.6.6")
      Fixture.publish(f, %{"demo_tm" => manifest(%{"1.0.0" => [real]})})
      sha = manifest_sha("demo_tm")
      true_bytes = Fixture.get(:manifests)["demo_tm"]

      tampered =
        %{"format" => 3}
        |> Map.merge(manifest(%{"6.6.6" => [evil]}))
        |> :json.encode()
        |> IO.iodata_to_binary()

      :ok = Store.ensure_root(opts[:dir])
      File.mkdir_p!(Store.documents_dir(opts[:dir]))
      File.write!(Path.join(Store.documents_dir(opts[:dir]), sha), tampered)

      assert {:ok, [%{app: :demo_tm, version: "1.0.0"}]} = Precompiled.install(:demo_tm, opts)
      assert documents_requested() == ["/precompiled/manifests/demo_tm.json"]
      assert File.read!(Path.join(Store.documents_dir(opts[:dir]), sha)) == true_bytes
    end

    test "a corrupt, unreadable or linked copy is removed and fetched again", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      {systems, doc} = rpi4_systems()
      a = publish_app(f, dir, :demo_ca, "1.0.0")
      b = publish_app(f, dir, :demo_cb, "1.0.0")

      Fixture.publish(
        f,
        %{"demo_ca" => manifest(%{"1.0.0" => [a]}), "demo_cb" => manifest(%{"1.0.0" => [b]})},
        batch_extra: %{"systems" => systems}
      )

      opts = on_rpi4(opts)
      :ok = Store.ensure_root(opts[:dir])
      docs = Store.documents_dir(opts[:dir])
      File.mkdir_p!(docs)
      # Cut short, a directory, and a link to a file with the right bytes.
      File.write!(Path.join(docs, systems), binary_part(doc, 0, 10))
      File.mkdir_p!(Path.join([docs, manifest_sha("demo_ca"), "x"]))
      elsewhere = Path.join(dir, "elsewhere.json")
      File.write!(elsewhere, Fixture.get(:manifests)["demo_cb"])
      File.ln_s!(elsewhere, Path.join(docs, manifest_sha("demo_cb")))

      assert {:ok, [_, _]} = Precompiled.install([:demo_ca, :demo_cb], opts)
      assert length(documents_requested()) == 3

      for name <- [systems, manifest_sha("demo_ca"), manifest_sha("demo_cb")] do
        path = Path.join(docs, name)
        assert {:ok, %File.Stat{type: :regular}} = File.lstat(path)
        assert Fixture.sha(File.read!(path)) == name
      end

      assert File.read!(elsewhere) == Fixture.get(:manifests)["demo_cb"]
    end

    test "only a file named by its sha256 is read; any other name is swept", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_wn, "1.0.0")
      Fixture.publish(f, %{"demo_wn" => manifest(%{"1.0.0" => [build]})})
      sha = manifest_sha("demo_wn")
      bytes = Fixture.get(:manifests)["demo_wn"]
      :ok = Store.ensure_root(opts[:dir])
      docs = Store.documents_dir(opts[:dir])
      File.mkdir_p!(docs)

      for name <- [String.upcase(sha), sha <> ".json", "demo_wn"],
          do: File.write!(Path.join(docs, name), bytes)

      assert {:ok, [_]} = Precompiled.install(:demo_wn, opts)
      assert documents_requested() == ["/precompiled/manifests/demo_wn.json"]
      assert documents(opts) == [sha]
    end

    test "the cache keeps max_document_bytes, least recently used first; 0 keeps none", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      a = publish_app(f, dir, :demo_ea, "1.0.0")
      b = publish_app(f, dir, :demo_eb, "1.0.0")

      Fixture.publish(f, %{
        "demo_ea" => manifest(%{"1.0.0" => [a]}),
        "demo_eb" => manifest(%{"1.0.0" => [b]})
      })

      size = &byte_size(Fixture.get(:manifests)[&1])
      bound = max(size.("demo_ea"), size.("demo_eb"))
      opts = Keyword.put(opts, :max_document_bytes, bound)

      assert {:ok, [_]} = Precompiled.install(:demo_ea, opts)
      assert documents(opts) == [manifest_sha("demo_ea")]
      # One second apart: the cache orders by mtime.
      File.touch!(
        Path.join(Store.documents_dir(opts[:dir]), manifest_sha("demo_ea")),
        System.os_time(:second) - 60
      )

      assert {:ok, [_]} = Precompiled.install(:demo_eb, opts)
      assert documents(opts) == [manifest_sha("demo_eb")]

      assert :ok = Precompiled.uninstall(:demo_eb, store(opts))
      Fixture.clear_requests()
      assert {:ok, [_]} = Precompiled.install(:demo_eb, Keyword.put(opts, :max_document_bytes, 0))
      assert documents_requested() == ["/precompiled/manifests/demo_eb.json"]
      assert documents(opts) == []
    end

    test "max_document_bytes is a size, also from the firmware's :device config", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      for bad <- [-1, 1.5, "32"] do
        assert {:error, {:bad_option, :max_document_bytes}} =
                 Precompiled.install(:demo_x, Keyword.put(opts, :max_document_bytes, bad))
      end

      build = publish_app(f, dir, :demo_dk, "1.0.0")
      Fixture.publish(f, %{"demo_dk" => manifest(%{"1.0.0" => [build]})})
      Application.put_env(:precompiled, :device, max_document_bytes: 0)
      on_exit(fn -> Application.delete_env(:precompiled, :device) end)

      assert {:ok, [_]} = Precompiled.install(:demo_dk, opts)
      assert documents(opts) == []
    end

    test "concurrent calls: the second reads what the first kept, whole", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      {systems, _doc} = rpi4_systems()
      a = publish_app(f, dir, :demo_c1, "1.0.0")
      b = publish_app(f, dir, :demo_c2, "1.0.0")

      Fixture.publish(
        f,
        %{"demo_c1" => manifest(%{"1.0.0" => [a]}), "demo_c2" => manifest(%{"1.0.0" => [b]})},
        batch_extra: %{"systems" => systems}
      )

      opts = on_rpi4(opts)

      results =
        Task.await_many(
          [
            Task.async(fn -> Precompiled.install(:demo_c1, opts) end),
            Task.async(fn -> Precompiled.install(:demo_c2, opts) end)
          ],
          30_000
        )

      assert [{:ok, [_]}, {:ok, [_]}] = results
      assert Fixture.requests_to("/precompiled/systems/by-sha/#{systems}.json") == 1

      assert documents(opts) ==
               Enum.sort([systems, manifest_sha("demo_c1"), manifest_sha("demo_c2")])

      for name <- documents(opts),
          do:
            assert(
              Fixture.sha(File.read!(Path.join(Store.documents_dir(opts[:dir]), name))) == name
            )
    end

    test "a dry run reads the cache and writes nothing to it", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_dd, "1.0.0")
      Fixture.publish(f, %{"demo_dd" => manifest(%{"1.0.0" => [build]})})
      dry = Keyword.put(opts, :dry_run, true)

      assert {:ok, %Precompiled.Plan{}} = Precompiled.install(:demo_dd, dry)
      assert documents_requested() == ["/precompiled/manifests/demo_dd.json"]
      refute File.exists?(Store.documents_dir(opts[:dir]))

      assert {:ok, [_]} = Precompiled.install(:demo_dd, opts)
      assert :ok = Precompiled.uninstall(:demo_dd, store(opts))
      copy = Path.join(Store.documents_dir(opts[:dir]), manifest_sha("demo_dd"))
      File.touch!(copy, 1_000_000_000)
      Fixture.clear_requests()

      assert {:ok, %Precompiled.Plan{installs: [_]}} = Precompiled.install(:demo_dd, dry)
      assert documents_requested() == []
      assert File.lstat!(copy, time: :posix).mtime == 1_000_000_000
    end

    test "with the source down, a batch still valid and the kept manifest install a cached build",
         %{fixture: f, opts: opts, tmp_dir: dir} do
      build = publish_app(f, dir, :demo_sd, "1.0.0")
      Fixture.publish(f, %{"demo_sd" => manifest(%{"1.0.0" => [build]})})
      opts = Keyword.put(opts, :fetch_retry_waits_ms, [])
      assert {:ok, [_]} = Precompiled.install(:demo_sd, opts)
      assert :ok = Precompiled.uninstall(:demo_sd, store(opts))
      stop_supervised!({Precompiled.TestServer, Precompiled.TestServer.port()})

      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok, [%{from_cache?: true}]} = Precompiled.install(:demo_sd, opts)
        assert :ok = Precompiled.uninstall(:demo_sd, store(opts))

        # Without the kept manifest the call cannot plan, as before.
        assert {:error, {:no_build, "demo_sd", _}} =
                 Precompiled.install(:demo_sd, Keyword.put(opts, :max_document_bytes, 0))
      end)
    end

    test "with the source down and the kept batch expired, kept documents install nothing", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_sx, "1.0.0")
      now = DateTime.utc_now()
      expires = DateTime.add(now, 3)

      Fixture.publish(f, %{"demo_sx" => manifest(%{"1.0.0" => [build]})},
        issued: now |> DateTime.add(-10) |> DateTime.to_iso8601(),
        expires: DateTime.to_iso8601(expires)
      )

      opts = Keyword.merge(opts, fetch_retry_waits_ms: [], clock_synchronized?: fn -> true end)
      assert {:ok, [_]} = Precompiled.install(:demo_sx, opts)
      assert :ok = Precompiled.uninstall(:demo_sx, store(opts))
      assert documents(opts) == [manifest_sha("demo_sx")]
      stop_supervised!({Precompiled.TestServer, Precompiled.TestServer.port()})
      Process.sleep(max(0, DateTime.diff(expires, DateTime.utc_now(), :millisecond)) + 1_100)

      out =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          assert {:error, {:batch, why}} = Precompiled.install(:demo_sx, opts)
          send(self(), {:why, why})
        end)

      assert_received {:why, why}
      assert why =~ "expired"
      refute out =~ "using the cached batch"
      # The kept manifest and the build are still there; nothing loaded.
      assert documents(opts) == [manifest_sha("demo_sx")]
      assert [%{app: :demo_sx, loaded?: false}] = Precompiled.list(store(opts))
      refute List.keymember?(Application.loaded_applications(), :demo_sx, 0)
    end

    test "a dry run never follows a link under a sha name", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_dl, "1.0.0")
      Fixture.publish(f, %{"demo_dl" => manifest(%{"1.0.0" => [build]})})
      :ok = Store.ensure_root(opts[:dir])
      docs = Store.documents_dir(opts[:dir])
      File.mkdir_p!(docs)
      # No sweep in a dry run: only the read itself stands between the
      # link and the plan.
      elsewhere = Path.join(dir, "elsewhere.json")
      File.write!(elsewhere, Fixture.get(:manifests)["demo_dl"])
      File.ln_s!(elsewhere, Path.join(docs, manifest_sha("demo_dl")))

      assert {:ok, %Precompiled.Plan{}} =
               Precompiled.install(:demo_dl, Keyword.put(opts, :dry_run, true))

      assert documents_requested() == ["/precompiled/manifests/demo_dl.json"]
    end

    @tag :non_root
    test "a document write that fails leaves the install as it was", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_ro, "1.0.0")
      Fixture.publish(f, %{"demo_ro" => manifest(%{"1.0.0" => [build]})})
      :ok = Store.ensure_root(opts[:dir])
      docs = Store.documents_dir(opts[:dir])
      File.mkdir_p!(docs)
      File.chmod!(docs, 0o500)
      on_exit(fn -> File.chmod(docs, 0o700) end)

      assert {:ok, [%{app: :demo_ro}]} = Precompiled.install(:demo_ro, opts)
      assert File.ls!(docs) == []
      assert apply(DemoRo, :hello, []) == :hello
    end

    test "a bundle install neither reads nor writes the cache", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_bo, "1.0.0")

      bundle =
        write_bundle!(f, dir, %{"demo_bo" => manifest(%{"1.0.0" => [build]})}, offline: true)

      sha = manifest_sha("demo_bo")
      :ok = Store.ensure_root(opts[:dir])
      docs = Store.documents_dir(opts[:dir])
      File.mkdir_p!(docs)
      # A copy the bundle install must not read, nor remove.
      File.write!(Path.join(docs, sha), "not the manifest")
      opts = Keyword.put(opts, :source, "file://" <> bundle)

      assert {:ok, [%{app: :demo_bo}]} = Precompiled.install(:demo_bo, opts)
      assert Fixture.requests() == []
      assert File.read!(Path.join(docs, sha)) == "not the manifest"

      File.rm_rf!(docs)
      assert :ok = Precompiled.uninstall(:demo_bo, store(opts))
      assert {:ok, [_]} = Precompiled.install(:demo_bo, opts)
      refute File.exists?(docs)
    end
  end

  describe "what a call moved" do
    test "each call says what it downloaded and what it reused, and records it", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      {systems, doc} = rpi4_systems()
      build = publish_app(f, dir, :demo_tr, "1.0.0")

      Fixture.publish(f, %{"demo_tr" => manifest(%{"1.0.0" => [build]})},
        batch_extra: %{"systems" => systems, "content" => []}
      )

      opts = opts |> on_rpi4() |> Keyword.put(:quiet, false)
      documents = byte_size(Fixture.get(:manifests)["demo_tr"]) + byte_size(doc)
      files = Enum.sum(for e <- build["ebin"] ++ build["priv"], do: e["size"])
      app = Enum.find(build["ebin"], &String.ends_with?(&1["path"], ".app"))["size"]
      # The root, the signing key list and the batch are documents too,
      # though never kept here.
      metadata = served_bytes(:root) + served_bytes(:signing_keys) + served_bytes(:batch)

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, [_]} = Precompiled.install(:demo_tr, opts)
        end)

      first = %{
        documents: %{fetched: metadata + documents, reused: 0},
        files: %{fetched: app + files, reused: 0}
      }

      assert recorded_transfer(opts) == first
      assert last_line(out) == Precompiled.Device.Output.transfer(first)

      assert :ok = Precompiled.uninstall(:demo_tr, store(opts) ++ [quiet: true])

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, [%{from_cache?: true}]} = Precompiled.install(:demo_tr, opts)
        end)

      # The batch answers 304 and the root is not due: nothing comes over
      # the network. The .app is read from the store while planning, and
      # the whole build when it installs.
      again = %{
        documents: %{fetched: 0, reused: documents},
        files: %{fetched: 0, reused: app + files}
      }

      assert recorded_transfer(opts) == again
      assert last_line(out) == Precompiled.Device.Output.transfer(again)
      # Reused is what the first call fetched, but the root and the batch.
      assert again.files.reused == first.files.fetched
      assert again.documents.reused == first.documents.fetched - metadata
    end

    test "a call that finds no build still says what it downloaded", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_tn, "1.0.0", apps: [:not_in_this_firmware])
      Fixture.publish(f, %{"demo_tn" => manifest(%{"1.0.0" => [build]})})

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:error, {:no_build, "demo_tn", _}} =
                   Precompiled.install(:demo_tn, Keyword.put(opts, :quiet, false))
        end)

      assert [transfer, no] = out |> String.split("\n", trim: true) |> Enum.take(-2)
      assert transfer =~ ~r/\Aprecompiled: downloaded \d+ KB \(documents \d+ KB, files \d+ KB\)/
      assert no =~ ~r/\Aprecompiled: demo_tn +NO/
      assert %{documents: %{fetched: fetched}} = recorded_transfer(opts)
      assert fetched >= byte_size(Fixture.get(:manifests)["demo_tn"])
    end

    test "a dry run's plan says what it moved", %{fixture: f, opts: opts, tmp_dir: dir} do
      build = publish_app(f, dir, :demo_tp, "1.0.0")
      Fixture.publish(f, %{"demo_tp" => manifest(%{"1.0.0" => [build]})})
      app = Enum.find(build["ebin"], &String.ends_with?(&1["path"], ".app"))["size"]
      manifest = byte_size(Fixture.get(:manifests)["demo_tp"])

      assert {:ok, %Precompiled.Plan{transfer: transfer}} =
               Precompiled.install(:demo_tp, Keyword.put(opts, :dry_run, true))

      assert transfer == %{
               documents: %{
                 fetched:
                   served_bytes(:root) + served_bytes(:signing_keys) + served_bytes(:batch) +
                     manifest,
                 reused: 0
               },
               files: %{fetched: app, reused: 0}
             }
    end

    test "a refused batch still says what the call downloaded", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_rb, "1.0.0")
      Fixture.publish(f, %{"demo_rb" => manifest(%{"1.0.0" => [build]})}, ago(7200, 3600))
      call = Keyword.merge(opts, quiet: false, clock_synchronized?: fn -> true end)

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:error, {:batch, _}} = Precompiled.install(:demo_rb, call)
        end)

      transfer = %{
        documents: %{
          fetched: served_bytes(:root) + served_bytes(:signing_keys) + served_bytes(:batch),
          reused: 0
        },
        files: %{fetched: 0, reused: 0}
      }

      assert out =~ Precompiled.Device.Output.transfer(transfer)
    end

    test "a call refused before it asks the source prints no download line", %{opts: opts} do
      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:error, {:already_present, :logger, _}} =
                   Precompiled.install(:logger, Keyword.put(opts, :quiet, false))
        end)

      refute out =~ "downloaded"
    end

    test "the report never sends what a call moved", %{fixture: f, opts: opts, tmp_dir: dir} do
      build = publish_app(f, dir, :demo_rp, "1.0.0")
      Fixture.publish(f, %{"demo_rp" => manifest(%{"1.0.0" => [build]})})
      assert {:ok, [_]} = Precompiled.install(:demo_rp, opts)
      {:ok, doc} = Precompiled.Device.Outcome.read(opts[:dir])
      assert Map.has_key?(doc, "transfer")
      body = Precompiled.Device.Outcome.payload(doc, nil)
      refute Map.has_key?(body, "transfer")
      refute body |> :json.encode() |> IO.iodata_to_binary() =~ "fetched"
    end

    test "a bundle install prints no download line and records none", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_tb, "1.0.0")

      bundle =
        write_bundle!(f, dir, %{"demo_tb" => manifest(%{"1.0.0" => [build]})}, offline: true)

      opts = Keyword.merge(opts, source: "file://" <> bundle, quiet: false)

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, %Precompiled.Plan{transfer: nil}} =
                   Precompiled.install(:demo_tb, Keyword.put(opts, :dry_run, true))

          assert {:ok, [_]} = Precompiled.install(:demo_tb, opts)
        end)

      refute out =~ "downloaded"
      assert {:ok, doc} = Precompiled.Device.Outcome.read(opts[:dir])
      refute Map.has_key?(doc, "transfer")
    end
  end

  describe "the activation reasons" do
    test "map to the documented reasons" do
      assert Precompiled.reason({:app_load_failed, :a, :bad}) ==
               {:start_failed, :a, {:load, :bad}}

      assert Precompiled.reason({:fetch, :a, "sha256 mismatch"}) ==
               {:fetch, "a", "sha256 mismatch"}

      assert {:internal, "code path " <> _} =
               Precompiled.reason({:code_path, "/x/ebin", :bad_directory})

      assert {:internal, _} = Precompiled.reason({:bad_option, :files})

      assert Precompiled.reason({:already_present, :a, "1.0.0"}) ==
               {:already_present, :a, "1.0.0"}

      assert Precompiled.reason({:internal, "boom"}) == {:internal, "boom"}
    end
  end

  describe "app_spec_fun" do
    test "a cached .app is used only when its bytes match the build", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_ap, "1.0.0")
      Fixture.publish(f, %{"demo_ap" => manifest(%{"1.0.0" => [build]})})
      assert {:ok, [_]} = Precompiled.install(:demo_ap, opts ++ [start: false])
      {:ok, config} = Source.config(opts)
      Fixture.clear_requests()

      assert {:ok, props} = Source.app_spec_fun(config).(build)
      assert props[:vsn] == ~c"1.0.0"
      assert files_requested() == []

      app = Path.join([opts[:dir], "demo_ap-1.0.0", "ebin", "demo_ap.app"])
      tampered = String.replace(File.read!(app), "kernel", "kernal")
      File.write!(app, tampered)

      assert {:ok, props} = Source.app_spec_fun(config).(build)
      assert :kernel in props[:applications]
      assert files_requested() == [app_sha(build)]
    end

    test "an .app whose bytes are not the build's is refused", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_bad_app, "1.0.0")
      Fixture.put_in_map(:files, app_sha(build), "{application, demo_bad_app, []}.")
      {:ok, config} = Source.config(opts)
      assert {:fail, why} = Source.app_spec_fun(config).(build)
      assert why =~ "mismatch"
    end
  end

  describe "file:// bundles" do
    test "a bundle with offline.json installs with no clock and no network", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_off, "1.0.0")

      bundle =
        write_bundle!(f, dir, %{"demo_off" => manifest(%{"1.0.0" => [build]})}, offline: true)

      opts =
        Keyword.merge(opts, source: "file://" <> bundle, clock_synchronized?: fn -> false end)

      assert {:ok, [%{app: :demo_off, batch_sequence: nil}]} =
               Precompiled.install(:demo_off, opts)

      assert Fixture.requests() == []
      assert [%{app: :demo_off, batch_sequence: nil}] = Precompiled.list(store(opts))

      prov =
        Path.join([opts[:dir], "demo_off-1.0.0", ".precompiled.json"])
        |> File.read!()
        |> :json.decode()

      assert prov["trust"] == "offline" and prov["offline_sequence"] == 1
      refute Map.has_key?(prov, "batch_sequence")
    end

    test "content origins in the bundle's batch are never asked", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_cdn, "1.0.0")

      bundle =
        write_bundle!(f, dir, %{"demo_cdn" => manifest(%{"1.0.0" => [build]})},
          batch_extra: %{"content" => [Fixture.base_url()]}
        )

      assert {:ok, [_]} =
               Precompiled.install(:demo_cdn, Keyword.put(opts, :source, "file://" <> bundle))

      assert Fixture.requests() == []

      batch = %{sequence: 1, manifests: %{}, content: ["https://cdn.invalid"]}
      {:ok, file} = Source.config(Keyword.put(opts, :source, "file://" <> bundle))
      assert %{content: [], by_sha: false} = Source.with_batch(file, batch)
      {:ok, net} = Source.config(opts)
      assert %{content: ["https://cdn.invalid"], by_sha: true} = Source.with_batch(net, batch)
    end

    test "the offline sequence never reaches the batch floor", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      online = publish_app(f, dir, :demo_on1, "1.0.0")
      Fixture.publish(f, %{"demo_on1" => manifest(%{"1.0.0" => [online]})}, sequence: 3)
      assert {:ok, [%{batch_sequence: 3}]} = Precompiled.install(:demo_on1, opts)
      [state] = Path.wildcard(Path.join([opts[:dir], ".trust", "*", "batch_floor"]))
      assert Precompiled.Trust.read_floor(Path.dirname(state)).sequence == 3
      cached = File.read!(Path.join(Path.dirname(state), "batch.json"))

      build = publish_app(f, dir, :demo_off2, "1.0.0")

      bundle =
        write_bundle!(f, dir, %{"demo_off2" => manifest(%{"1.0.0" => [build]})},
          offline: true,
          offline_sequence: 1_900_000_000,
          sequence: 4
        )

      assert {:ok, [_]} =
               Precompiled.install(:demo_off2, Keyword.put(opts, :source, "file://" <> bundle))

      assert Precompiled.Trust.read_floor(Path.dirname(state)).sequence == 3
      assert File.read!(Path.join(Path.dirname(state), "offline_state")) == "1900000000"
      assert File.read!(Path.join(Path.dirname(state), "batch.json")) == cached
    end

    test "a manifest the offline document does not name is refused", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      a = publish_app(f, dir, :demo_in, "1.0.0")
      b = publish_app(f, dir, :demo_out, "1.0.0")

      bundle =
        write_bundle!(
          f,
          dir,
          %{"demo_in" => manifest(%{"1.0.0" => [a]}), "demo_out" => manifest(%{"1.0.0" => [b]})},
          offline: true,
          offline_packages: ["demo_in"]
        )

      opts = Keyword.put(opts, :source, "file://" <> bundle)
      assert {:error, {:no_build, "demo_out", _}} = Precompiled.install(:demo_out, opts)
      assert {:ok, [_]} = Precompiled.install(:demo_in, opts)
    end

    test "a bundle manifest whose bytes changed is refused", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      a = publish_app(f, dir, :demo_tm, "1.0.0")
      bundle = write_bundle!(f, dir, %{"demo_tm" => manifest(%{"1.0.0" => [a]})}, offline: true)
      path = Path.join([bundle, "manifests", "demo_tm.json"])
      File.write!(path, File.read!(path) <> " ")

      assert {:error, {:no_build, "demo_tm", "manifest hash differs from batch"}} =
               Precompiled.install(:demo_tm, Keyword.put(opts, :source, "file://" <> bundle))
    end

    test "an expired shipped root still verifies an offline bundle, never an online batch", %{
      opts: opts,
      tmp_dir: dir
    } do
      f = Fixture.new(dir, offline_key: true, root_expires: "2020-01-01T00:00:00Z")
      build = publish_app(f, dir, :demo_exp, "1.0.0")
      packages = %{"demo_exp" => manifest(%{"1.0.0" => [build]})}
      opts = Keyword.put(opts, :root, f.root_path)

      assert {:error, {:batch, "root document at " <> _}} = Precompiled.install(:demo_exp, opts)

      bundle = write_bundle!(f, dir, packages, offline: true)

      assert {:ok, [_]} =
               Precompiled.install(:demo_exp, Keyword.put(opts, :source, "file://" <> bundle))
    end

    test "a bundle carrying the ceremony's split v2 installs from offline.json signed by its offline key",
         %{tmp_dir: dir} = ctx do
      f = Fixture.new(dir)
      [ra, rb, b1, offline] = for _ <- 1..4, do: new_key()
      root2 = Fixture.split_root_payload([ra, rb], [b1], [offline], Fixture.in_a_year(), 2)
      root2_env = Fixture.sign(root2, [f.root_key, ra], :root)
      build = publish_app(f, dir, :demo_split, "1.0.0")

      bundle =
        write_bundle!(f, dir, %{"demo_split" => manifest(%{"1.0.0" => [build]})},
          offline: true,
          offline_signers: [offline],
          root_env: root2_env
        )

      opts = Keyword.merge(ctx.opts, source: "file://" <> bundle, root: f.root_path)
      assert {:ok, [%{app: :demo_split}]} = Precompiled.install(:demo_split, opts)
    end

    test "a bundle's newer root brings the offline role to firmware that shipped without it",
         %{tmp_dir: dir} = ctx do
      f = Fixture.new(dir)
      assert f.offline_key == nil
      k2 = new_key()
      offline = new_key()
      root2 = Fixture.root_payload(k2.keyid, k2.public, Fixture.in_a_year(), 2, offline)
      root2_env = Fixture.sign(root2, [f.root_key, k2], :root)
      build = publish_app(f, dir, :demo_rot, "1.0.0")

      bundle =
        write_bundle!(f, dir, %{"demo_rot" => manifest(%{"1.0.0" => [build]})},
          offline: true,
          offline_signers: [offline],
          root_env: root2_env
        )

      opts = Keyword.merge(ctx.opts, source: "file://" <> bundle, root: f.root_path)
      assert {:ok, [%{app: :demo_rot}]} = Precompiled.install(:demo_rot, opts)
    end

    test "offline.json is read only as a plain file of the bundle", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_ln, "1.0.0")

      bundle =
        write_bundle!(f, dir, %{"demo_ln" => manifest(%{"1.0.0" => [build]})}, offline: true)

      real = Path.join(dir, "elsewhere.json")
      File.rename!(Path.join(bundle, "offline.json"), real)
      File.ln_s!(real, Path.join(bundle, "offline.json"))

      assert {:error, {:batch, "unsafe file URL"}} =
               Precompiled.install(:demo_ln, Keyword.put(opts, :source, "file://" <> bundle))
    end

    test "a bundle without offline.json is its online batch, expiry and all", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_nooff, "1.0.0")
      past = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.to_iso8601()
      issued = DateTime.utc_now() |> DateTime.add(-7200, :second) |> DateTime.to_iso8601()

      bundle =
        write_bundle!(f, dir, %{"demo_nooff" => manifest(%{"1.0.0" => [build]})},
          expires: past,
          issued: issued
        )

      assert {:error, {:batch, why}} =
               Precompiled.install(:demo_nooff, Keyword.put(opts, :source, "file://" <> bundle))

      assert why =~ "expired"
    end
  end

  describe "review fixes" do
    test "a store reached through a symlink: clean by the real path keeps what is loaded", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      real = Path.join(dir, "real")
      File.mkdir_p!(real)
      File.ln_s!(real, Path.join(dir, "data"))
      build = publish_app(f, dir, :demo_sym, "1.0.0")
      Fixture.publish(f, %{"demo_sym" => manifest(%{"1.0.0" => [build]})})
      linked = Keyword.put(opts, :dir, Path.join([dir, "data", "precompiled"]))
      on_exit(fn -> unload_all(linked) end)

      assert {:ok, [_]} = Precompiled.install(:demo_sym, linked)

      assert {:ok, %{removed: [], kept: [:demo_sym]}} =
               Precompiled.clean(dir: Path.join(real, "precompiled"), quiet: true)

      assert apply(DemoSym, :hello, []) == :hello
      assert [%{app: :demo_sym, loaded?: true}] = Precompiled.list(store(linked))

      assert [%{app: :demo_sym, loaded?: true}] =
               Precompiled.list(dir: Path.join(real, "precompiled"), quiet: true)
    end

    test "a stale cache is evicted before staging, so the download has room", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      old = publish_app(f, dir, :demo_stale, "1.0.0")
      new = publish_app(f, dir, :demo_fresh, "1.0.0")
      [beam | _] = Enum.filter(new["ebin"], &String.ends_with?(&1["path"], ".beam"))

      Fixture.publish(f, %{
        "demo_stale" => manifest(%{"1.0.0" => [old]}),
        "demo_fresh" => manifest(%{"1.0.0" => [new]})
      })

      assert {:ok, [_]} = Precompiled.install(:demo_stale, opts)
      assert :ok = Precompiled.uninstall(:demo_stale, store(opts))
      used = Store.used_bytes(opts[:dir])
      plan = Enum.sum(for e <- new["ebin"], do: e["size"])
      # A file that fails to verify: the stale entry is gone by then,
      # because eviction ran before anything was downloaded.
      Fixture.put_in_map(:files, beam["sha256"], "tampered")

      assert {:error, {:fetch, "demo_fresh", _}} =
               Precompiled.install(:demo_fresh, opts ++ [max_bytes: used + plan - 1])

      refute File.exists?(Path.join(opts[:dir], "demo_stale-1.0.0"))
      assert File.ls!(Path.join(opts[:dir], ".staging")) == []
    end

    test "a plan of 60% of max_bytes fits an empty store", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_sixty, "1.0.0")
      Fixture.publish(f, %{"demo_sixty" => manifest(%{"1.0.0" => [build]})})
      plan = Enum.sum(for e <- build["ebin"], do: e["size"])
      :ok = Store.ensure_root(opts[:dir])
      max = Store.used_bytes(opts[:dir]) + div(plan * 10, 6)

      assert {:ok, [_]} = Precompiled.install(:demo_sixty, opts ++ [max_bytes: max])
    end

    test "an offline bundle's expired root does not strand the online path", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      k2 = new_key()
      root2 = Fixture.root_payload(k2.keyid, k2.public, "2020-01-01T00:00:00Z", 2, f.offline_key)
      x1 = publish_app(f, dir, :demo_rx1, "1.0.0")
      x2 = publish_app(f, dir, :demo_rx2, "1.0.0")

      bundle =
        write_bundle!(f, dir, %{"demo_rx1" => manifest(%{"1.0.0" => [x1]})},
          offline: true,
          root_env: Fixture.sign(root2, [f.root_key, k2], :root)
        )

      assert {:ok, [%{app: :demo_rx1}]} =
               Precompiled.install(:demo_rx1, Keyword.put(opts, :source, "file://" <> bundle))

      # The offline path does not stand in for the online root check.
      assert Path.wildcard(Path.join([opts[:dir], ".trust", "**", "root_checked"])) == []

      # Online, the source serves a fresh root that chains from the
      # expired one; the batch verifies under the list its intermediate
      # role signs.
      k3 = new_key()
      root3 = Fixture.root_payload(k3.keyid, k3.public, Fixture.in_a_year(), 3)
      Fixture.serve_root(f, Fixture.sign(root3, [k2, k3], :root))

      Fixture.publish(f, %{"demo_rx2" => manifest(%{"1.0.0" => [x2]})}, sequence: 2)

      assert {:ok, [%{app: :demo_rx2}]} = Precompiled.install(:demo_rx2, opts)
    end

    test "a bundle is never gated on NTP: its batch's own expiry decides", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_bclk, "1.0.0")
      packages = %{"demo_bclk" => manifest(%{"1.0.0" => [build]})}
      plain = write_bundle!(f, Path.join(dir, "p"), packages)
      unset = [clock_synchronized?: fn -> false end]

      assert {:ok, [_]} =
               Precompiled.install(
                 :demo_bclk,
                 Keyword.put(opts, :source, "file://" <> plain) ++ unset
               )
    end

    test "a bundle install does not stand in for the online root check", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_bstamp, "1.0.0")
      plain = write_bundle!(f, dir, %{"demo_bstamp" => manifest(%{"1.0.0" => [build]})})

      assert {:ok, [_]} =
               Precompiled.install(:demo_bstamp, Keyword.put(opts, :source, "file://" <> plain))

      assert Path.wildcard(Path.join([opts[:dir], ".trust", "**", "root_checked"])) == []

      # The next online call checks the served root at once.
      Fixture.clear_requests()
      _ = Precompiled.install(:demo_bstamp_absent, opts)
      assert Enum.any?(Fixture.requests(), &String.ends_with?(&1.path, "/root.json"))
    end

    test "a native library listed under ebin is a malformed entry, refused before download", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_hide, "1.0.0", priv: [{"priv/x.so", "elf"}])
      build = %{build | "ebin" => build["ebin"] ++ build["priv"], "priv" => []}
      Fixture.publish(f, %{"demo_hide" => manifest(%{"1.0.0" => [build]})})

      assert {:error, {:no_build, "demo_hide", "malformed entry"}} =
               Precompiled.install(:demo_hide, opts)

      assert files_requested() == []
    end

    test "list/1 returns an error, never a silent empty list", %{opts: opts} do
      assert Precompiled.list(store(opts) ++ [bogus: 1]) == {:error, {:bad_option, :bogus}}
      assert Precompiled.list(store(opts)) == []
    end

    test "app_spec_fun reads the cache entries it is given, not the store", %{
      fixture: f,
      opts: opts,
      tmp_dir: dir
    } do
      build = publish_app(f, dir, :demo_ent, "1.0.0")
      Fixture.publish(f, %{"demo_ent" => manifest(%{"1.0.0" => [build]})})
      assert {:ok, [_]} = Precompiled.install(:demo_ent, opts ++ [start: false])
      entries = Store.list(opts[:dir])
      {:ok, config} = Source.config(Keyword.put(opts, :dir, Path.join(dir, "empty")))
      Fixture.clear_requests()

      assert {:ok, _} = Source.app_spec_fun(config, entries: entries).(build)
      assert files_requested() == []
    end

    test "a malformed :modules in a build's .app is refused while planning" do
      assert {:fail, "malformed ebin/demo_m.app"} =
               Source.parse_app(
                 ~s({application, demo_m, [{vsn, "1"}, {modules, [1]}]}.),
                 "demo_m"
               )

      assert {:ok, _} =
               Source.parse_app(~s({application, demo_m, [{vsn, "1"}, {modules, []}]}.), "demo_m")
    end
  end

  describe "output" do
    alias Precompiled.Device.Output

    test "the env line" do
      assert Output.env_line(env()) ==
               "precompiled: system nerves_system_rpi4 2.2.1, OTP 29, Elixir 1.20.3, aarch64"

      assert Output.env_line(env(system: nil)) ==
               "precompiled: system none (pure_elixir builds only), OTP 29, Elixir 1.20.3, aarch64"
    end

    test "lines and the summary" do
      assert Output.line("circuits_gpio 2.3.1", "PLAN", "nerves_system_rpi4 2.2.1, 198 KB") ==
               "precompiled: circuits_gpio 2.3.1   PLAN  nerves_system_rpi4 2.2.1, 198 KB"

      assert Output.summary(1, 202_752, 2100) == "precompiled: 1 installed, 198 KB, 2.1 s"
    end

    test "the transfer line" do
      transfer = %{
        documents: %{fetched: 2_516_582, reused: 184_320},
        files: %{fetched: 122_880, reused: 0}
      }

      assert Output.transfer(transfer) ==
               "precompiled: downloaded 2.5 MB (documents 2.4 MB, files 120 KB), " <>
                 "reused 180 KB from the cache (documents 180 KB, files 0 KB)"
    end

    test "the not-enough-space line" do
      largest = %{app: :evision, version: "1.1.0", bytes: 214_958_080}

      assert Output.too_big(226_501_678, 66_909_302, 67_108_864, "/data/precompiled", largest) ==
               "precompiled: not enough space: needs 216.0 MB, 63.8 MB free under the " <>
                 "store limit of 64.0 MB in /data/precompiled; largest: evision 1.1.0 (205.0 MB)"

      assert Output.too_big(2048, 0, 10, "/d", nil) ==
               "precompiled: not enough space: needs 2 KB, 0 KB free under the store " <>
                 "limit of 0 KB in /d"
    end
  end
end
