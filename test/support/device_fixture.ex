# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.DeviceFixture do
  @moduledoc false
  # Builders for the device layer's tests: manifest build entries and
  # manifests, a running device (Device.Env) and a Device.Rules context.

  alias Precompiled.Device.Env

  @base_present %{
    kernel: "10.4",
    stdlib: "7.0",
    elixir: "1.20.3",
    logger: "1.20.3",
    crypto: "5.6"
  }

  @spec build(keyword()) :: map()
  def build(opts \\ []) do
    opts = Map.new(opts)

    b =
      %{
        "elixir" => Map.get(opts, :elixir, "1.20.3"),
        "otp" => Map.get(opts, :otp, "29"),
        # Before the compiler fix, as env/1's device.
        "otp_compiler" => Map.get(opts, :otp_compiler, "29.1.3"),
        "dep_env" => "prod",
        "system_version" => Map.get(opts, :system_version),
        "deps" => Map.get(opts, :deps, %{}),
        "compile_env" => Map.get(opts, :compile_env, []),
        "package_checksum" => Map.get(opts, :checksum, "pkgsum"),
        "run_id" => Map.get(opts, :run_id, "r1"),
        "mix_target" => "host"
      }
      |> drop_nil(["elixir", "package_checksum", "otp_compiler"])
      |> then(fn b ->
        if is_nil(opts[:declared]), do: b, else: Map.put(b, "declared", opts[:declared])
      end)

    %{
      "target" => Map.get(opts, :target, "pure_elixir"),
      "ebin" =>
        opts[:ebin] ||
          [
            %{
              "path" => "ebin/app.app",
              "sha256" => String.duplicate("a", 64),
              "size" => 10,
              "mode" => 420
            }
          ],
      "priv" => opts[:priv] || [],
      "build" => b
    }
  end

  defp drop_nil(map, keys) do
    Enum.reduce(keys, map, fn k, acc -> if is_nil(acc[k]), do: Map.delete(acc, k), else: acc end)
  end

  @spec manifest(%{String.t() => [map()]}) :: map()
  def manifest(versions) do
    %{
      "format" => 3,
      "versions" => Map.new(versions, fn {v, builds} -> {v, %{"builds" => builds}} end)
    }
  end

  @spec env(keyword()) :: Env.t()
  def env(overrides \\ []) do
    {present, rest} = Keyword.pop(overrides, :present, %{})

    present =
      @base_present
      |> Map.merge(present)
      |> Map.new(fn {app, vsn} -> {app, %{vsn: vsn, loaded?: true}} end)

    # One VM gives both: a major with another major's full release is no
    # device, and the compiler boundaries would read its side as unknown.
    if Keyword.has_key?(rest, :otp) and not Keyword.has_key?(rest, :otp_full),
      do: raise(ArgumentError, "env/1: :otp given without :otp_full; use host_env/1")

    struct!(
      %Env{
        system: {"nerves_system_rpi4", "2.2.1"},
        otp: "29",
        otp_full: "29.1.3",
        compiler: nil,
        elixir: "1.20.3",
        cpu: "aarch64-unknown-linux-gnu",
        present: present,
        mounts: []
      },
      rest
    )
  end

  @doc """
  This VM as the device: its OTP major and full release, its compiler
  application, Elixir and CPU, no Nerves system. What publish_app/5's
  builds were compiled on.
  """
  @spec host_env(keyword()) :: Env.t()
  def host_env(overrides \\ []) do
    env(
      [
        system: nil,
        otp: System.otp_release(),
        otp_full: Precompiled.OtpFloor.running_otp(),
        compiler: Precompiled.OtpFloor.running_compiler(),
        elixir: System.version(),
        cpu: to_string(:erlang.system_info(:system_architecture))
      ] ++ overrides
    )
  end

  @spec app_spec([atom()], keyword()) :: (map() -> {:ok, keyword()})
  def app_spec(apps, opts \\ []) do
    props = [
      description: ~c"fixture",
      vsn: ~c"1.0.0",
      applications: apps,
      included_applications: Keyword.get(opts, :included, []),
      optional_applications: Keyword.get(opts, :optional, [])
    ]

    fn _build -> {:ok, props} end
  end

  @spec ctx(keyword()) :: map()
  def ctx(overrides \\ []) do
    Map.merge(
      %{
        env: env(),
        app_spec: app_spec([:kernel, :stdlib, :elixir]),
        installed: %{},
        active: %{},
        config: fn _, _ -> :error end,
        pin: nil
      },
      Map.new(overrides)
    )
  end

  @doc """
  Writes a real app into `<dir>/<app>-<vsn>`: one beam per module the
  sources define and an `ebin/<app>.app`. Returns the app dir.

  Each source is compiled with `Code.compile_string/1` and its modules are
  purged from this VM again. A source that defines a module this VM
  already has (or could load, such as `Logger`) is never compiled here:
  that would replace and then purge the VM's own module. Its modules are
  built as empty Erlang modules with `:compile.forms/2`, which loads
  nothing.

  Options: `:deps` (extra `applications`), `:env`, `:mod`.
  """
  @spec compile_app(Path.t(), atom(), String.t(), [String.t()], keyword()) :: Path.t()
  def compile_app(dir, app, vsn, sources, opts \\ []) do
    root = Path.join(dir, "#{app}-#{vsn}")
    ebin = Path.join(root, "ebin")
    File.mkdir_p!(ebin)

    modules =
      for source <- sources, {mod, bin} <- compile_source(source) do
        File.write!(Path.join(ebin, "#{mod}.beam"), bin)
        mod
      end

    props =
      [
        description: String.to_charlist("#{app}"),
        vsn: String.to_charlist(vsn),
        modules: modules,
        registered: [],
        applications: [:kernel, :stdlib, :elixir] ++ Keyword.get(opts, :deps, []),
        env: Keyword.get(opts, :env, [])
      ] ++ if(opts[:mod], do: [mod: opts[:mod]], else: [])

    File.write!(
      Path.join(ebin, "#{app}.app"),
      :io_lib.format(~c"~p.~n", [{:application, app, props}])
    )

    root
  end

  defp compile_source(source) do
    names = source |> Code.string_to_quoted!() |> defined_modules()

    if Enum.any?(names, &known_module?/1) do
      Enum.map(names, &empty_module/1)
    else
      fresh_compile(source)
    end
  end

  defp defined_modules({:__block__, _, forms}), do: Enum.flat_map(forms, &defined_modules/1)
  defp defined_modules({:defmodule, _, [name | _]}), do: [module_name(name)]
  defp defined_modules(_), do: []

  defp module_name({:__aliases__, _, parts}), do: Module.concat(parts)
  defp module_name(atom) when is_atom(atom), do: atom

  defp known_module?(mod), do: :code.is_loaded(mod) != false or :code.which(mod) != :non_existing

  defp empty_module(mod) do
    forms = [{:attribute, 1, :module, mod}, {:attribute, 1, :export, []}]
    {:ok, ^mod, bin} = :compile.forms(forms, [:binary])
    {mod, bin}
  end

  defp fresh_compile(source) do
    # A test impl of a protocol this VM consolidated would warn here.
    previous = Code.get_compiler_option(:ignore_already_consolidated)
    Code.put_compiler_option(:ignore_already_consolidated, true)

    try do
      compiled = Code.compile_string(source)
      for {mod, _} <- compiled, do: purge(mod)
      compiled
    after
      Code.put_compiler_option(:ignore_already_consolidated, previous)
    end
  end

  defp purge(mod) do
    :code.purge(mod)
    :code.delete(mod)
    :code.purge(mod)
  end

  @doc """
  The file list of an app dir in manifest form (`path`, `sha256`, `size`,
  `mode`), as the loader's `files:` option takes it.
  """
  @spec files(Path.t()) :: [map()]
  def files(root) do
    for file <- Path.wildcard(Path.join(root, "{ebin,priv}/**"), match_dot: true),
        File.regular?(file) do
      bytes = File.read!(file)

      %{
        "path" => Path.relative_to(file, root),
        "sha256" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower),
        "size" => byte_size(bytes),
        "mode" => File.stat!(file).mode
      }
    end
  end

  @doc """
  Compiles a real app with `compile_app/5` into `<dir>/src`, stores its
  files with `Fixture.file/2`, and returns a manifest `pure_elixir` build
  for it on this VM's Elixir and OTP, with package checksum `sum-<app>`.

  Options:
    * `:deps` - `[app: build]`: each becomes a `build["deps"]` entry and an
      `applications` item of the `.app`;
    * `:apps` - extra `applications` with no deps entry;
    * `:priv` - `[{path, bytes}]` priv files;
    * `:on_load_fails` - adds a `<Camel>.Nif` module whose `-on_load`
      returns `failed`;
    * `:mod` - the `.app`'s `mod`, with `:source` replacing the default
      module source;
    * `:description` - the `.app`'s description (to get distinct bytes).
    * `:included` - dependency apps listed as `included_applications`
      rather than `applications`.
    * `:optional` - dependency apps also listed as `optional_applications`,
      as Mix lists an optional dependency.
    * `:app_env` - the `.app`'s `env`, its defaults.
    * `:compile_env` - `[{app, path, {:ok, value} | :error}]`, the reads
      its compile recorded: in the `.app`, as Elixir writes them, and as
      the build's `compile_env` items.
  """
  @spec publish_app(map(), Path.t(), atom(), String.t(), keyword()) :: map()
  def publish_app(fixture, dir, app, vsn, opts \\ []) do
    camel = Macro.camelize(Atom.to_string(app))
    source = opts[:source] || "defmodule #{camel} do\n  def hello, do: :hello\nend\n"
    deps = Keyword.get(opts, :deps, [])

    root =
      compile_app(Path.join(dir, "src"), app, vsn, [source],
        deps: Keyword.keys(deps) ++ Keyword.get(opts, :apps, []),
        mod: opts[:mod],
        env: Keyword.get(opts, :app_env, [])
      )

    if opts[:on_load_fails], do: add_failing_nif(root, app, Module.concat([camel, "Nif"]))

    if opts[:description],
      do: rewrite_app(root, app, &Keyword.put(&1, :description, opts[:description]))

    if included = opts[:included] do
      rewrite_app(root, app, fn props ->
        props
        |> Keyword.update!(:applications, &(&1 -- included))
        |> Keyword.put(:included_applications, included)
      end)
    end

    if optional = opts[:optional] do
      rewrite_app(root, app, &Keyword.put(&1, :optional_applications, optional))
    end

    compile_env = Keyword.get(opts, :compile_env, [])
    add_compile_env(root, app, compile_env)

    for {path, bytes} <- Keyword.get(opts, :priv, []) do
      target = Path.join(root, path)
      File.mkdir_p!(Path.dirname(target))
      File.write!(target, bytes)
    end

    entries = for e <- files(root), do: %{e | "mode" => 420}

    for e <- entries,
        do: Precompiled.Fixture.file(fixture, File.read!(Path.join(root, e["path"])))

    {ebin, priv} = Enum.split_with(entries, &String.starts_with?(&1["path"], "ebin/"))

    dep_map =
      Map.new(deps, fn {dep, dep_build} ->
        {Atom.to_string(dep),
         %{"version" => app_vsn(dep_build), "checksum" => dep_build["build"]["package_checksum"]}}
      end)

    build(
      elixir: System.version(),
      otp: System.otp_release(),
      otp_compiler: Precompiled.OtpFloor.running_otp(),
      checksum: "sum-#{app}",
      deps: dep_map,
      run_id: "r-#{app}-#{vsn}",
      ebin: ebin,
      priv: priv,
      compile_env: Precompiled.Match.compile_env_items(compile_env: compile_env)
    )
  end

  defp add_failing_nif(root, app, mod) do
    forms = [
      {:attribute, 1, :module, mod},
      {:attribute, 1, :export, [init: 0]},
      {:attribute, 1, :on_load, {:init, 0}},
      {:function, 1, :init, 0, [{:clause, 1, [], [], [{:atom, 1, :failed}]}]}
    ]

    {:ok, ^mod, bin} = :compile.forms(forms, [:binary])
    File.write!(Path.join([root, "ebin", "#{mod}.beam"]), bin)
    rewrite_app(root, app, &Keyword.update!(&1, :modules, fn mods -> mods ++ [mod] end))
  end

  defp add_compile_env(_root, _app, []), do: :ok

  defp add_compile_env(root, app, compile_env),
    do: rewrite_app(root, app, &Keyword.put(&1, :compile_env, compile_env))

  defp rewrite_app(root, app, fun) do
    path = Path.join([root, "ebin", "#{app}.app"])
    {:ok, [{:application, ^app, props}]} = :file.consult(String.to_charlist(path))
    File.write!(path, :io_lib.format(~c"~p.~n", [{:application, app, fun.(props)}]))
  end

  # The version a build's .app names, read back from the fixture's files.
  defp app_vsn(build) do
    app = Enum.find(build["ebin"], &String.ends_with?(&1["path"], ".app"))
    bytes = Precompiled.Fixture.get(:files)[app["sha256"]]
    {:ok, tokens, _} = :erl_scan.string(String.to_charlist(bytes))
    {:ok, {:application, _, props}} = :erl_parse.parse_term(tokens)
    to_string(props[:vsn])
  end

  @doc """
  Publishes `packages` (`%{name => manifest}`) on the fixture and copies
  root.json, batch.json, those manifests and every file their builds name
  out of the fixture into `<dir>/bundle`, in the API layout. Returns the
  bundle dir.

  Options: those of `Fixture.publish/3`, plus `offline: true` to add an
  `offline.json` (`:offline_packages` names what it signs, all of
  `packages` by default; `:offline_sequence`, `:offline_signers`), and
  `:root_env` for the bundle's root.json (the fixture's served root by
  default).
  """
  @spec write_bundle!(map(), Path.t(), map(), keyword()) :: Path.t()
  def write_bundle!(fixture, dir, packages, opts \\ []) do
    alias Precompiled.Fixture

    {own, publish_opts} =
      Keyword.split(opts, [
        :offline,
        :offline_packages,
        :offline_sequence,
        :offline_signers,
        :root_env
      ])

    Fixture.publish(fixture, packages, publish_opts)
    bundle = Path.join(dir, "bundle")
    File.mkdir_p!(Path.join(bundle, "manifests"))
    File.mkdir_p!(Path.join(bundle, "files"))
    write_json!(Path.join(bundle, "root.json"), own[:root_env] || Fixture.get(:root))
    write_json!(Path.join(bundle, "batch.json"), Fixture.get(:batch))

    if list = Fixture.get(:signing_keys) do
      File.mkdir_p!(Path.join(bundle, "keys"))
      File.write!(Path.join([bundle, "keys", "signing.json"]), list)
    end

    stored = Fixture.get(:manifests)
    files = Fixture.get(:files)

    for {name, manifest} <- packages do
      File.write!(Path.join([bundle, "manifests", name <> ".json"]), stored[name])

      for {_v, %{"builds" => builds}} <- manifest["versions"],
          b <- builds,
          f <- b["ebin"] ++ b["priv"] do
        File.write!(Path.join([bundle, "files", f["sha256"]]), files[f["sha256"]])
      end
    end

    if own[:offline] do
      names = own[:offline_packages] || Map.keys(packages)
      signed = Map.new(names, &{&1, Fixture.sha(stored[&1])})

      doc =
        Fixture.offline_document(fixture, signed,
          sequence: own[:offline_sequence] || 1,
          signers: own[:offline_signers]
        )

      File.write!(Path.join(bundle, "offline.json"), doc)
    end

    bundle
  end

  defp write_json!(path, term), do: File.write!(path, :json.encode(term))

  @doc """
  A fresh fixture (with an offline key) under `dir`, its trusted root at
  `<dir>/root.json`, and a bundle of one package (`jason`, no builds) at
  `<dir>/bundle`, as `write_bundle!/4` writes it (`opts` are its options).
  Returns the bundle dir.
  """
  @spec bundle(Path.t(), keyword()) :: Path.t()
  def bundle(dir, opts \\ []) do
    File.mkdir_p!(dir)
    f = Precompiled.Fixture.new(dir, offline_key: true)
    write_bundle!(f, dir, %{"jason" => manifest(%{"1.0.0" => []})}, opts)
  end

  @doc """
  The `Device.Source` config of a `file://` install from `bundle`: the
  trusted root, store and home beside it (`<bundle>/..`). `opts` override
  `Source.config/1`'s options (`:root`, `:home`, ...).
  """
  @spec bundle_config(Path.t(), keyword()) :: map()
  def bundle_config(bundle, opts \\ []) do
    dir = Path.dirname(bundle)

    defaults = [
      source: "file://" <> bundle,
      root: Path.join(dir, "root.json"),
      dir: Path.join(dir, "store"),
      home: Path.join(dir, "home")
    ]

    {:ok, config} = Precompiled.Device.Source.config(Keyword.merge(defaults, opts))
    config
  end

  @spec elf_header(32 | 64, atom()) :: binary()
  def elf_header(class, machine) do
    {em, ^machine} = Enum.find(Precompiled.Device.Elf.machines(), &(elem(&1, 1) == machine))
    class_byte = if class == 64, do: 2, else: 1
    # 16-byte identification, e_type 3 (shared object), e_machine, then
    # zeros to the 64-byte header size.
    <<0x7F, "ELF", class_byte, 1, 1, 0, 0::64, 3::little-16, em::little-16, 0::size(44)-unit(8)>>
  end

  @doc """
  A build entry the portal served (the public manifests of
  2026-11-29, batch 3380), its file shas kept: the firmware-judged
  entry with compile inputs of `circuits_gpio` 2.3.1 or `circuits_i2c`
  2.1.1 for `nerves_system_rpi3` 2.2.4. Both carry a `set_by: "nerves"`
  `CROSSCOMPILE` item and a `mix_target` item; circuits_i2c's also a
  `set_by: "build"` item with recorded inputs. `:circuits_uart_rpi3` is
  circuits_uart 1.7.0's entry for the same system and release, whose one
  item is `os_type` `unix:linux`.
  """
  @spec served(:circuits_gpio_rpi3 | :circuits_i2c_rpi3 | :circuits_uart_rpi3) :: map()
  def served(:circuits_gpio_rpi3) do
    %{
      "build" => %{
        "compile_env" => [
          %{"app" => "circuits_gpio", "path" => ["default_backend"], "value" => "g3cFZXJyb3I"},
          %{
            "app" => "logger",
            "path" => ["always_evaluate_messages"],
            "value" => "g2gCdwJva3cFZmFsc2U"
          },
          %{
            "app" => "logger",
            "path" => ["compile_time_application"],
            "value" => "g2gCdwJva3cDbmls"
          },
          %{
            "app" => "logger",
            "path" => ["compile_time_purge_level"],
            "value" => "g3cFZXJyb3I"
          },
          %{
            "app" => "logger",
            "path" => ["compile_time_purge_matching"],
            "value" => "g2gCdwJva2o"
          }
        ],
        "compile_inputs" => [
          %{
            "kind" => "env",
            "name" => "CROSSCOMPILE",
            "set_by" => "nerves",
            "value" => [%{"root" => "NERVES_TOOLCHAIN"}, "/bin/armv7-nerves-linux-gnueabihf"]
          },
          %{"kind" => "mix_target", "value" => "rpi3"}
        ],
        "declared" => [
          %{
            "app" => "elixir_make",
            "name" => "elixir_make",
            "optional" => false,
            "requirement" => "~> 0.6"
          }
        ],
        "dep_env" => "prod",
        "deps" => %{
          "elixir_make" => %{
            "checksum" => "ce1eaa234bc87f0279718e793fd6f8ad35b4e8ee8d412329e3879eee8d40adba",
            "version" => "0.10.1"
          }
        },
        "elf" => %{
          "needs" => %{"ld-linux-armhf.so.3" => ["GLIBC_2.4"], "libc.so.6" => ["GLIBC_2.4"]}
        },
        "elixir" => "1.20.3",
        "image_digest" =>
          "sha256:448e2ef2499670c43fe7620dc969559a1b362855fd293efcd4d3ac2b8ab04b3f",
        "mix_target" => "rpi3",
        "native" => true,
        "otp" => "29",
        "otp_full" => "29.1.3",
        "otp_compiler" => "29.1.3",
        "package_checksum" => "22af71092b9c81e6156f77354b3a860a530dc08c48806fb249cb87d82acf7dd6",
        "portable" => true,
        "run_id" => "circuits_gpio-2.3.1-1795991062916",
        "system_version" => "2.2.4",
        "toolchain" => %{
          "package" => "nerves_toolchain_armv7_nerves_linux_gnueabihf",
          "version" => "15.3.1"
        }
      },
      "ebin" => [
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.GPIO.Backend.beam",
          "sha256" => "29735d17c53a984be3f76663b6c47d97732ecc2ccf97f70b17a245ce782329e4",
          "size" => 3044
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.GPIO.CDev.beam",
          "sha256" => "da7f815c95cadf1d6b84f20ccc72d95c9e0ad975d14b670715b7ef5bbb1219c0",
          "size" => 12680
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.GPIO.Diagnostics.beam",
          "sha256" => "4c9d7d0b60d19c7f025f5a47018ad963783ba4dc08b7f46d6de75d908e276f8d",
          "size" => 52244
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.GPIO.Handle.Circuits.GPIO.CDev.beam",
          "sha256" => "ddaf94434104feb137212188d21695fcf066704760b139655e4cea6f270b1c02",
          "size" => 8560
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.GPIO.Handle.beam",
          "sha256" => "dad3f45422773c778b7324f5dd762bdbede8e261831a12ef6dcad189d55b7c87",
          "size" => 7716
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.GPIO.Nif.beam",
          "sha256" => "cf3e09b321a64693236810f270550491f79ba3a4c96a7f4e5b1bc2ffbf7e082e",
          "size" => 5060
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.GPIO.NilBackend.beam",
          "sha256" => "3f0f87df4f4b5c43f2f02f62b03d86e4f167f931bf07c3e6907a893ea1ae8368",
          "size" => 3344
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.GPIO.beam",
          "sha256" => "aaed1ffeb9539c722abc932d20f4a35d0fd34cfe7dc57dd140527ba1d06aceae",
          "size" => 26324
        },
        %{
          "mode" => 33188,
          "path" => "ebin/circuits_gpio.app",
          "sha256" => "66bdd569aab14e484f26c49f378e56aa5f0e3215a809b3e604611d96437986fa",
          "size" => 491
        }
      ],
      "priv" => [
        %{
          "mode" => 33261,
          "path" => "priv/gpio_nif.so",
          "sha256" => "e6b590e65df77898ecee97e79eb5d785f7111c8d8c7f9ba621b0c4b1b4e3e4be",
          "size" => 35080
        }
      ],
      "target" => "nerves_system_rpi3"
    }
  end

  def served(:circuits_i2c_rpi3) do
    %{
      "build" => %{
        "compile_env" => [
          %{"app" => "circuits_i2c", "path" => ["default_backend"], "value" => "g3cFZXJyb3I"}
        ],
        "compile_inputs" => [
          %{
            "inputs" => "recorded",
            "kind" => "env",
            "name" => "CIRCUITS_I2C_I2CDEV",
            "set_by" => "build",
            "value" => "g2gCdwJva20AAAAGbm9ybWFs"
          },
          %{
            "kind" => "env",
            "name" => "CROSSCOMPILE",
            "set_by" => "nerves",
            "value" => [%{"root" => "NERVES_TOOLCHAIN"}, "/bin/armv7-nerves-linux-gnueabihf"]
          },
          %{"kind" => "mix_target", "value" => "rpi3"}
        ],
        "declared" => [
          %{
            "app" => "elixir_make",
            "name" => "elixir_make",
            "optional" => false,
            "requirement" => "~> 0.6"
          }
        ],
        "dep_env" => "prod",
        "deps" => %{
          "elixir_make" => %{
            "checksum" => "ce1eaa234bc87f0279718e793fd6f8ad35b4e8ee8d412329e3879eee8d40adba",
            "version" => "0.10.1"
          }
        },
        "elf" => %{
          "needs" => %{"ld-linux-armhf.so.3" => ["GLIBC_2.4"], "libc.so.6" => ["GLIBC_2.4"]}
        },
        "elixir" => "1.20.3",
        "image_digest" =>
          "sha256:448e2ef2499670c43fe7620dc969559a1b362855fd293efcd4d3ac2b8ab04b3f",
        "mix_target" => "rpi3",
        "native" => true,
        "otp" => "29",
        "otp_full" => "29.1.3",
        "otp_compiler" => "29.1.3",
        "package_checksum" => "b57f7f0a3344d21a58d025b76ab17bc441ee3bc568b93d98016242f047823537",
        "portable" => true,
        "run_id" => "circuits_i2c-2.1.1-1795991066476",
        "system_version" => "2.2.4",
        "toolchain" => %{
          "package" => "nerves_toolchain_armv7_nerves_linux_gnueabihf",
          "version" => "15.3.1"
        }
      },
      "ebin" => [
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.I2C.Backend.beam",
          "sha256" => "03a9d990afdde9fa900856e679ac3a48d530f0a44f1b9b70ebbc193113dac8cb",
          "size" => 2232
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.I2C.Bus.Circuits.I2C.I2CDev.beam",
          "sha256" => "e7949269730e49b438cb603f7fe432b89ba97393e411998e8e39d8b5ca489a62",
          "size" => 4904
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.I2C.Bus.beam",
          "sha256" => "a198752f10174e8891c0b88dd916cab4a75a2191d793adeedd212d9f757b3ef6",
          "size" => 6888
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.I2C.I2CDev.beam",
          "sha256" => "c20add800ef287d13cf516c017b8fa390705418e5929488e9c411235970b17e0",
          "size" => 5692
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.I2C.Nif.beam",
          "sha256" => "e628015c09f73c43564f2863a760d702587d6d97242ab9250d67b523a2adf211",
          "size" => 3124
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.I2C.NilBackend.beam",
          "sha256" => "f6b1ea134c72fa56cad66a22a4ae81cb691d9379d1a6dfb559d79aaa804085b4",
          "size" => 2436
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.I2C.beam",
          "sha256" => "a14945486729a5b1214289abca008f18e131761bda769dcfeb3e02949ea1a9ef",
          "size" => 18816
        },
        %{
          "mode" => 33188,
          "path" => "ebin/circuits_i2c.app",
          "sha256" => "23e82b1d46d79d31bbbd8ba9a49eb5a1c6d3481c3165dbda0b2d624c78510508",
          "size" => 437
        }
      ],
      "priv" => [
        %{
          "mode" => 33261,
          "path" => "priv/i2c_nif.so",
          "sha256" => "e7bef60cc9f13d3c62e55dc482a9a261e47fe70e33be35cef09c03cd2d14f5e1",
          "size" => 14508
        }
      ],
      "target" => "nerves_system_rpi3"
    }
  end

  def served(:circuits_uart_rpi3) do
    %{
      "build" => %{
        "compile_env" => [],
        "compile_inputs" => [%{"family" => "unix", "kind" => "os_type", "name" => "linux"}],
        "declared" => [
          %{
            "app" => "elixir_make",
            "name" => "elixir_make",
            "optional" => false,
            "requirement" => "~> 0.6"
          }
        ],
        "dep_env" => "prod",
        "deps" => %{
          "elixir_make" => %{
            "checksum" => "ce1eaa234bc87f0279718e793fd6f8ad35b4e8ee8d412329e3879eee8d40adba",
            "version" => "0.10.1"
          }
        },
        "elf" => %{
          "needs" => %{
            "ld-linux-armhf.so.3" => ["GLIBC_2.4"],
            "libc.so.6" => ["GLIBC_2.17", "GLIBC_2.34", "GLIBC_2.38", "GLIBC_2.4", "GLIBC_2.42"],
            "libgcc_s.so.1" => ["GCC_3.5"]
          }
        },
        "elixir" => "1.20.3",
        "image_digest" =>
          "sha256:448e2ef2499670c43fe7620dc969559a1b362855fd293efcd4d3ac2b8ab04b3f",
        "mix_target" => "rpi3",
        "native" => true,
        "otp" => "29",
        "otp_full" => "29.1.3",
        "otp_compiler" => "29.1.3",
        "package_checksum" => "a3a4b82bfe4df9b6c7d1626ece9b630a3d8ab3efde589bd1039e364c958e8b2a",
        "portable" => true,
        "run_id" => "circuits_uart-1.7.0-1795991062916",
        "system_version" => "2.2.4",
        "toolchain" => %{
          "package" => "nerves_toolchain_armv7_nerves_linux_gnueabihf",
          "version" => "15.3.1"
        }
      },
      "ebin" => [
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.UART.Enumerator.beam",
          "sha256" => "6be76dd84cd7698cf127ae1cb3eca0bebf691f18b4bff9a8398c9934246db1aa",
          "size" => 2460
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.UART.Framing.FourByte.beam",
          "sha256" => "ab49e22366dd8a82b4a1215c198d188d2d3eb4ff4db6df51caeb9c00986960b5",
          "size" => 3964
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.UART.Framing.Line.State.beam",
          "sha256" => "326606561fc34bd9727ba6e876c47e19bec34650b23469ec9c97311d18a6fc37",
          "size" => 2884
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.UART.Framing.Line.beam",
          "sha256" => "dd8494d85bbe1ee8cf61febab0876f8fc4775044450a11c9bfc6cb35e8b4fd0b",
          "size" => 8932
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.UART.Framing.None.beam",
          "sha256" => "7dc5d0e728c5e467999cf95d1f9eee77204837fd23c05c4c828307ecbb20fc02",
          "size" => 3036
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.UART.Framing.beam",
          "sha256" => "a6b6ad07c1db1690378723b5e77a5237109fdea1b041ee22f2e7231a3c56b506",
          "size" => 2944
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.UART.State.beam",
          "sha256" => "c64a022aae09865d4c8673a080da9f975fb26da551e92363511ea4dd78115927",
          "size" => 3748
        },
        %{
          "mode" => 33188,
          "path" => "ebin/Elixir.Circuits.UART.beam",
          "sha256" => "9d0a6e77270d4cb04a42295514540304ed94724684cef562cd034f8730ad0a74",
          "size" => 47036
        },
        %{
          "mode" => 33188,
          "path" => "ebin/circuits_uart.app",
          "sha256" => "5ef42e5c3991b84872b384250c94d4115cbcc2fb4613665d2b2283e58180fbb6",
          "size" => 474
        }
      ],
      "priv" => [
        %{
          "mode" => 33261,
          "path" => "priv/circuits_uart",
          "sha256" => "7cf09ee439852f406edf546c6cce3d17eb7a661bd1e8fc751ff956e976a6952f",
          "size" => 113_980
        }
      ],
      "target" => "nerves_system_rpi3"
    }
  end

  @doc """
  A device's config as `Rules`' `ctx.config` reads it, with logger's
  defaults as the `served/1` builds' compile_env recorded them.
  """
  @spec served_config(String.t(), [String.t()]) :: {:ok, term()} | :error
  def served_config("logger", ["always_evaluate_messages"]), do: {:ok, false}
  def served_config("logger", ["compile_time_application"]), do: {:ok, nil}
  def served_config("logger", ["compile_time_purge_matching"]), do: {:ok, []}
  def served_config(_app, _path), do: :error
end
