# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.FetchTest do
  use ExUnit.Case, async: false
  alias Precompiled.Fetch
  alias Precompiled.Fixture, as: F

  @moduletag :tmp_dir
  @lock_entry {:hex, :ash, "3.5.2", "i", [:mix], [], "hexpm", "OUTER"}

  setup_all do
    start_supervised!(Precompiled.TestServer)
    :ok
  end

  setup %{tmp_dir: dir} do
    f = F.new(dir)

    config = %{
      source: F.base_url(),
      except: [],
      root_path: f.root_path,
      home: Path.join(dir, "home"),
      fetch_retry_waits_ms: [0, 0]
    }

    %{
      f: f,
      config: config,
      build_lib: Path.join(dir, "_build/rpi4_dev/lib"),
      deps: Path.join(dir, "deps")
    }
  end

  defp entry(files), do: %{"ebin" => files, "priv" => [], "build" => %{}}

  defp file_entry(sha, size, path \\ "ebin/Elixir.Ash.beam", mode \\ 33188),
    do: %{"path" => path, "sha256" => sha, "size" => size, "mode" => mode}

  # The validator requires ebin/<dep>.app, and its modules must be exactly
  # the entry's beams.
  defp with_app(f, files) do
    mods =
      for %{"path" => "ebin/" <> base} <- files,
          String.ends_with?(base, ".beam"),
          do: "'#{Path.rootname(base)}'"

    app = "{application, ash, [{modules, [#{Enum.join(mods, ", ")}]}]}.\n"
    files ++ [file_entry(F.file(f, app), byte_size(app), "ebin/ash.app")]
  end

  test "get_body caps size and refuses cross-host redirects", %{config: config} do
    port = Precompiled.TestServer.port()

    assert {:error, "redirect to another host refused"} =
             Fetch.get_body(config.source <> "/redirect/batch.json")

    assert {:error, "response larger than 10 bytes"} =
             Fetch.get_body("http://127.0.0.1:#{port}/binary", max_bytes: 10)

    assert {:error, "Status 404 Not Found"} =
             Fetch.get_body(config.source <> "/manifests/nope.json")
  end

  test "get_body streams the body and assembles it correctly under the cap" do
    port = Precompiled.TestServer.port()

    assert {:ok, body} = Fetch.get_body("http://127.0.0.1:#{port}/binary", max_bytes: 2048)
    assert byte_size(body) == 1024
    assert body == :binary.copy(<<0xDE, 0xAD, 0xBE, 0xEF>>, 256)
  end

  test "manifest: miss on 404, fail on hash mismatch, ok when it matches", %{f: f, config: config} do
    F.publish(f, %{"ash" => %{"versions" => %{"3.5.2" => %{}}}}, format: 1)

    sha =
      F.get(:batch)
      |> then(fn env ->
        env["payload"] |> Base.url_decode64!(padding: false) |> :json.decode()
      end)
      |> get_in(["manifests", "ash"])

    assert {:ok, %{"versions" => _}} = Fetch.manifest(config, "ash", sha)
    # The first success cached the sha; clear it so the network paths run.
    File.rm_rf!(Path.join(config.home, "manifests"))
    assert {:miss, "no manifest"} = Fetch.manifest(config, "nope", sha)
    File.rm_rf!(Path.join(config.home, "manifests"))
    F.tamper_manifest(f, "ash")
    assert {:fail, "manifest hash differs from batch"} = Fetch.manifest(config, "ash", sha)
  end

  test "manifest: a manifest larger than the default 8 MB body cap still fetches", %{
    f: f,
    config: config
  } do
    F.publish(
      f,
      %{
        "ash" => %{
          "versions" => %{
            "3.5.2" => %{"pad" => %{"pad" => String.duplicate("a", 9 * 1024 * 1024)}}
          }
        }
      },
      format: 1
    )

    sha =
      F.get(:batch)
      |> then(fn env ->
        env["payload"] |> Base.url_decode64!(padding: false) |> :json.decode()
      end)
      |> get_in(["manifests", "ash"])

    assert {:ok, %{"versions" => _}} = Fetch.manifest(config, "ash", sha)
  end

  test "install downloads, verifies, writes the marker and renames atomically", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    beam = "beam bytes"
    app = "{application, ash, [{vsn, \"3.5.2\"}, {modules, ['Elixir.Ash']}]}.\n"
    s1 = F.file(f, beam)
    s2 = F.file(f, app)
    e = entry([file_entry(s1, byte_size(beam)), file_entry(s2, byte_size(app), "ebin/ash.app")])
    File.mkdir_p!(Path.join(lib, "ash/ebin"))
    File.write!(Path.join(lib, "ash/ebin/stale.beam"), "old")

    assert {:ok, %{files: 2, cached: 0}} =
             Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

    assert File.read!(Path.join(lib, "ash/ebin/Elixir.Ash.beam")) == beam
    refute File.exists?(Path.join(lib, "ash/ebin/stale.beam"))
    refute File.exists?(Path.join(lib, ".precompiled/ash"))

    # Elixir 1.17 and 1.18 compile a Hex dep whose build dir lacks
    # compile.fetch, the mark deps.compile leaves (Mix.Dep.Loader's
    # recently_fetched?); 1.19 and later ignore the file.
    assert File.exists?(Path.join(lib, "ash/.mix/compile.fetch"))

    # Mix itself must read the marker as "compiled by this Elixir/OTP with Hex".
    vsn = {System.version(), :erlang.system_info(:otp_release)}

    if Version.match?(System.version(), ">= 1.20.0") do
      assert {:ok, ^vsn, Hex.SCM, @lock_entry} =
               Mix.Dep.ElixirSCM.read(Path.join(lib, "ash/.mix"))
    else
      assert {:ok, ^vsn, Hex.SCM} = Mix.Dep.ElixirSCM.read(Path.join(lib, "ash/.mix"))
    end

    assert File.exists?(Path.join(config.home, "files/#{s1}"))

    # second install hits the cache
    File.rm_rf!(Path.join(lib, "ash"))

    assert {:ok, %{files: 2, cached: 2}} =
             Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
  end

  test "a wrong sha or size fails and leaves _build untouched", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    s = F.file(f, "real")
    e = entry(with_app(f, [file_entry(String.duplicate("0", 64), 4)]))

    assert {:fail, "file not available: " <> _} =
             Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

    e = entry(with_app(f, [file_entry(s, 99)]))

    assert {:fail, "size mismatch (ebin/Elixir.Ash.beam)"} =
             Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

    refute File.exists?(Path.join(lib, "ash"))
  end

  describe "a file the source fails to serve for a moment" do
    defp files_path(sha), do: "/precompiled/files/#{sha}"

    test "a 502 and then the file installs it, after two requests", %{
      f: f,
      config: config,
      build_lib: lib,
      deps: deps
    } do
      s = F.file(f, "beam bytes")
      e = entry(with_app(f, [file_entry(s, byte_size("beam bytes"))]))
      F.fail_next(files_path(s), [502])
      config = Map.put(config, :fetch_retry_waits_ms, [0, 0])

      assert {:ok, %{files: 2, cached: 0}} =
               Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

      assert File.read!(Path.join(lib, "ash/ebin/Elixir.Ash.beam")) == "beam bytes"
      assert F.requests_to(files_path(s)) == 2
    end

    test "three 500s fail it as fetch_failed, after exactly three requests", %{
      f: f,
      config: config,
      build_lib: lib,
      deps: deps
    } do
      s = F.file(f, "beam bytes")
      e = entry(with_app(f, [file_entry(s, byte_size("beam bytes"))]))
      F.fail_next(files_path(s), [500, 500, 500, 500])
      config = Map.put(config, :fetch_retry_waits_ms, [0, 0])

      assert {:fail, why} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
      assert why == "file not available: #{s} (Status 500 Internal Server Error)"
      assert {:fail, %{code: :fetch_failed}} = Precompiled.Reason.of_install({:fail, why})
      assert F.requests_to(files_path(s)) == 3
      refute File.exists?(Path.join(lib, "ash"))
    end

    test "fetch_retry_waits_ms: [] asks once", %{
      f: f,
      config: config,
      build_lib: lib,
      deps: deps
    } do
      s = F.file(f, "beam bytes")
      e = entry(with_app(f, [file_entry(s, byte_size("beam bytes"))]))
      F.fail_next(files_path(s), [502])
      config = Map.put(config, :fetch_retry_waits_ms, [])

      assert {:fail, "file not available: " <> _} =
               Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

      assert F.requests_to(files_path(s)) == 1
    end

    test "a 404 is asked once", %{f: f, config: config, build_lib: lib, deps: deps} do
      missing = String.duplicate("0", 64)
      e = entry(with_app(f, [file_entry(missing, 4)]))

      assert {:fail, "file not available: " <> _} =
               Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

      assert F.requests_to(files_path(missing)) == 1
    end

    # With the default waits: bytes that do not hash to their name are an
    # answer, never a reason to ask again.
    test "bytes that fail their checksum are asked once", %{
      f: f,
      config: config,
      build_lib: lib,
      deps: deps
    } do
      s = F.sha("right bytes")
      F.put_in_map(:files, s, "wrong bytes")
      e = entry(with_app(f, [file_entry(s, byte_size("right bytes"))]))

      assert {:fail, "sha256 mismatch (ebin/Elixir.Ash.beam)"} =
               Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

      assert F.requests_to(files_path(s)) == 1
    end
  end

  test "a cache hit marks its entry as used, so gc evicts by last use", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    s = F.file(f, "good")
    file = Path.join(config.home, "files/#{s}")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "good")
    File.touch!(file, 1)

    entry = entry(with_app(f, [file_entry(s, 4)]))
    assert {:ok, _} = Fetch.install(config, :ash, entry, @lock_entry, lib, deps_path: deps)
    assert {:ok, %File.Stat{mtime: m}} = File.lstat(file, time: :posix)
    assert m > 1

    F.publish(f, %{"ash" => %{"versions" => %{"3.5.2" => %{}}}}, format: 1)

    sha =
      F.get(:batch)
      |> then(fn env ->
        env["payload"] |> Base.url_decode64!(padding: false) |> :json.decode()
      end)
      |> get_in(["manifests", "ash"])

    assert {:ok, _} = Fetch.manifest(config, "ash", sha)
    manifest = Path.join(config.home, "manifests/#{sha}.json")
    File.touch!(manifest, 1)
    assert {:ok, _} = Fetch.manifest(config, "ash", sha)
    assert {:ok, %File.Stat{mtime: m}} = File.lstat(manifest, time: :posix)
    assert m > 1
  end

  describe "a cache entry another writer replaces with the same bytes" do
    # Two runs sharing a home, or two deps of one run whose builds share a
    # file (an empty one, say), each write the entry they downloaded:
    # write_atomic renames a new file, with a new inode, over the old one.
    # A read whose lstat saw the old file and whose open got the new one
    # holds the right bytes all the same; it must not refuse the dep.
    # Files, manifests and systems documents share that read
    # (read_cached_entry/2); a manifest is the cheapest to read in a loop.
    defp replacing(path, bytes, writers) do
      for _ <- 1..writers do
        spawn_link(fn -> replace_forever(path, bytes) end)
      end
    end

    defp replace_forever(path, bytes) do
      :ok = Precompiled.FileUtil.write_atomic(path, bytes)
      replace_forever(path, bytes)
    end

    defp stop(pids), do: Enum.each(pids, &(Process.unlink(&1) && Process.exit(&1, :kill)))

    test "a manifest is read, never refused as changed", %{f: f, config: config} do
      F.publish(f, %{"ash" => %{"versions" => %{"3.5.2" => %{}}}}, format: 1)

      sha =
        F.get(:batch)["payload"]
        |> Base.url_decode64!(padding: false)
        |> :json.decode()
        |> get_in(["manifests", "ash"])

      assert {:ok, _} = Fetch.manifest(config, "ash", sha)
      path = Path.join(config.home, "manifests/#{sha}.json")
      writers = replacing(path, File.read!(path), 4)
      results = for _ <- 1..2000, do: Fetch.manifest(config, "ash", sha)
      stop(writers)
      assert Enum.reject(results, &match?({:ok, _}, &1)) == []
    end
  end

  test "a cache entry used in the last day is not marked again", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    s = F.file(f, "good")
    file = Path.join(config.home, "files/#{s}")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "good")
    recent = System.os_time(:second) - 3600
    File.touch!(file, recent)

    entry = entry(with_app(f, [file_entry(s, 4)]))

    assert {:ok, %{cached: 1}} =
             Fetch.install(config, :ash, entry, @lock_entry, lib, deps_path: deps)

    assert {:ok, %File.Stat{mtime: ^recent}} = File.lstat(file, time: :posix)

    # A day old, or from the future (a clock set back): marked again.
    for mtime <- [System.os_time(:second) - 86_400, System.os_time(:second) + 3600] do
      File.touch!(file, mtime)
      assert {:ok, _} = Fetch.install(config, :ash, entry, @lock_entry, lib, deps_path: deps)
      assert {:ok, %File.Stat{mtime: m}} = File.lstat(file, time: :posix)
      refute m == mtime
    end
  end

  test "installed files get the manifest's mode, in nested priv dirs", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    files =
      for {name, mode} <- [{"a", 0o100644}, {"b", 0o100755}, {"c", 0o644}, {"d", 0o755}] do
        file_entry(F.file(f, name), 1, "priv/sub/dir/#{name}", mode)
      end

    entry = %{"ebin" => with_app(f, []), "priv" => files, "build" => %{}}
    assert {:ok, _} = Fetch.install(config, :ash, entry, @lock_entry, lib, deps_path: deps)

    for %{"path" => path, "mode" => mode} <- files do
      stat = File.lstat!(Path.join([lib, "ash", path]))
      assert Bitwise.band(stat.mode, 0o777) == Bitwise.band(mode, 0o777), path
    end
  end

  test "a cached file that no longer matches its sha is re-downloaded", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    s = F.file(f, "good")
    File.mkdir_p!(Path.join(config.home, "files"))
    File.write!(Path.join(config.home, "files/#{s}"), "")

    assert {:ok, %{cached: 0}} =
             Fetch.install(config, :ash, entry(with_app(f, [file_entry(s, 4)])), @lock_entry, lib,
               deps_path: deps
             )
  end

  test "unsafe path or mode rejects the dependency", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    s = F.file(f, "x")

    for {path, mode} <- [
          {"../x.beam", 33188},
          {"/ebin/x.beam", 33188},
          {"lib/x.beam", 33188},
          {"ebin/x.beam", 0o100777},
          {"ebin/a\0b", 33188},
          {"ebin/..\\x", 33188},
          {"ebin\\x.beam", 33188}
        ] do
      assert {:fail, "unsafe path or mode (" <> _} =
               Fetch.install(
                 config,
                 :ash,
                 entry([file_entry(s, 1, path, mode)]),
                 @lock_entry,
                 lib,
                 deps_path: deps
               ),
             "#{inspect({path, mode})}"
    end

    refute File.exists?(Path.join(lib, "ash"))
  end

  test "verify_app can reject the staged app and nothing is installed", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
    seen = self()

    verify = fn path ->
      send(seen, {:app, path})
      {:fail, "compile_env differs: ash [:mode]"}
    end

    assert {:fail, "compile_env differs: ash [:mode]"} =
             Fetch.install(config, :ash, e, @lock_entry, lib,
               verify_app: verify,
               deps_path: deps
             )

    assert_received {:app, path}
    assert path =~ ~r{/\.precompiled/ash\.\d+-\d+/ebin/ash\.app$}
    refute File.exists?(Path.join(lib, "ash"))
    assert File.ls!(Path.join(lib, ".precompiled")) == []
  end

  test "a dependency without an .app file fails", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    s = F.file(f, "beam")

    assert {:fail, "no ebin/ash.app in entry"} =
             Fetch.install(config, :ash, entry([file_entry(s, 4)]), @lock_entry, lib,
               deps_path: deps
             )
  end

  test "an exception while staging fails cleanly and leaves _build untouched", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    e = entry(with_app(f, [file_entry(F.file(f, "x"), 1)]))
    File.mkdir_p!(lib)
    File.write!(Path.join(lib, ".precompiled"), "blocking file, not a directory")

    assert {:fail, "install failed: " <> _} =
             Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

    refute File.exists?(Path.join(lib, "ash"))
  end

  test "include/ and src/ from deps/<dep> are linked into the installed dep", %{
    f: f,
    config: config,
    build_lib: lib,
    tmp_dir: dir
  } do
    deps = Path.join(dir, "deps")
    File.mkdir_p!(Path.join(deps, "ash/include"))
    File.write!(Path.join(deps, "ash/include/x.hrl"), "-record(x, {a}).\n")
    File.mkdir_p!(Path.join(deps, "ash/src"))
    File.write!(Path.join(deps, "ash/src/ash.erl"), "-module(ash).\n")
    File.mkdir_p!(Path.join(deps, "ash/priv"))
    File.write!(Path.join(deps, "ash/priv/data.txt"), "data")

    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))

    assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
    assert File.read!(Path.join(lib, "ash/include/x.hrl")) == "-record(x, {a}).\n"
    assert File.read!(Path.join(lib, "ash/src/ash.erl")) == "-module(ash).\n"
    # The manifest supplied no priv/, so Mix's own priv link is mirrored.
    assert File.read!(Path.join(lib, "ash/priv/data.txt")) == "data"
  end

  test "install records which signed manifest the build came from", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
    sha = String.duplicate("ab", 32)

    assert {:ok, _} =
             Fetch.install(config, :ash, e, @lock_entry, lib,
               deps_path: deps,
               provenance: %{sha: sha, path: "v2/manifests", sequence: 7}
             )

    assert %{
             "manifest_sha256" => ^sha,
             "manifest_path" => "v2/manifests",
             "batch_sequence" => 7
           } =
             Path.join(lib, "ash/.mix/precompiled.json") |> File.read!() |> :json.decode()
  end

  test "provenance carries the files hash and source; a rewrite needs a plain .mix", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
    sha = String.duplicate("ab", 32)
    prov = %{sha: sha, path: "v2/manifests", sequence: 7, files_sha256: "h", source: "s"}

    assert {:ok, _} =
             Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps, provenance: prov)

    path = Path.join(lib, "ash/.mix/precompiled.json")

    assert %{"files_sha256" => "h", "source" => "s", "batch_sequence" => 7} =
             path |> File.read!() |> :json.decode()

    assert :ok = Fetch.write_provenance_file(lib, :ash, %{prov | sequence: 8, files_sha256: nil})
    doc = path |> File.read!() |> :json.decode()
    assert %{"batch_sequence" => 8} = doc
    refute Map.has_key?(doc, "files_sha256")

    elsewhere = Path.join(lib, "elsewhere")
    File.rename!(Path.join(lib, "ash/.mix"), elsewhere)
    File.ln_s!(elsewhere, Path.join(lib, "ash/.mix"))
    assert {:error, _} = Fetch.write_provenance_file(lib, :ash, %{prov | sequence: 9})

    assert %{"batch_sequence" => 8} =
             Path.join(elsewhere, "precompiled.json") |> File.read!() |> :json.decode()
  end

  test "installed_as? reads the disk: bytes, mode, extra files and symlinks", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
    assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
    assert Fetch.installed_as?(lib, :ash, e)
    [file | _] = e["ebin"]
    on_disk = Path.join([lib, "ash", file["path"]])

    File.write!(on_disk, "c")
    refute Fetch.installed_as?(lib, :ash, e)
    File.write!(on_disk, "b")
    assert Fetch.installed_as?(lib, :ash, e)

    File.chmod!(on_disk, 0o755)
    refute Fetch.installed_as?(lib, :ash, e)
    File.chmod!(on_disk, Bitwise.band(file["mode"], 0o777))

    extra = Path.join([lib, "ash", "ebin", "notes.txt"])
    File.write!(extra, "x")
    refute Fetch.installed_as?(lib, :ash, e)
    File.rm!(extra)

    File.rename!(on_disk, on_disk <> ".real")
    File.ln_s!(on_disk <> ".real", on_disk)
    refute Fetch.installed_as?(lib, :ash, e)
    File.rm!(on_disk)
    File.rename!(on_disk <> ".real", on_disk)
    assert Fetch.installed_as?(lib, :ash, e)

    refute Fetch.installed_as?(lib, :ash, %{
             e
             | "ebin" => [%{file | "path" => "ebin/../x"} | tl(e["ebin"])]
           })
  end

  test "install without provenance writes no provenance file", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
    assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
    refute File.exists?(Path.join(lib, "ash/.mix/precompiled.json"))
  end

  test "the include/ and src/ links are relative, so a moved project tree keeps working", %{
    f: f,
    config: config,
    build_lib: lib,
    tmp_dir: dir
  } do
    deps = Path.join(dir, "deps")
    File.mkdir_p!(Path.join(deps, "ash/include"))
    File.write!(Path.join(deps, "ash/include/x.hrl"), "-record(x, {a}).\n")

    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))

    assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

    link = Path.join(lib, "ash/include")
    assert Path.type(File.read_link!(link)) == :relative
    assert File.dir?(link)
  end

  test "a manifest-supplied priv/ is not replaced by deps/<dep>/priv", %{
    f: f,
    config: config,
    build_lib: lib,
    tmp_dir: dir
  } do
    deps = Path.join(dir, "deps")
    File.mkdir_p!(Path.join(deps, "ash/priv"))
    File.write!(Path.join(deps, "ash/priv/data.txt"), "from deps")

    e =
      entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
      |> Map.put("priv", [file_entry(F.file(f, "built"), 5, "priv/data.txt")])

    assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
    assert File.read!(Path.join(lib, "ash/priv/data.txt")) == "built"
    refute File.exists?(Path.join(lib, "ash/include"))
  end

  test "marker_term/4 writes the marker format of the running Mix" do
    vsn = {"1.19.5", ~c"28"}

    assert Fetch.marker_term("1.19.5", vsn, Hex.SCM, @lock_entry) == {1, vsn, Hex.SCM}
    assert Fetch.marker_term("1.17.0", vsn, Hex.SCM, @lock_entry) == {1, vsn, Hex.SCM}

    assert Fetch.marker_term("1.20.0", vsn, Hex.SCM, @lock_entry) ==
             {2, vsn, Hex.SCM, @lock_entry}

    assert Fetch.marker_term("1.20.3", vsn, Hex.SCM, @lock_entry) ==
             {2, vsn, Hex.SCM, @lock_entry}
  end

  test "a sha256 or size that could become a bad path or count fails the dependency", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    for {sha, size} <- [{"../x", 1}, {String.duplicate("A", 64), 1}, {nil, 1}, {F.sha("x"), -1}] do
      e = entry(with_app(f, [file_entry(sha, size)]))

      assert {:fail, "unsafe file entry (ebin/Elixir.Ash.beam)"} =
               Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps),
             inspect({sha, size})
    end

    refute File.exists?(Path.join(lib, "ash"))
    refute File.exists?(Path.join(config.home, "files/../x"))
  end

  test "an unsafe path or mode names the offending path", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    e = entry(with_app(f, [file_entry(F.file(f, "x"), 1, "ebin/x.beam", 0o100777)]))

    assert {:fail, ~s|unsafe path or mode ("ebin/x.beam")|} =
             Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
  end

  test "get_body refuses a redirect to another port on the same host", %{config: config} do
    assert {:error, "redirect to another host refused"} =
             Fetch.get_body(config.source <> "/redirect_port/batch.json")
  end

  test "offline: no request at all, whatever the caller", %{config: config, f: f} do
    F.publish(f, %{})
    F.clear_requests()
    offline = Map.put(config, :offline, true)

    assert {:error, {:unreachable, "offline"}} =
             Fetch.get_conditional(offline, config.source <> "/batch.json", nil)

    assert {:error, "offline"} =
             Fetch.get_body(config.source <> "/batch.json", Fetch.content_opts(offline))

    assert {:unreachable, "offline: manifest not cached"} =
             Fetch.manifest(offline, "ash", String.duplicate("0", 64))

    System.put_env("PRECOMPILED_OFFLINE", "1")
    on_exit(fn -> System.delete_env("PRECOMPILED_OFFLINE") end)
    assert {:error, "offline"} = Precompiled.HTTP.get(config.source <> "/batch.json")
    assert F.requests() == []
  end

  test "a failure to reach the source is told apart from a refused answer", %{config: config} do
    F.withdraw_batch()

    assert {:error, {:unreachable, "Status 503" <> _}} =
             Fetch.get_conditional(config, config.source <> "/batch.json", nil)

    assert {:error, "Status 404 Not Found"} =
             Fetch.get_conditional(config, config.source <> "/manifests/none.json", nil)

    assert {:error, {:unreachable, _}} =
             Fetch.get_conditional(config, "http://127.0.0.1:1/precompiled/batch.json", nil)

    late = Map.put(config, :deadline_at, System.monotonic_time(:millisecond) - 1)

    assert {:error, {:unreachable, "run deadline passed"}} =
             Fetch.get_conditional(late, config.source <> "/batch.json", nil)
  end

  # Only httpc's named transport errors count as unreachable (and so may
  # fall back to a cached batch); a shape nobody named is a refusal.
  test "httpc transport errors are unreachable by name, nothing else" do
    for reason <- [
          {:failed_connect, [{:to_address, {~c"h", 443}}, {:inet, [:inet], :econnrefused}]},
          :socket_closed_remotely,
          :session_remotely_closed,
          :timeout,
          :connect_timeout,
          :econnreset,
          :etimedout,
          :ehostunreach,
          :enetunreach,
          {:send_failed, :closed},
          "Status 502 Bad Gateway",
          "no data for 30.0 s"
        ],
        do: assert(Fetch.unreachable?(reason), inspect(reason))

    for reason <- [:something_new, {:other, 1}, :too_many_redirects, "Status 404 Not Found"],
        do: refute(Fetch.unreachable?(reason), inspect(reason))
  end

  test "content and metadata requests carry the connect timeout", %{config: config} do
    c = Map.put(config, :connect_timeout_ms, 1234)
    assert Fetch.content_opts(c)[:connect_timeout_ms] == 1234
    assert Fetch.metadata_opts(c)[:connect_timeout_ms] == 1234
  end

  defp batch_sha(name) do
    F.get(:batch)["payload"]
    |> Base.url_decode64!(padding: false)
    |> :json.decode()
    |> get_in(["manifests_v2", name])
  end

  test "a manifest is fetched once, then read from the cache by its sha", %{f: f, config: config} do
    F.publish(f, %{"ash" => %{"versions" => %{}}})
    sha = batch_sha("ash")
    assert {:ok, _} = Fetch.manifest(config, "ash", sha, "v2/manifests")
    assert File.exists?(Path.join([config.home, "manifests", sha <> ".json"]))
    F.clear_requests()
    assert {:ok, %{"versions" => _}} = Fetch.manifest(config, "ash", sha, "v2/manifests")
    assert F.requests() == []

    # A cache entry that no longer hashes to its name is ignored and refetched.
    File.write!(Path.join([config.home, "manifests", sha <> ".json"]), "{}")
    assert {:ok, %{"versions" => _}} = Fetch.manifest(config, "ash", sha, "v2/manifests")
    assert length(F.requests()) == 1
  end

  test "a cached manifest or file that is a symlink is never used, and left alone", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps,
    tmp_dir: dir
  } do
    F.publish(f, %{"ash" => %{"versions" => %{}}})
    sha = batch_sha("ash")
    elsewhere = Path.join(dir, "elsewhere")
    File.mkdir_p!(elsewhere)
    File.write!(Path.join(elsewhere, "m"), F.get(:manifests_v2)["ash"])
    cached = Path.join([config.home, "manifests", sha <> ".json"])
    File.mkdir_p!(Path.dirname(cached))
    File.ln_s!(Path.join(elsewhere, "m"), cached)

    F.clear_requests()
    assert {:fail, "cache refused" <> _} = Fetch.manifest(config, "ash", sha, "v2/manifests")
    assert F.requests() == []
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(cached)

    beam_sha = F.file(f, "b")
    File.write!(Path.join(elsewhere, "b"), "b")
    File.mkdir_p!(Path.join(config.home, "files"))
    link = Path.join([config.home, "files", beam_sha])
    File.ln_s!(Path.join(elsewhere, "b"), link)

    e = entry(with_app(f, [file_entry(beam_sha, 1)]))

    assert {:fail, "cache refused (" <> why} =
             Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

    assert why =~ link
    assert why =~ "remove it"
    refute File.exists?(Path.join(lib, "ash"))
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link)
    assert File.read!(Path.join(elsewhere, "b")) == "b"
  end

  test "a home that is itself a symlink works (a cache moved to another disk)", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps,
    tmp_dir: dir
  } do
    real = Path.join(dir, "other_disk")
    File.mkdir_p!(real)
    File.ln_s!(real, config.home)
    F.publish(f, %{"ash" => %{"versions" => %{}}})
    assert {:ok, _} = Fetch.manifest(config, "ash", batch_sha("ash"), "v2/manifests")
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
    assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
    assert File.read!(Path.join([real, "files", F.file(f, "b")])) == "b"
    assert {:ok, %{cached: 2}} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
  end

  test "a cache dir that is a symlink is never read or written through", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps,
    tmp_dir: dir
  } do
    outside = Path.join(dir, "outside")
    File.mkdir_p!(outside)
    File.mkdir_p!(config.home)
    File.ln_s!(outside, Path.join(config.home, "files"))
    File.ln_s!(outside, Path.join(config.home, "manifests"))

    F.publish(f, %{"ash" => %{"versions" => %{}}})

    assert {:fail, "cache refused" <> _} =
             Fetch.manifest(config, "ash", batch_sha("ash"), "v2/manifests")

    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))

    assert {:fail, "cache refused" <> _} =
             Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

    assert File.ls!(outside) == []
    refute File.exists?(Path.join(lib, "ash"))
  end

  test "a cache entry that is a FIFO is refused without blocking", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    sha = F.file(f, "b")
    File.mkdir_p!(Path.join(config.home, "files"))
    {_, 0} = System.cmd("mkfifo", [Path.join([config.home, "files", sha])])
    e = entry(with_app(f, [file_entry(sha, 1)]))

    task = Task.async(fn -> Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps) end)
    assert {:fail, "cache refused" <> _} = Task.await(task, 5_000)
  end

  test "a cached file larger than its declared size is fetched again and replaced", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    sha = F.file(f, "b")
    path = Path.join([config.home, "files", sha])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "bbbb")
    e = entry(with_app(f, [file_entry(sha, 1)]))
    assert {:ok, %{cached: 0}} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
    assert File.read!(path) == "b"
  end

  test "sweep_tmp removes temp files older than the cutoff, keeps the rest", %{config: config} do
    files = Path.join(config.home, "files")
    File.mkdir_p!(files)
    old = Path.join(files, String.duplicate("a", 64) <> ".tmp-1-2")
    fresh = Path.join(files, String.duplicate("b", 64) <> ".tmp-3-4")
    keep = Path.join(files, String.duplicate("c", 64))
    for p <- [old, fresh, keep], do: File.write!(p, "x")
    now = System.os_time(:second)
    File.touch!(old, now - 7200)
    File.touch!(keep, now - 7200)

    assert :ok = Fetch.sweep_tmp(config, now - 3600)
    refute File.exists?(old)
    assert File.exists?(fresh)
    assert File.exists?(keep)
  end

  test "sweep_tmp never follows a symlinked cache dir", %{config: config, tmp_dir: dir} do
    outside = Path.join(dir, "outside")
    File.mkdir_p!(outside)
    victim = Path.join(outside, "x.tmp-1-2")
    File.write!(victim, "x")
    File.touch!(victim, 0)
    File.mkdir_p!(config.home)
    File.ln_s!(outside, Path.join(config.home, "files"))
    assert :ok = Fetch.sweep_tmp(config, System.os_time(:second))
    assert File.exists?(victim)
  end

  test "a batch sha that is not 64 hex digits never becomes a file name", %{config: config} do
    assert {:fail, "manifest hash malformed"} =
             Fetch.manifest(config, "ash", "../../x", "v2/manifests")
  end

  test "offline: a manifest or file not in the cache is a miss, with no request", %{
    config: config,
    f: f,
    build_lib: lib,
    deps: deps
  } do
    F.clear_requests()
    offline = Map.put(config, :offline, true)

    assert {:unreachable, "offline: manifest not cached"} =
             Fetch.manifest(offline, "ash", String.duplicate("a", 64), "v2/manifests")

    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))

    assert {:fail, "offline: file not cached" <> _} =
             Fetch.install(offline, :ash, e, @lock_entry, lib, deps_path: deps)

    assert F.requests() == []
  end

  test "twenty files of one dep install correctly in parallel", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    files =
      for i <- 1..20,
          do: file_entry(F.file(f, "beam #{i}"), byte_size("beam #{i}"), "ebin/Elixir.M#{i}.beam")

    assert {:ok, %{files: 21}} =
             Fetch.install(config, :ash, entry(with_app(f, files)), @lock_entry, lib,
               deps_path: deps
             )

    for i <- 1..20,
        do: assert(File.read!(Path.join(lib, "ash/ebin/Elixir.M#{i}.beam")) == "beam #{i}")
  end

  test "a failing file among many reports that file and leaves _build untouched", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    files =
      for i <- 1..10,
          do: file_entry(F.file(f, "beam #{i}"), byte_size("beam #{i}"), "ebin/Elixir.M#{i}.beam")

    bad = file_entry(String.duplicate("0", 64), 3, "ebin/Elixir.Bad.beam")

    assert {:fail, "file not available: " <> _} =
             Fetch.install(config, :ash, entry(with_app(f, files ++ [bad])), @lock_entry, lib,
               deps_path: deps
             )

    refute File.exists?(Path.join(lib, "ash"))
    refute File.exists?(Path.join(lib, ".precompiled/ash"))
  end

  # A non-canonical spelling of a path is refused as unsafe on its own, so
  # it never reaches the collision check as a second name for one file.
  for {label, paths, why} <- [
        {"a duplicate path", ["ebin/Elixir.A.beam", "ebin/Elixir.A.beam"], "path collision: "},
        {"a case variant", ["ebin/Elixir.A.beam", "ebin/elixir.a.beam"], "path collision: "},
        {"a Unicode normalisation variant", ["priv/caf\u00e9.txt", "priv/cafe\u0301.txt"],
         "path collision: "},
        {"a . component", ["ebin/./Elixir.A.beam", "ebin/Elixir.A.beam"], "unsafe path or mode"},
        {"an empty component", ["ebin//Elixir.A.beam", "ebin/Elixir.A.beam"],
         "unsafe path or mode"},
        {"a trailing slash", ["ebin/Elixir.A.beam/", "ebin/Elixir.A.beam"], "unsafe path or mode"}
      ] do
    test "#{label} refuses the dependency", %{f: f, config: config, build_lib: lib, deps: deps} do
      files =
        for {p, i} <- Enum.with_index(unquote(paths)),
            do: file_entry(F.file(f, "#{i}"), byte_size("#{i}"), p)

      assert {:fail, unquote(why) <> _} =
               Fetch.install(config, :ash, entry(with_app(f, files)), @lock_entry, lib,
                 deps_path: deps
               )

      refute File.exists?(Path.join(lib, "ash"))
    end
  end

  test "collision/1 names the colliding paths, nil when there are none" do
    e = &%{"path" => &1}
    assert Fetch.collision([e.("ebin/a.beam"), e.("priv/a")]) == nil

    assert Fetch.collision([e.("ebin/A.beam"), e.("ebin/a.beam")]) ==
             ~s(path collision: "ebin/A.beam", "ebin/a.beam")
  end

  for {label, path} <- [
        {"the project's own .app", "ebin/chain_fixture.app"},
        {"another app's .app in a case variant", "ebin/Other.APP"},
        {"an .app nested under ebin", "ebin/sub/ash.app"},
        {"a beam with an upper-case suffix", "ebin/Elixir.Jason.BEAM"},
        {"a beam in a subdirectory of ebin", "ebin/sub/Elixir.Jason.beam"},
        {"another app's .appup", "ebin/jason.appup"},
        {"any other file in ebin", "ebin/ash.txt"}
      ] do
    test "#{label} in a build is a foreign path", %{
      f: f,
      config: config,
      build_lib: lib,
      deps: deps
    } do
      files = [file_entry(F.file(f, "x"), 1, unquote(path))]

      assert {:fail, "foreign path" <> _} =
               Fetch.install(config, :ash, entry(with_app(f, files)), @lock_entry, lib,
                 deps_path: deps
               )

      refute File.exists?(Path.join(lib, "ash"))
    end
  end

  test "the dep's own .appup is allowed in ebin", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    appup = "{\"1\",[],[]}."
    files = [file_entry(F.file(f, appup), byte_size(appup), "ebin/ash.appup")]

    assert {:ok, _} =
             Fetch.install(config, :ash, entry(with_app(f, files)), @lock_entry, lib,
               deps_path: deps
             )

    assert File.exists?(Path.join(lib, "ash/ebin/ash.appup"))
  end

  test "a beam the .app does not list is refused (no shadowing another app's module)", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    app = "{application, ash, [{modules, ['Elixir.Ash']}]}.\n"

    files = [
      file_entry(F.file(f, "a"), 1, "ebin/Elixir.Ash.beam"),
      file_entry(F.file(f, "j"), 1, "ebin/Elixir.Jason.beam"),
      file_entry(F.file(f, app), byte_size(app), "ebin/ash.app")
    ]

    assert {:fail, "Elixir.Jason.beam is not a module of ash"} =
             Fetch.install(config, :ash, entry(files), @lock_entry, lib, deps_path: deps)

    app2 = "{application, ash, [{modules, ['Elixir.Ash', 'Elixir.Gone']}]}.\n"

    files2 = [
      file_entry(F.file(f, "a"), 1, "ebin/Elixir.Ash.beam"),
      file_entry(F.file(f, app2), byte_size(app2), "ebin/ash.app")
    ]

    assert {:fail, "ash.app lists Elixir.Gone, which the build lacks"} =
             Fetch.install(config, :ash, entry(files2), @lock_entry, lib, deps_path: deps)

    refute File.exists?(Path.join(lib, "ash"))
  end

  test "a failure while linking sources leaves _build as it was", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    File.mkdir_p!(Path.join(lib, "ash/ebin"))
    File.write!(Path.join(lib, "ash/ebin/stale.beam"), "old")
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))

    assert {:fail, "install failed: link boom"} =
             Fetch.install(config, :ash, e, @lock_entry, lib,
               deps_path: deps,
               link_sources: fn _, _, _, _, _ -> raise "link boom" end
             )

    assert File.read!(Path.join(lib, "ash/ebin/stale.beam")) == "old"
    refute File.exists?(Path.join(lib, "ash/.mix/compile.elixir_scm"))
    assert File.ls!(Path.join(lib, ".precompiled")) == []
  end

  test "two installs of one dep at once stage apart and both complete", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
    test = self()

    held =
      Task.async(fn ->
        Fetch.install(config, :ash, e, @lock_entry, lib,
          deps_path: deps,
          link_sources: fn _, _, staging, _, _ ->
            send(test, {:staged, self(), staging})

            receive do
              :go -> :ok
            end
          end
        )
      end)

    assert_receive {:staged, pid, first}, 5_000

    # Another Mix process on this _build installs the same dep meanwhile.
    assert {:ok, _} =
             Fetch.install(config, :ash, e, @lock_entry, lib,
               deps_path: deps,
               link_sources: fn _, _, staging, _, _ ->
                 refute staging == first
                 assert File.regular?(Path.join(first, "ebin/ash.app"))
                 :ok
               end
             )

    assert File.regular?(Path.join(first, "ebin/ash.app"))
    send(pid, :go)
    assert {:ok, _} = Task.await(held)
    assert File.regular?(Path.join(lib, "ash/ebin/ash.app"))
    assert File.ls!(Path.join(lib, ".precompiled")) == []
  end

  test "an install removes what a killed run staged over an hour ago, not a live run's", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    old = Path.join(lib, ".precompiled/ash.1-1")
    live = Path.join(lib, ".precompiled/ash.2-1")
    other = Path.join(lib, ".precompiled/ashes.1-1")
    for d <- [old, live, other], do: File.mkdir_p!(d)
    File.touch!(old, System.os_time(:second) - 7200)
    File.touch!(other, System.os_time(:second) - 7200)
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))

    assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
    refute File.exists?(old)
    assert File.dir?(live)
    assert File.dir?(other)
  end

  defp free_port() do
    {:ok, ls} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(ls)
    :gen_tcp.close(ls)
    port
  end

  # A config whose source is a free port, its run's dead-origin table, and
  # a short deadline: a request that does connect to the listener below
  # waits for an answer until then.
  defp dead_source(config) do
    port = free_port()
    dead = "http://127.0.0.1:#{port}/precompiled"

    config =
      Map.merge(config, %{
        source: dead,
        dead_origins: Fetch.new_dead_origins(),
        deadline_at: System.monotonic_time(:millisecond) + 1_000
      })

    # The batch request: the source refuses the connection.
    assert {:error, {:unreachable, _}} =
             Fetch.get_conditional(config, dead <> "/batch.json", nil)

    # The source comes up, but takes no request: any connection is seen.
    {:ok, ls} = :gen_tcp.listen(port, ip: {127, 0, 0, 1}, active: false)
    on_exit(fn -> :gen_tcp.close(ls) end)
    {config, ls}
  end

  test "once the batch came from the cache, the unreachable source is not asked again", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps
  } do
    {config, ls} = dead_source(config)
    :ok = Fetch.source_unreachable(config)

    assert {:unreachable, "manifest unavailable: cannot connect" <> _} =
             Fetch.manifest(config, "ash", String.duplicate("a", 64), "v2/manifests")

    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))

    assert {:fail, "file not available: " <> _} =
             Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

    assert {:error, :timeout} = :gen_tcp.accept(ls, 0)
  end

  test "a connect failure to the source alone (live batch) fails only that fetch", %{
    config: config
  } do
    {config, ls} = dead_source(config)
    _ = Fetch.manifest(config, "ash", String.duplicate("a", 64), "v2/manifests")
    assert {:ok, _} = :gen_tcp.accept(ls, 0)
  end

  test "a content origin that failed to connect is skipped for the run; the source still serves",
       %{f: f, config: config, build_lib: lib, deps: deps} do
    port = free_port()
    cdn = "http://127.0.0.1:#{port}/precompiled"

    config =
      Map.merge(config, %{
        content: [cdn],
        by_sha: true,
        dead_origins: Fetch.new_dead_origins()
      })

    F.publish(f, %{"ash" => %{"versions" => %{}}, "jason" => %{"versions" => %{}}})
    assert {:ok, _} = Fetch.manifest(config, "ash", batch_sha("ash"), "v2/manifests")

    {:ok, ls} = :gen_tcp.listen(port, ip: {127, 0, 0, 1}, active: false)
    on_exit(fn -> :gen_tcp.close(ls) end)

    assert {:ok, _} = Fetch.manifest(config, "jason", batch_sha("jason"), "v2/manifests")
    e = entry(with_app(f, [file_entry(F.file(f, "good"), 4)]))
    assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
    assert {:error, :timeout} = :gen_tcp.accept(ls, 0)
  end

  describe "content origins" do
    setup %{config: config} do
      cdn_port = Precompiled.TestServer.port() + 2
      start_supervised!({Precompiled.TestServer, port: cdn_port})
      cdn = "http://127.0.0.1:#{cdn_port}/precompiled"
      %{cdn_port: cdn_port, config: config |> Map.put(:content, [cdn]) |> Map.put(:by_sha, true)}
    end

    test "files and manifests come from the content origin", %{
      f: f,
      config: config,
      cdn_port: p,
      build_lib: lib,
      deps: deps
    } do
      F.publish(f, %{"ash" => %{"versions" => %{}}})
      sha = batch_sha("ash")
      F.clear_requests()
      assert {:ok, _} = Fetch.manifest(config, "ash", sha, "v2/manifests")
      e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
      assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
      assert F.requests() != []
      assert Enum.all?(F.requests(), &(&1.port == p))
    end

    test "a content origin serving wrong bytes falls back to the source", %{
      f: f,
      config: config,
      cdn_port: p,
      build_lib: lib,
      deps: deps
    } do
      F.corrupt_port(p)
      F.publish(f, %{"ash" => %{"versions" => %{}}})
      sha = batch_sha("ash")
      assert {:ok, %{"versions" => _}} = Fetch.manifest(config, "ash", sha, "v2/manifests")
      e = entry(with_app(f, [file_entry(F.file(f, "good"), 4)]))
      assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
      assert File.read!(Path.join(lib, "ash/ebin/Elixir.Ash.beam")) == "good"
      assert Enum.any?(F.requests(), &(&1.port != p))
      assert File.read!(Path.join([config.home, "files", F.file(f, "good")])) == "good"

      assert File.read!(Path.join([config.home, "manifests", sha <> ".json"])) ==
               F.get(:manifests_v2)["ash"]
    end

    test "an unreachable content origin falls back to the source", %{
      f: f,
      config: config,
      build_lib: lib,
      deps: deps
    } do
      config = Map.put(config, :content, ["http://127.0.0.1:1/precompiled"])
      F.publish(f, %{"ash" => %{"versions" => %{}}})
      F.clear_requests()
      assert {:ok, _} = Fetch.manifest(config, "ash", batch_sha("ash"), "v2/manifests")
      e = entry(with_app(f, [file_entry(F.file(f, "good"), 4)]))
      assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
      source = Precompiled.TestServer.port()
      paths = for %{port: ^source, path: path} <- F.requests(), do: path
      assert ("/precompiled/files/" <> F.file(f, "good")) in paths
      assert Enum.any?(paths, &String.starts_with?(&1, "/precompiled/v2/manifests/"))
    end

    test "by-sha manifest paths are used only when Check says the batch has them", %{
      f: f,
      config: config,
      cdn_port: p
    } do
      F.publish(f, %{"ash" => %{"versions" => %{}}})
      F.clear_requests()
      config = Map.delete(config, :by_sha)
      assert {:ok, _} = Fetch.manifest(config, "ash", batch_sha("ash"), "v2/manifests")
      assert [%{path: "/precompiled/v2/manifests/ash.json"} = r] = F.requests()
      assert r.port != p
    end

    test "without by-sha (the batch names no content) manifests use the source's name path", %{
      f: f,
      config: config
    } do
      F.publish(f, %{"ash" => %{"versions" => %{}}})
      F.clear_requests()

      assert {:ok, _} =
               Fetch.manifest(
                 Map.put(config, :by_sha, false),
                 "ash",
                 batch_sha("ash"),
                 "v2/manifests"
               )

      assert [%{path: "/precompiled/v2/manifests/ash.json"}] = F.requests()
    end
  end

  describe "stage_verified/5" do
    test "stages and verifies without Mix's marker, links or a rename", %{
      f: f,
      config: config,
      tmp_dir: dir
    } do
      e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
      staging = Path.join(dir, "stage")
      config = Map.put(config, :cache, false)

      assert {:ok, %{files: 2, cached: 0}} = Fetch.stage_verified(config, :ash, e, staging, [])
      assert File.regular?(Path.join([staging, "ebin", "ash.app"]))
      assert File.read!(Path.join([staging, "ebin", "Elixir.Ash.beam"])) == "b"
      refute File.exists?(Path.join(staging, ".mix"))
      refute File.exists?(Path.join(config.home, "files"))
      refute File.exists?(Path.join(config.home, "manifests"))
    end

    test "runs the .app check and the module check, and removes staging on a failure", %{
      f: f,
      config: config,
      tmp_dir: dir
    } do
      e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
      staging = Path.join(dir, "stage")

      assert {:fail, "no"} =
               Fetch.stage_verified(config, :ash, e, staging,
                 verify_app: fn _ -> {:fail, "no"} end
               )

      refute File.exists?(staging)

      extra = file_entry(F.file(f, "x"), 1, "ebin/Elixir.Other.beam")
      bad = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]) ++ [extra])
      # with_app lists every beam; drop Other from the .app so it is foreign.
      app = "{application, ash, [{modules, ['Elixir.Ash']}]}.\n"
      bad = %{bad | "ebin" => replace_app(bad["ebin"], f, app)}

      assert {:fail, "Elixir.Other.beam is not a module of ash"} =
               Fetch.stage_verified(config, :ash, bad, staging, [])

      refute File.exists?(staging)
    end

    test "with the cache off, a cached file is neither read nor written", %{
      f: f,
      config: config,
      tmp_dir: dir
    } do
      e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
      assert {:ok, %{cached: 0}} = Fetch.stage_verified(config, :ash, e, Path.join(dir, "s1"), [])
      assert {:ok, %{cached: 2}} = Fetch.stage_verified(config, :ash, e, Path.join(dir, "s2"), [])

      # The same files, cached and valid, but the cache is off and the
      # source is gone: the install fails rather than read the cache.
      off = %{config | source: "http://127.0.0.1:#{free_port()}/x"} |> Map.put(:cache, false)

      assert {:fail, "file not available: " <> _} =
               Fetch.stage_verified(off, :ash, e, Path.join(dir, "s3"), [])

      # And a fresh home stays empty after a successful install.
      fresh = config |> Map.put(:cache, false) |> Map.put(:home, Path.join(dir, "fresh"))
      assert {:ok, %{cached: 0}} = Fetch.stage_verified(fresh, :ash, e, Path.join(dir, "s4"), [])
      refute File.exists?(fresh.home)
    end

    test "install/6 still writes the marker after staging", %{
      f: f,
      config: config,
      build_lib: lib,
      deps: deps
    } do
      e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
      assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
      assert File.regular?(Path.join([lib, "ash", ".mix", "compile.elixir_scm"]))
    end
  end

  test "manifest/4 with the cache off neither reads nor writes the cache", %{
    f: f,
    config: config
  } do
    F.publish(f, %{"ash" => %{"versions" => %{}}})
    sha = batch_sha("ash")
    off = Map.put(config, :cache, false)

    assert {:ok, %{}} = Fetch.manifest(off, "ash", sha, "v2/manifests")
    refute File.exists?(Path.join(config.home, "manifests"))

    assert {:ok, %{}} = Fetch.manifest(config, "ash", sha, "v2/manifests")
    assert File.exists?(Path.join([config.home, "manifests", sha <> ".json"]))

    # Cached and valid, but the cache is off: the gone source decides.
    gone = %{off | source: "http://127.0.0.1:#{free_port()}/x"}
    assert {:unreachable, _} = Fetch.manifest(gone, "ash", sha, "v2/manifests")
  end

  test "an undeclared priv is never part of a verified install", %{
    f: f,
    config: config,
    build_lib: lib,
    tmp_dir: dir
  } do
    deps = Path.join(dir, "deps")
    File.mkdir_p!(deps)
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
    assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
    installed = Path.join(lib, "ash")

    # No priv in the entry and none in deps: the install makes no priv dir.
    refute File.exists?(Path.join(installed, "priv"))
    assert Fetch.installed_as?(lib, :ash, e)
    assert Fetch.installed_at?(installed, :ash, e)

    # An empty priv dir is already a miss.
    File.mkdir_p!(Path.join(installed, "priv"))
    refute Fetch.installed_as?(lib, :ash, e)
    refute Fetch.installed_at?(installed, :ash, e)

    # A planted library where :code.priv_dir points.
    File.write!(Path.join(installed, "priv/evil.so"), "elf")
    refute Fetch.installed_as?(lib, :ash, e)
    refute Fetch.installed_at?(installed, :ash, e)
    File.rm_rf!(Path.join(installed, "priv"))

    # Mix's own link to deps/<dep>/priv is accepted on the host only.
    File.mkdir_p!(Path.join(deps, "ash/priv"))

    File.ln_s!(
      Path.relative_to(Path.join(deps, "ash/priv"), installed, force: true),
      Path.join(installed, "priv")
    )

    assert Fetch.installed_as?(lib, :ash, e)
    refute Fetch.installed_at?(installed, :ash, e)
    File.rm!(Path.join(installed, "priv"))

    # A link anywhere else is not Mix's.
    File.mkdir_p!(Path.join(dir, "evil"))
    File.ln_s!(Path.join(dir, "evil"), Path.join(installed, "priv"))
    refute Fetch.installed_as?(lib, :ash, e)
  end

  test "a host install that mirrors Mix's priv link still verifies", %{
    f: f,
    config: config,
    build_lib: lib,
    tmp_dir: dir
  } do
    deps = Path.join(dir, "deps")
    File.mkdir_p!(Path.join(deps, "ash/priv"))
    File.write!(Path.join(deps, "ash/priv/data.txt"), "data")
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
    assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)
    assert Fetch.installed_as?(lib, :ash, e)
  end

  test "installed_at? checks a full entry directory against the real app name", %{
    f: f,
    config: config,
    build_lib: lib,
    deps: deps,
    tmp_dir: dir
  } do
    e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))
    assert {:ok, _} = Fetch.install(config, :ash, e, @lock_entry, lib, deps_path: deps)

    versioned = Path.join([dir, "store", "ash-3.5.2"])
    File.mkdir_p!(Path.dirname(versioned))
    File.cp_r!(Path.join(lib, "ash"), versioned)

    assert Fetch.installed_at?(versioned, :ash, e)
    assert Fetch.installed_at?(Path.join(lib, "ash"), :ash, e)
    refute Fetch.installed_at?(Path.join(dir, "store/nope"), :ash, e)
    File.write!(Path.join(versioned, "ebin/Elixir.Ash.beam"), "c")
    refute Fetch.installed_at?(versioned, :ash, e)
  end

  describe "file:// sources" do
    test "reads a file under the bundle, capped, and refuses .. and symlinks", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "batch.json"), "abc")
      assert {:ok, "abc"} = Fetch.get_body("file://" <> Path.join(dir, "batch.json"))

      assert {:error, "response larger than 2 bytes"} =
               Fetch.get_body("file://" <> Path.join(dir, "batch.json"), max_bytes: 2)

      assert {:error, "not found: " <> _} = Fetch.get_body("file://" <> Path.join(dir, "nope"))
      assert {:error, "unsafe file URL"} = Fetch.get_body("file://" <> dir <> "/a/../batch.json")
      File.ln_s!(Path.join(dir, "batch.json"), Path.join(dir, "link.json"))

      assert {:error, "unsafe file URL"} =
               Fetch.get_body("file://" <> Path.join(dir, "link.json"))
    end

    test "refuses a symlinked directory anywhere above the file", %{tmp_dir: dir} do
      real = Path.join(dir, "real")
      File.mkdir_p!(Path.join(real, "files"))
      File.write!(Path.join([real, "files", "x"]), "abc")
      File.ln_s!(real, Path.join(dir, "bundle"))

      assert {:ok, "abc"} = Fetch.get_body("file://" <> Path.join([real, "files", "x"]))

      assert {:error, "unsafe file URL"} =
               Fetch.get_body("file://" <> Path.join([dir, "bundle", "files", "x"]))
    end

    test "refuses relative, non-canonical and NUL paths, and non-regular files", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "batch.json"), "abc")
      File.mkdir_p!(Path.join(dir, "sub"))

      for url <- [
            "file://batch.json",
            "file://host" <> dir <> "/batch.json",
            "file://" <> dir <> "//batch.json",
            "file://" <> dir <> "/./batch.json",
            "file://" <> dir <> "/sub/",
            "file://" <> dir <> "/batch.json" <> <<0>>
          ] do
        assert {:error, "unsafe file URL"} = Fetch.get_body(url), url
      end

      assert {:error, "not a regular file: " <> _} =
               Fetch.get_body("file://" <> Path.join(dir, "sub"))

      assert {:error, "not found: " <> _} =
               Fetch.get_body("file://" <> Path.join([dir, "batch.json", "x"]))
    end

    test "never goes through HTTP: an offline run still reads it", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "batch.json"), "abc")

      assert {:ok, "abc"} =
               Fetch.get_body("file://" <> Path.join(dir, "batch.json"), offline: true)
    end

    test "conditional fetch of a file:// batch never answers :not_modified", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "batch.json"), "abc")
      config = %{source: "file://" <> dir}

      assert {:ok, "abc", nil} =
               Fetch.get_conditional(config, "file://" <> Path.join(dir, "batch.json"), "etag")

      # A missing file is a refusal, not an unreachable source.
      assert {:error, "not found: " <> _} =
               Fetch.get_conditional(config, "file://" <> Path.join(dir, "nope"), nil)
    end

    test "a bundle directory serves manifests and files", %{f: f, config: config, tmp_dir: dir} do
      F.publish(f, %{"ash" => %{"versions" => %{}}})
      sha = batch_sha("ash")
      bundle = Path.join(dir, "bundle")
      File.mkdir_p!(Path.join(bundle, "v2/manifests"))
      File.mkdir_p!(Path.join(bundle, "files"))
      {:ok, bytes} = Fetch.get_body(config.source <> "/v2/manifests/ash.json")
      File.write!(Path.join([bundle, "v2/manifests", "ash.json"]), bytes)

      e = entry(with_app(f, [file_entry(F.file(f, "b"), 1)]))

      for file <- e["ebin"] do
        {:ok, body} = Fetch.get_body(config.source <> "/files/" <> file["sha256"])
        File.write!(Path.join([bundle, "files", file["sha256"]]), body)
      end

      local = %{config | source: "file://" <> bundle} |> Map.put(:cache, false)
      assert {:ok, %{}} = Fetch.manifest(local, "ash", sha, "v2/manifests")

      assert {:ok, %{files: 2}} =
               Fetch.stage_verified(local, :ash, e, Path.join(dir, "stage"), [])

      # A file larger than the manifest says is refused at the cap.
      [first | _] = e["ebin"]
      File.write!(Path.join([bundle, "files", first["sha256"]]), "too long")

      assert {:fail, "file larger than declared size"} =
               Fetch.stage_verified(local, :ash, e, Path.join(dir, "stage2"), [])
    end
  end

  describe "systems/2" do
    # nil is written as JSON null, as the portal writes a missing value.
    defp systems_doc(table) do
      %{"format" => 1, "systems" => table}
      |> :json.encode(fn
        nil, _encode -> "null"
        other, encode -> :json.encode_value(other, encode)
      end)
      |> IO.iodata_to_binary()
    end

    @table %{
      "nerves_system_rpi4" => %{
        "2.2.2" => %{
          "libs" => nil,
          "otp" => "29.1.2",
          "toolchain" => %{"package" => "t", "series" => "15.3", "version" => "15.3.1"}
        }
      }
    }

    defp systems_cache(config), do: Path.join(config.home, "systems")

    test "returns the decoded table from the source and caches it", %{config: config} do
      sha = F.systems(systems_doc(@table))
      F.clear_requests()
      assert {:ok, @table} = Fetch.systems(config, sha)
      assert [%{path: "/precompiled/systems/by-sha/" <> _}] = F.requests()
      assert File.read!(Path.join(systems_cache(config), sha <> ".json")) == systems_doc(@table)

      # Cached: no request, and offline too.
      F.clear_requests()
      assert {:ok, @table} = Fetch.systems(Map.put(config, :offline, true), sha)
      assert F.requests() == []
    end

    test "a cached copy is re-hashed on read", %{config: config} do
      sha = F.systems(systems_doc(@table))
      File.mkdir_p!(systems_cache(config))
      File.write!(Path.join(systems_cache(config), sha <> ".json"), systems_doc(%{}))
      assert {:ok, @table} = Fetch.systems(config, sha)
    end

    test "a cache entry that is not a regular file is left as it is", %{
      config: config,
      tmp_dir: dir
    } do
      sha = F.systems(systems_doc(@table))
      target = Path.join(dir, "elsewhere")
      File.write!(target, systems_doc(@table))
      File.mkdir_p!(systems_cache(config))
      link = Path.join(systems_cache(config), sha <> ".json")
      File.ln_s!(target, link)
      F.clear_requests()
      assert :none = Fetch.systems(config, sha)
      assert F.requests() == []
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link)
    end

    test "bytes with a wrong hash give :none and are not cached", %{config: config} do
      sha = F.systems(systems_doc(@table), String.duplicate("0", 64))
      assert :none = Fetch.systems(config, sha)
      assert File.ls(systems_cache(config)) in [{:ok, []}, {:error, :enoent}]
    end

    test "bytes of the wrong shape give :none", %{config: config} do
      for doc <- [
            %{"format" => 2, "systems" => %{}},
            %{"format" => 1, "systems" => []},
            %{"format" => 1}
          ] do
        bytes = doc |> :json.encode() |> IO.iodata_to_binary()
        assert :none = Fetch.systems(config, F.systems(bytes))
      end

      assert :none = Fetch.systems(config, F.systems("not json"))
      assert :none = Fetch.systems(config, F.systems(systems_doc(%{}) <> " x"))
    end

    test "an offline config with nothing cached gives :none", %{config: config} do
      sha = F.systems(systems_doc(@table))
      F.clear_requests()
      assert :none = Fetch.systems(Map.put(config, :offline, true), sha)
      assert F.requests() == []
    end

    test "a sha that is not 64 hex gives :none", %{config: config} do
      F.clear_requests()
      assert :none = Fetch.systems(config, "../../etc")
      assert :none = Fetch.systems(config, nil)
      assert F.requests() == []
    end

    test "a body over 4 MiB is refused and nothing is cached", %{config: config} do
      pad = String.duplicate("a", 4 * 1_048_576 + 1 - byte_size(systems_doc(%{"x" => ""})))
      bytes = systems_doc(%{"x" => pad})
      assert byte_size(bytes) == 4 * 1_048_576 + 1
      sha = F.systems(bytes)
      assert :none = Fetch.systems(config, sha)
      assert File.ls(systems_cache(config)) in [{:ok, []}, {:error, :enoent}]
    end

    test "a content origin serves it first; the source when the origin fails", %{
      config: config
    } do
      cdn_port = Precompiled.TestServer.port() + 2
      start_supervised!({Precompiled.TestServer, port: cdn_port})
      config = Map.put(config, :content, ["http://127.0.0.1:#{cdn_port}/precompiled"])
      sha = F.systems(systems_doc(@table))

      F.clear_requests()
      assert {:ok, @table} = Fetch.systems(config, sha)
      assert [%{port: ^cdn_port}] = F.requests()

      File.rm_rf!(systems_cache(config))
      F.corrupt_port(cdn_port)
      on_exit(fn -> F.corrupt_port(nil) end)
      F.clear_requests()
      assert {:ok, @table} = Fetch.systems(config, sha)
      assert [%{port: ^cdn_port}, %{port: source}] = F.requests()
      assert source == Precompiled.TestServer.port()
    end

    test "cache: false neither reads nor writes the home", %{config: config} do
      sha = F.systems(systems_doc(@table))
      assert {:ok, @table} = Fetch.systems(Map.put(config, :cache, false), sha)
      refute File.exists?(systems_cache(config))
    end
  end

  defp replace_app(ebin, f, app) do
    Enum.map(ebin, fn
      %{"path" => "ebin/ash.app"} -> file_entry(F.file(f, app), byte_size(app), "ebin/ash.app")
      other -> other
    end)
  end
end
