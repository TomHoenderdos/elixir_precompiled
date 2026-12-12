# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Mix.Tasks.Precompiled.BundleTest do
  # Installs load into this VM, so every test removes what it loaded on exit.
  use ExUnit.Case, async: false
  import Precompiled.DeviceFixture
  alias Mix.Tasks.Precompiled.Bundle
  alias Precompiled.Device.Source
  alias Precompiled.Fixture
  alias Precompiled.Trust

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # Other suites reset this app's env; the seams (env:, ...) need it.
    Application.put_env(:precompiled, :test_seams, true)
    start_supervised!(Precompiled.TestServer)
    Mix.shell(Mix.Shell.Process)
    store = [dir: Path.join(dir, "store"), quiet: true]

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      Fixture.corrupt_port(nil)

      for %{loaded?: true, app: app} <- Precompiled.list(store),
          do: Precompiled.uninstall(app, store ++ [force: true, cascade: true])
    end)

    %{store: store}
  end

  defp pure_args(f, out) do
    [
      "--out",
      out,
      "--pure",
      "--otp",
      Precompiled.OtpFloor.running_otp(),
      "--elixir",
      System.version(),
      "--source",
      Fixture.base_url(),
      "--root",
      f.root_path
    ]
  end

  defp new_key() do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    %{keyid: Fixture.sha(pub), public: pub, private: priv}
  end

  defp bundle_files(out), do: out |> Path.join("files") |> File.ls!() |> Enum.sort()

  defp shas(builds), do: builds |> Enum.flat_map(&(&1["ebin"] ++ &1["priv"])) |> shas_of()
  defp shas_of(entries), do: entries |> Enum.map(& &1["sha256"]) |> Enum.uniq() |> Enum.sort()

  defp info_lines() do
    receive_lines([])
  end

  defp receive_lines(acc) do
    receive do
      {:mix_shell, :info, [line]} -> receive_lines([line | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp payload(envelope_bytes) do
    %{"payload" => p} = :json.decode(envelope_bytes)
    Base.url_decode64!(p, padding: false)
  end

  # What `mix portal.precompiled.sign_offline --bundle DIR --key K --root R`
  # checks and writes (PRECOMPILED_API.md, "Offline bundles"), with the
  # fixture's throwaway offline key: the bundle's root.json has the payload
  # of `--root`, its batch.json verifies under its keys/signing.json, every
  # held manifest hashes to the batch's entry, and only the held manifests
  # are signed.
  defp sign_offline!(out, f) do
    trusted = File.read!(f.root_path)
    assert payload(File.read!(Path.join(out, "root.json"))) == payload(trusted)
    root = :json.decode(payload(trusted))

    assert {:ok, list} =
             Precompiled.Trust.SigningKeys.verify_signed(
               File.read!(Path.join([out, "keys", "signing.json"])),
               root
             )

    keys = Precompiled.Trust.SigningKeys.usable_signing_keys(list, root)

    assert {:ok, batch_bytes, _signers} =
             Precompiled.Trust.Envelope.verify(
               File.read!(Path.join(out, "batch.json")),
               Precompiled.Trust.Envelope.prefix(:batch),
               keys,
               1
             )

    batch = :json.decode(batch_bytes)
    refute File.exists?(Path.join(out, "offline.json"))

    held =
      for {name, sha} <- batch["manifests"],
          {:ok, bytes} <- [File.read(Path.join([out, "manifests", name <> ".json"]))],
          into: %{} do
        assert Fixture.sha(bytes) == sha, "#{name} does not match the batch"
        {name, sha}
      end

    assert held != %{}
    doc = Fixture.offline_document(f, held, sequence: System.os_time(:second))
    File.write!(Path.join(out, "offline.json"), doc)
    held
  end

  test "a bundle holds exactly what the plan needs and installs offline", %{
    tmp_dir: dir,
    store: store
  } do
    f = Fixture.new(dir)
    a = publish_app(f, dir, :bun_a, "1.0.0")
    other = publish_app(f, dir, :bun_other, "1.0.0")

    Fixture.publish(f, %{
      "bun_a" => manifest(%{"1.0.0" => [a]}),
      "bun_other" => manifest(%{"1.0.0" => [other]})
    })

    out = Path.join(dir, "bundle")
    Bundle.run(["bun_a" | pure_args(f, out)])

    assert File.read!(Path.join(out, "batch.json")) ==
             :json.encode(Fixture.get(:batch)) |> IO.iodata_to_binary()

    assert File.read!(Path.join(out, "root.json")) ==
             :json.encode(Fixture.get(:root)) |> IO.iodata_to_binary()

    assert File.read!(Path.join(out, "manifests/bun_a.json")) ==
             Fixture.get(:manifests)["bun_a"]

    refute File.exists?(Path.join(out, "manifests/bun_other.json"))
    assert bundle_files(out) == shas([a])
    refute File.exists?(Path.join(out, "offline.json"))

    # The list the batch verified under, byte for byte as served.
    list = File.read!(Path.join(out, "keys/signing.json"))
    assert list == Fixture.get(:signing_keys)
    root = :json.decode(payload(File.read!(f.root_path)))
    assert {:ok, %{version: 1}} = Trust.SigningKeys.verify_signed(list, root)

    assert out |> Path.join("**") |> Path.wildcard() |> Enum.reject(&File.dir?/1) |> length() ==
             4 + length(shas([a]))

    lines = info_lines()

    assert Enum.any?(
             lines,
             &(&1 =~ ~r/\Abundle: 1 packages, #{length(shas([a]))} files, \d+ KB in /)
           )

    assert Enum.any?(
             lines,
             &(&1 =~
                 "sign it: mix portal.precompiled.sign_offline --bundle #{out} --key <offline key>")
           )

    %{"payload" => p} = Fixture.get(:batch)
    issued = :json.decode(Base.url_decode64!(p, padding: false))["issued"]

    assert Enum.any?(
             lines,
             &(&1 =~ "issued #{issued}: sign within 24 h of issued")
           )

    Fixture.clear_requests()

    assert {:ok, [%{app: :bun_a}]} =
             Precompiled.install(
               :bun_a,
               store ++ [source: "file://" <> out, root: f.root_path, env: host_env()]
             )

    assert Fixture.requests() == []
  end

  test "a bundle signed offline is accepted by the offline path and installs with no network",
       %{tmp_dir: dir, store: store} do
    f = Fixture.new(dir, offline_key: true)
    dep = publish_app(f, dir, :bun_dep, "1.0.0")
    top = publish_app(f, dir, :bun_top, "2.0.0", deps: [bun_dep: dep])

    Fixture.publish(f, %{
      "bun_top" => manifest(%{"2.0.0" => [top]}),
      "bun_dep" => manifest(%{"1.0.0" => [dep]})
    })

    out = Path.join(dir, "bundle")
    Bundle.run(["bun_top" | pure_args(f, out)])

    # The closure: both packages' manifests and every file of both builds.
    assert bundle_files(out) == shas([top, dep])
    held = sign_offline!(out, f)
    assert Map.keys(held) |> Enum.sort() == ["bun_dep", "bun_top"]

    {:ok, config} =
      Source.config(
        source: "file://" <> out,
        root: f.root_path,
        dir: Path.join(dir, "verify"),
        home: Path.join(dir, "verify-trust")
      )

    {:ok, root} = Trust.load_root(config, offline: true)
    body = File.read!(Path.join(out, "offline.json"))
    assert {:ok, %{offline: true, manifests: ^held}} = Trust.verify_offline(config, root, body)

    Fixture.clear_requests()

    assert {:ok, installed} =
             Precompiled.install(
               :bun_top,
               store ++ [source: "file://" <> out, root: f.root_path, env: host_env()]
             )

    assert Enum.map(installed, & &1.app) == [:bun_dep, :bun_top]
    # Vouched for by the offline document, not the batch.
    assert Enum.all?(installed, &(&1.batch_sequence == nil))
    assert Fixture.requests() == []
  end

  test "the served root is bundled when it chains from --root", %{tmp_dir: dir, store: store} do
    f = Fixture.new(dir)
    _k2 = Fixture.rotate_root(f, version: 2)
    a = publish_app(f, dir, :bun_rot, "1.0.0")
    Fixture.publish(f, %{"bun_rot" => manifest(%{"1.0.0" => [a]})})

    out = Path.join(dir, "bundle")
    Bundle.run(["bun_rot" | pure_args(f, out)])

    bundled = File.read!(Path.join(out, "root.json"))
    assert bundled == :json.encode(Fixture.get(:root)) |> IO.iodata_to_binary()
    assert :json.decode(payload(bundled))["version"] == 2

    assert {:ok, [%{app: :bun_rot}]} =
             Precompiled.install(
               :bun_rot,
               store ++ [source: "file://" <> out, root: f.root_path, env: host_env()]
             )
  end

  # A walk fetches roots/{N}.json after root.json: the bundle still
  # carries the root in use, not the last document fetched.
  test "after a walk through roots/N, the served root is bundled", %{tmp_dir: dir} do
    f = Fixture.new(dir)
    [k2, k3] = for _ <- 1..2, do: new_key()

    v2 =
      Fixture.sign(
        Fixture.root_payload(k2.keyid, k2.public, Fixture.in_a_year(), 2),
        [f.root_key, k2],
        :root
      )

    v3 =
      Fixture.sign(
        Fixture.root_payload(k3.keyid, k3.public, Fixture.in_a_year(), 3),
        [f.root_key, k2, k3],
        :root
      )

    Fixture.serve_roots(f, %{2 => v2})
    Fixture.serve_root(f, v3)
    a = publish_app(f, dir, :bun_walk, "1.0.0")
    Fixture.publish(f, %{"bun_walk" => manifest(%{"1.0.0" => [a]})})

    out = Path.join(dir, "bundle")
    Bundle.run(["bun_walk" | pure_args(f, out)])

    bundled = File.read!(Path.join(out, "root.json"))
    assert bundled == :json.encode(v3) |> IO.iodata_to_binary()
    assert Fixture.requests_to("/precompiled/roots/2.json") == 1
  end

  test "a device report decides the present apps, and the env flags are ignored", %{
    tmp_dir: dir
  } do
    f = Fixture.new(dir)
    dep = publish_app(f, dir, :bun_rdep, "1.0.0")
    top = publish_app(f, dir, :bun_rtop, "1.0.0", deps: [bun_rdep: dep])

    Fixture.publish(f, %{
      "bun_rtop" => manifest(%{"1.0.0" => [top]}),
      "bun_rdep" => manifest(%{"1.0.0" => [dep]})
    })

    report = Path.join(dir, "report.json")

    File.write!(
      report,
      :json.encode(%{
        "format" => 1,
        "env" => %{
          "system" => :null,
          "platform" => :null,
          "arch" => :null,
          "otp" => System.otp_release(),
          "otp_full" => Precompiled.OtpFloor.running_otp(),
          "elixir" => System.version(),
          "cpu" => "aarch64-unknown-linux-gnu",
          "present" => %{
            "kernel" => "10.4",
            "stdlib" => "7.0",
            "elixir" => System.version(),
            "logger" => System.version(),
            "crypto" => "5.6",
            "bun_rdep" => "1.0.0"
          }
        },
        "plan" => %{"installs" => [], "present" => [], "warnings" => [], "bytes" => 0}
      })
    )

    out = Path.join(dir, "bundle")

    Bundle.run([
      "bun_rtop",
      "--out",
      out,
      "--device-report",
      report,
      "--system",
      "nerves_system_none@0.0.1",
      "--otp",
      "1",
      "--elixir",
      "0.0.1",
      "--source",
      Fixture.base_url(),
      "--root",
      f.root_path
    ])

    # bun_rdep 1.0.0 is on the device: only bun_rtop is bundled.
    assert bundle_files(out) == shas([top])
    refute File.exists?(Path.join(out, "manifests/bun_rdep.json"))
    assert File.regular?(Path.join(out, "manifests/bun_rtop.json"))
  end

  # The compiler boundaries (Precompiled.OtpFloor): the plan reads the
  # device's release as the device does. The build here was compiled on
  # this VM's release, before every shipped boundary on the releases CI
  # runs; a patch on the fixed line (`<fix>.1`) is past it.
  test "a full --otp past a compiler fix plans as the device would", %{tmp_dir: dir} do
    f = Fixture.new(dir)
    a = publish_app(f, dir, :bun_fl, "1.0.0")
    otp = System.otp_release()
    fix = hd(Precompiled.OtpFloor.builtin()[otp]).otp
    past = "#{fix}.1"
    Fixture.publish(f, %{"bun_fl" => manifest(%{"1.0.0" => [a]})})

    out = Path.join(dir, "bundle")
    args = pure_args(f, out)
    full = List.replace_at(args, Enum.find_index(args, &(&1 == "--otp")) + 1, past)
    built = Precompiled.OtpFloor.running_otp()

    line =
      Regex.escape(
        "built on OTP #{built}, before the compiler fix in #{fix}; running #{past}, with it"
      )

    assert_raise Mix.Error, ~r/bun_fl: #{line}/, fn -> Bundle.run(["bun_fl" | full]) end
    refute File.exists?(out)

    Bundle.run(["bun_fl" | args])
    assert bundle_files(out) == shas([a])
  end

  # The review's F6: a device report whose otp_full is null (a Mix release
  # has no OTP_VERSION) plans by the compiler application it names, never
  # as a release before every boundary; with neither, by nothing.
  test "a device report plans by the compiler it names, and an unknown one by nothing", %{
    tmp_dir: dir
  } do
    f = Fixture.new(dir)
    a = publish_app(f, dir, :bun_dr, "1.0.0")
    Fixture.publish(f, %{"bun_dr" => manifest(%{"1.0.0" => [a]})})
    otp = System.otp_release()
    fix = hd(Precompiled.OtpFloor.builtin()[otp])
    [series | _] = String.split(fix.compiler, ".")

    report = fn name, compiler ->
      path = Path.join(dir, name)

      env = %{
        "system" => :null,
        "otp" => otp,
        "otp_full" => :null,
        "compiler" => compiler,
        "elixir" => System.version(),
        "cpu" => "aarch64-unknown-linux-gnu",
        "present" => %{"kernel" => "10.4", "stdlib" => "7.0", "elixir" => System.version()}
      }

      File.write!(path, :json.encode(%{"format" => 1, "env" => env}))
      path
    end

    run = fn out, path ->
      Bundle.run([
        "bun_dr",
        "--out",
        out,
        "--device-report",
        path,
        "--source",
        Fixture.base_url(),
        "--root",
        f.root_path
      ])
    end

    with_fix = report.("with.json", fix.compiler)
    line = Regex.escape("before the compiler fix in #{fix.otp}; running compiler-#{fix.compiler}")

    assert_raise Mix.Error, ~r/bun_dr: .*#{line}, with it/, fn ->
      run.(Path.join(dir, "b1"), with_fix)
    end

    run.(Path.join(dir, "b2"), report.("before.json", "#{series}.0"))
    assert bundle_files(Path.join(dir, "b2")) == shas([a])

    assert_raise Mix.Error, ~r/bun_dr: .*running \?, not known whether with or before it/, fn ->
      run.(Path.join(dir, "b3"), report.("none.json", :null))
    end
  end

  test "an app the report has at another version is bundled", %{tmp_dir: dir} do
    f = Fixture.new(dir)
    a = publish_app(f, dir, :bun_v, "1.0.0")
    Fixture.publish(f, %{"bun_v" => manifest(%{"1.0.0" => [a]})})
    report = Path.join(dir, "report.json")

    File.write!(
      report,
      :json.encode(%{
        "format" => 1,
        "env" => %{
          "system" => %{"name" => "nerves_system_rpi4", "version" => "2.2.1"},
          "otp" => System.otp_release(),
          "otp_full" => Precompiled.OtpFloor.running_otp(),
          "elixir" => System.version(),
          "cpu" => "aarch64-unknown-linux-gnu",
          "present" => %{"kernel" => "10.4", "stdlib" => "7.0", "elixir" => System.version()}
        }
      })
    )

    out = Path.join(dir, "bundle")

    Bundle.run([
      "bun_v@~> 1.0",
      "--out",
      out,
      "--device-report",
      report,
      "--source",
      Fixture.base_url(),
      "--root",
      f.root_path
    ])

    assert bundle_files(out) == shas([a])
  end

  test "bytes that do not match the signed hashes are never written", %{tmp_dir: dir} do
    f = Fixture.new(dir)
    a = publish_app(f, dir, :bun_bad, "1.0.0")
    Fixture.publish(f, %{"bun_bad" => manifest(%{"1.0.0" => [a]})})
    out = Path.join(dir, "bundle")
    Fixture.corrupt_port(Precompiled.TestServer.port())

    assert_raise Mix.Error, fn -> Bundle.run(["bun_bad" | pure_args(f, out)]) end
    refute File.exists?(out)
    assert Path.wildcard(Path.join(dir, "bundle*")) == []
  end

  test "a batch that does not verify under --root is refused", %{tmp_dir: dir} do
    f = Fixture.new(dir)
    a = publish_app(f, dir, :bun_sig, "1.0.0")
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    stranger = %{keyid: Fixture.sha(pub), public: pub, private: priv}
    Fixture.publish(f, %{"bun_sig" => manifest(%{"1.0.0" => [a]})}, signers: [stranger])
    out = Path.join(dir, "bundle")

    assert_raise Mix.Error, ~r/batch/, fn -> Bundle.run(["bun_sig" | pure_args(f, out)]) end
    refute File.exists?(out)
  end

  test "a package with no build for the device is refused, naming why", %{tmp_dir: dir} do
    f = Fixture.new(dir)
    a = publish_app(f, dir, :bun_none, "1.0.0")
    Fixture.publish(f, %{"bun_none" => manifest(%{"1.0.0" => [a]})})
    out = Path.join(dir, "bundle")
    args = pure_args(f, out) |> List.replace_at(4, "26.0")

    assert_raise Mix.Error, ~r/bun_none/, fn -> Bundle.run(["bun_none" | args]) end
    refute File.exists?(out)
  end

  test "the options are checked before anything is fetched", %{tmp_dir: dir} do
    f = Fixture.new(dir)
    out = Path.join(dir, "bundle")
    Fixture.clear_requests()
    base = ["--otp", "29.1", "--elixir", "1.20.3", "--source", Fixture.base_url()]

    for {args, message} <- [
          {["bun_x", "--pure" | base], ~r/--out/},
          {["bun_x", "--out", out | base], ~r/--system NAME@VSN or --pure/},
          {["bun_x", "--out", out, "--pure", "--system", "nerves_system_rpi4@2.2.1" | base],
           ~r/--system NAME@VSN or --pure/},
          {["bun_x", "--out", out, "--system", "nerves_system_rpi4" | base], ~r/NAME@VSN/},
          {["--out", out, "--pure" | base], ~r/package/},
          {["Bad-Name", "--out", out, "--pure" | base], ~r/Bad-Name/},
          {["bun_x@not a version", "--out", out, "--pure" | base], ~r/bun_x@not a version/},
          {["bun_x", "--out", out, "--pure", "--bogus" | base], ~r/--bogus/},
          {["bun_x", "--out", out, "--pure", "--otp", "29.1"], ~r/--elixir/},
          {["bun_x", "--out", out, "--pure", "--otp", "29", "--elixir", "1.20.3"],
           ~r/--otp takes the device's full OTP release \(29\.2\), got 29/},
          {["bun_x", "--out", out, "--device-report", Path.join(dir, "missing.json")],
           ~r/missing\.json/}
        ] do
      assert_raise Mix.Error, message, fn -> Bundle.run(args) end
    end

    assert Fixture.requests() == []
    _ = f
  end

  test "an --out that holds anything is refused", %{tmp_dir: dir} do
    f = Fixture.new(dir)
    a = publish_app(f, dir, :bun_full, "1.0.0")
    Fixture.publish(f, %{"bun_full" => manifest(%{"1.0.0" => [a]})})
    out = Path.join(dir, "bundle")
    File.mkdir_p!(out)
    File.write!(Path.join(out, "offline.json"), "{}")

    assert_raise Mix.Error, ~r/not empty/, fn -> Bundle.run(["bun_full" | pure_args(f, out)]) end
    assert File.ls!(out) == ["offline.json"]

    # An empty one is used.
    File.rm!(Path.join(out, "offline.json"))
    Bundle.run(["bun_full" | pure_args(f, out)])
    assert bundle_files(out) == shas([a])
  end

  test "a symlink at --out is refused, even to an empty directory", %{tmp_dir: dir} do
    f = Fixture.new(dir)
    a = publish_app(f, dir, :bun_link, "1.0.0")
    Fixture.publish(f, %{"bun_link" => manifest(%{"1.0.0" => [a]})})
    target = Path.join(dir, "elsewhere")
    File.mkdir_p!(target)
    out = Path.join(dir, "bundle")
    File.ln_s!(target, out)
    Fixture.clear_requests()

    assert_raise Mix.Error, ~r/is a symlink/, fn ->
      Bundle.run(["bun_link" | pure_args(f, out)])
    end

    assert File.ls!(target) == []
    assert Fixture.requests() == []

    # A dangling one too.
    File.rm!(out)
    File.ln_s!(Path.join(dir, "nowhere"), out)

    assert_raise Mix.Error, ~r/is a symlink/, fn ->
      Bundle.run(["bun_link" | pure_args(f, out)])
    end

    refute File.exists?(Path.join(dir, "nowhere"))
  end

  test "a temp or staging name that already exists is never reused", %{tmp_dir: dir} do
    target = Path.join(dir, "victim")
    File.mkdir_p!(target)
    # Another user's link and directory at the first two names.
    File.ln_s!(target, Path.join(dir, "precompiled-bundle-aaaa"))
    File.mkdir_p!(Path.join(dir, "precompiled-bundle-bbbb"))
    names = :counters.new(1, [])

    random = fn ->
      :counters.add(names, 1, 1)
      Enum.at(["aaaa", "bbbb", "cccc"], :counters.get(names, 1) - 1)
    end

    made = Bundle.exclusive_dir!(dir, "precompiled-bundle-", random)
    assert made == Path.join(dir, "precompiled-bundle-cccc")
    assert {:ok, %File.Stat{type: :directory}} = File.lstat(made)
    assert Bitwise.band(File.stat!(made).mode, 0o777) == 0o700
    assert File.ls!(target) == []
    assert File.ls!(Path.join(dir, "precompiled-bundle-bbbb")) == []

    # Every name taken: refused, never reused.
    taken = fn -> "aaaa" end

    assert_raise Mix.Error, ~r/no free directory name/, fn ->
      Bundle.exclusive_dir!(dir, "precompiled-bundle-", taken)
    end

    # The real names are random and differ each call.
    one = Bundle.exclusive_dir!(dir, "x-")
    two = Bundle.exclusive_dir!(dir, "x-")
    assert one != two
    assert String.length(Path.basename(one)) == String.length("x-") + 24
  end

  test "a device report of an unknown format is refused", %{tmp_dir: dir} do
    f = Fixture.new(dir)
    report = Path.join(dir, "report.json")

    env = %{
      "otp" => "29",
      "elixir" => "1.20.3",
      "cpu" => "aarch64-unknown-linux-gnu",
      "present" => %{}
    }

    for format <- [2, nil, "1"] do
      body = if format, do: %{"format" => format, "env" => env}, else: %{"env" => env}
      File.write!(report, :json.encode(body))
      out = Path.join(dir, "bundle")

      assert_raise Mix.Error, ~r/unknown report format/, fn ->
        Bundle.run([
          "bun_fmt",
          "--out",
          out,
          "--device-report",
          report,
          "--source",
          Fixture.base_url(),
          "--root",
          f.root_path
        ])
      end
    end
  end

  test "the help text names keys/signing.json in the layout" do
    doc = Mix.Task.moduledoc(Bundle)
    assert doc =~ "* `keys/signing.json` - "
    assert doc =~ "* `batch.json` - "
  end

  describe "the signing key list" do
    test "a source that serves no list: refused, nothing written", %{tmp_dir: dir} do
      f = Fixture.new(dir)
      a = publish_app(f, dir, :bun_nolist, "1.0.0")
      Fixture.publish(f, %{"bun_nolist" => manifest(%{"1.0.0" => [a]})})
      Fixture.withdraw_signing_keys(f)
      out = Path.join(dir, "bundle")

      assert_raise Mix.Error, ~r/batch: signing key list unavailable: /, fn ->
        Bundle.run(["bun_nolist" | pure_args(f, out)])
      end

      refute File.exists?(out)
    end

    test "a list the trusted root's intermediate key did not sign: refused, nothing written",
         %{tmp_dir: dir} do
      f = Fixture.new(dir)
      a = publish_app(f, dir, :bun_badlist, "1.0.0")
      Fixture.publish(f, %{"bun_badlist" => manifest(%{"1.0.0" => [a]})})

      Fixture.publish_signing_keys(f, [{f.key, "active"}],
        version: 2,
        signers: [Precompiled.TestKeys.new(:p256)]
      )

      out = Path.join(dir, "bundle")

      assert_raise Mix.Error, ~r/batch: signing key list/, fn ->
        Bundle.run(["bun_badlist" | pure_args(f, out)])
      end

      refute File.exists?(out)
    end

    test "the bundled list installs on a device that stored none", %{tmp_dir: dir, store: store} do
      f = Fixture.new(dir)
      next = Precompiled.TestKeys.new(:p256)
      a = publish_app(f, dir, :bun_next, "1.0.0")
      Fixture.publish_signing_keys(f, [{f.key, "revoked"}, {next, "active"}], version: 4)
      Fixture.publish(f, %{"bun_next" => manifest(%{"1.0.0" => [a]})}, signers: [next])
      out = Path.join(dir, "bundle")
      Bundle.run(["bun_next" | pure_args(f, out)])

      Fixture.clear_requests()

      assert {:ok, [%{app: :bun_next}]} =
               Precompiled.install(
                 :bun_next,
                 store ++ [source: "file://" <> out, root: f.root_path, env: host_env()]
               )

      assert Fixture.requests() == []
    end
  end

  test "no private key ever lands in a bundle", %{tmp_dir: dir} do
    f = Fixture.new(dir, offline_key: true)
    a = publish_app(f, dir, :bun_keys, "1.0.0")
    Fixture.publish(f, %{"bun_keys" => manifest(%{"1.0.0" => [a]})})
    out = Path.join(dir, "bundle")
    Bundle.run(["bun_keys" | pure_args(f, out)])

    secrets = [f.key.private, f.offline_key.private, f.root_key.private, f.intermediate.private]

    encodings =
      for s <- secrets,
          e <- [s, Fixture.b64(s), Base.encode64(s), Base.encode16(s, case: :lower)],
          do: e

    for file <- Path.wildcard(Path.join(out, "**"), match_dot: true), File.regular?(file) do
      bytes = File.read!(file)
      for e <- encodings, do: refute(String.contains?(bytes, e), "#{file} holds a private key")
    end
  end
end
