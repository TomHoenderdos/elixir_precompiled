# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.MixInstall do
  @moduledoc false
  # What Precompiled.mix_install/2 checks before it installs anything: the
  # deps in every shape Mix.install/2 takes, each dep option and each
  # Mix.install/2 option decided (honoured, ignored because it leaves every
  # build as Mix would make it, or refused), and the deps the device already
  # has. Pure functions; no Mix, no Hex.
  #
  # A dep option is honoured or ignored only when the build a device
  # installs is then still the one Mix would compile for that dep: anything
  # that names another source (git, path, a private organisation, another
  # repo or package name), compiles it another way (env, compile, manager,
  # system_env) or picks deps by a Mix env or target (only, targets) is
  # refused, and so is any option this module does not know.

  alias Precompiled.CompileEnv
  alias Precompiled.Device.Source
  alias Precompiled.Match

  @type dep :: %{app: atom(), req: String.t() | nil, start?: boolean()}

  # Options a device cannot honour whatever their value.
  @refused_dep_options [
    :git,
    :github,
    :path,
    :in_umbrella,
    :ref,
    :branch,
    :tag,
    :submodules,
    :sparse,
    :subdir,
    :depth,
    :organization,
    :compile,
    :manager,
    :only,
    :targets
  ]

  @spec deps(term()) :: {:ok, [dep()]} | {:error, term()}
  def deps(deps) when is_list(deps) do
    Enum.reduce_while(deps, {:ok, []}, fn d, {:ok, acc} ->
      case dep(d) do
        {:ok, one} -> {:cont, {:ok, acc ++ [one]}}
        error -> {:halt, error}
      end
    end)
  end

  def deps(other), do: {:error, {:bad_dep, other}}

  defp dep(app) when is_atom(app), do: dep(app, app, nil, [])
  defp dep({app, req} = d) when is_binary(req), do: dep(d, app, req, [])
  defp dep({app, opts} = d) when is_list(opts), do: dep(d, app, nil, opts)
  defp dep({app, req, opts} = d) when is_binary(req) and is_list(opts), do: dep(d, app, req, opts)
  defp dep(other), do: {:error, {:bad_dep, other}}

  defp dep(d, app, req, opts) do
    cond do
      not is_atom(app) or app in [nil, true, false] -> {:error, {:bad_dep, d}}
      not Keyword.keyword?(opts) -> {:error, {:bad_dep, d}}
      req != nil and not requirement?(req) -> {:error, {:bad_requirement, app, req}}
      true -> dep_options(app, req, opts)
    end
  end

  defp requirement?(req), do: match?({:ok, _}, Version.parse_requirement(req))

  defp dep_options(app, req, opts) do
    Enum.reduce_while(opts, {:ok, %{app: app, req: req, start?: true}}, fn {key, value},
                                                                           {:ok, dep} ->
      case dep_option(app, key, value) do
        :ok -> {:cont, {:ok, dep}}
        {:start?, start?} -> {:cont, {:ok, %{dep | start?: start?}}}
        :refused -> {:halt, {:error, {:dep_option, app, key, value}}}
      end
    end)
  end

  defp dep_option(_app, key, _value) when key in @refused_dep_options, do: :refused
  # Mix starts every dep but those, after the install.
  defp dep_option(_app, :runtime, value) when is_boolean(value), do: {:start?, value}
  # Mix's override picks a version where two requirements disagree. A
  # device pins every dependency to the exact version and checksum the
  # build that needs it was compiled with: the plan is consistent or
  # refused, never overridden.
  defp dep_option(_app, :override, value) when is_boolean(value), do: :ok
  # A top-level optional dep is included and started all the same.
  defp dep_option(_app, :optional, value) when is_boolean(value), do: :ok
  defp dep_option(_app, :warn_if_outdated, value) when is_boolean(value), do: :ok
  defp dep_option(_app, :app, true), do: :ok
  defp dep_option(_app, :env, :prod), do: :ok
  defp dep_option(_app, :repo, "hexpm"), do: :ok
  defp dep_option(_app, :system_env, value) when value in [[], %{}], do: :ok

  defp dep_option(app, :hex, name) when is_atom(name) or is_binary(name),
    do: if(to_string(name) == Atom.to_string(app), do: :ok, else: :refused)

  defp dep_option(_app, _key, _value), do: :refused

  ## Options

  @type mix_opts :: %{config: keyword(), start?: boolean(), verbose?: boolean()}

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
  # install/2's own, with a Mix.install/2 way instead: a plan is install/2's
  # dry run, starting is start_applications:.
  @install_only [:dry_run, :report, :start]

  @doc false
  # Mix.install/2's options, decided, and the rest: install/2's own options,
  # for the call (which checks them). `elixir` is the running version.
  @spec options(term(), String.t()) :: {:ok, mix_opts(), keyword()} | {:error, term()}
  def options(opts, elixir) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {mix, call} = Keyword.split(opts, @mix_keys)

      with nil <- Enum.find_value(call, &install_only/1),
           nil <- Enum.find_value(mix, &mix_option/1),
           :ok <- elixir(mix[:elixir], elixir) do
        verbose? = Keyword.get(mix, :verbose, false)

        cond do
          verbose? and call[:quiet] == true -> {:error, {:mix_option, :quiet, true}}
          verbose? -> {:ok, mix_opts(mix), Keyword.put(call, :quiet, false)}
          true -> {:ok, mix_opts(mix), call}
        end
      end
    else
      {:error, {:bad_option, opts}}
    end
  end

  def options(opts, _elixir), do: {:error, {:bad_option, opts}}

  defp mix_opts(mix) do
    %{
      config: Keyword.get(mix, :config, []),
      start?: Keyword.get(mix, :start_applications, true),
      verbose?: Keyword.get(mix, :verbose, false)
    }
  end

  defp install_only({key, value}) when key in @install_only,
    do: {:error, {:mix_option, key, value}}

  defp install_only(_opt), do: nil

  # nil when the option is honoured or ignored, else its error.
  @booleans [:consolidate_protocols, :force, :start_applications, :stop_unused_applications]
  defp mix_option({key, value}) when key in @booleans or key == :verbose,
    do: if(is_boolean(value), do: nil, else: {:error, {:bad_option, key}})

  # Application.put_all_env/2's shape, with no app or key twice (it raises
  # on either). Which apps it may set is config_protected/2's.
  defp mix_option({:config, config}) do
    if Keyword.keyword?(config) and unique_keys?(config) and
         Enum.all?(config, fn {_app, kw} -> Keyword.keyword?(kw) and unique_keys?(kw) end),
       do: nil,
       else: {:error, {:bad_option, :config}}
  end

  defp mix_option({:compilers, value}),
    do: if(is_list(value) and Enum.all?(value, &is_atom/1), do: nil, else: bad(:compilers))

  # Mix.install/2 checks it and never uses it.
  defp mix_option({:runtime_config, value}),
    do: if(Keyword.keyword?(value), do: nil, else: bad(:runtime_config))

  defp mix_option({:elixir, value}),
    do: if(is_nil(value) or is_binary(value), do: nil, else: bad(:elixir))

  # A config file needs the env and target its config_env() would see,
  # and runtime.exs beside it; a lock pins every dependency. A device has
  # neither project: refused, never ignored.
  defp mix_option({key, nil}) when key in [:config_path, :lockfile], do: nil
  defp mix_option({key, value}) when key in [:config_path, :lockfile], do: refused(key, value)

  # A device takes a build that read a variable unset because its
  # firmware's compile had none (CompileInputs.device/3): a variable set
  # for this compile breaks that, so only none is taken.
  defp mix_option({:system_env, value}) when value in [[], %{}], do: nil

  defp mix_option({:system_env, value}) when is_list(value) or is_map(value),
    do: refused(:system_env, value)

  defp mix_option({:system_env, _value}), do: bad(:system_env)

  defp unique_keys?(kw), do: length(Keyword.keys(kw)) == length(Enum.uniq(Keyword.keys(kw)))

  defp bad(key), do: {:error, {:bad_option, key}}
  defp refused(key, value), do: {:error, {:mix_option, key, value}}

  defp elixir(nil, _running), do: :ok

  defp elixir(req, running) do
    case Version.parse_requirement(req) do
      {:ok, parsed} ->
        if Version.match?(running, parsed), do: :ok, else: {:error, {:elixir, req, running}}

      :error ->
        {:error, {:bad_option, :elixir}}
    end
  end

  ## What the device has

  @type skipped :: {dep(), String.t(), :installed | :firmware}

  @doc false
  # The deps the device has, each skipped when its version meets the
  # requirement (any version when none is given), and the rest, to
  # install. An app this library loaded in this VM (`active`) is looked at
  # before the firmware's apps (Device.Env's `present`, which lists it too).
  # A version that misses is an error: nothing present is ever replaced.
  # "Meets" is Version.match?/2, as Mix checks a dep it already has. OTP
  # writes x.y.0 as x.y and x.0.0 as x, so those read padded; any other
  # version Version cannot read (OTP's four parts, 11.7.8.1) is checked
  # against no requirement: cut to three parts it would meet `<= 11.7.8`,
  # which it does not.
  @spec present([dep()], %{atom() => String.t()}, %{atom() => map()}) ::
          {:ok, [dep()], [skipped()]} | {:error, term()}
  def present(deps, active, present) do
    Enum.reduce_while(deps, {:ok, [], []}, fn dep, {:ok, absent, skipped} ->
      case have(dep.app, active, present) do
        nil ->
          {:cont, {:ok, absent ++ [dep], skipped}}

        {vsn, where} ->
          case meets(vsn, dep.req) do
            true -> {:cont, {:ok, absent, skipped ++ [{dep, vsn, where}]}}
            false -> {:halt, {:error, {version_reason(where), dep.app, vsn, dep.req}}}
            :unreadable -> {:halt, {:error, {:version_unreadable, dep.app, vsn, dep.req}}}
          end
      end
    end)
  end

  defp have(app, active, present) do
    case {active, present} do
      {%{^app => vsn}, _} -> {vsn, :installed}
      {_, %{^app => %{vsn: vsn}}} -> {vsn, :firmware}
      _ -> nil
    end
  end

  defp version_reason(:installed), do: :installed_version
  defp version_reason(:firmware), do: :firmware_version

  defp meets(_vsn, nil), do: true

  defp meets(vsn, req) do
    with {:ok, version} <- version(vsn),
         {:ok, requirement} <- Version.parse_requirement(req) do
      Version.match?(version, requirement)
    else
      _ -> :unreadable
    end
  end

  defp version(vsn) do
    cond do
      Regex.match?(~r/\A\d+\z/, vsn) -> Version.parse(vsn <> ".0.0")
      Regex.match?(~r/\A\d+\.\d+\z/, vsn) -> Version.parse(vsn <> ".0")
      true -> Version.parse(vsn)
    end
  end

  ## config: against what the device has

  @type present_app ::
          {atom(), String.t(), :installed | :firmware, {:ok, [map()]} | :unknown}

  @doc false
  # Mix.install/2 compiles every dep with `config` in the application env.
  # A device cannot recompile what it already has, so for every present app
  # (the firmware's, and those installed earlier) each compile_env item it
  # read must have read the value `config` sets, or the call is refused:
  # its compiled code would not match the config it then runs with. An
  # installed app's items are those its build was matched on (the store
  # keeps them) and its .app's; a firmware app's are its .app's, which Mix
  # writes for the compile_env/3 reads of Application only. A key `config`
  # leaves at its current value (`current`, CompileEnv.lookup/2) changes
  # nothing and is not compared. An app whose items are not known
  # (:unknown, or not well formed) refuses any `config` for that app.
  @spec config_conflict(
          keyword(),
          [present_app()],
          (String.t(), [String.t()] -> {:ok, term()} | :error)
        ) :: :ok | {:error, term()}
  def config_conflict([], _apps, _current), do: :ok

  def config_conflict(config, apps, current) do
    Enum.find_value(apps, :ok, fn {app, vsn, where, items} ->
      cond do
        not known?(items) ->
          if Keyword.has_key?(config, app),
            do: {:error, {:config_unchecked, app, vsn, where}}

        text = changed(elem(items, 1), config, current) ->
          {:error, {:config_compile_env, app, vsn, where, text}}

        true ->
          nil
      end
    end)
  end

  defp known?({:ok, items}) when is_list(items), do: Enum.all?(items, &item?/1)
  defp known?(_items), do: false

  defp item?(%{"app" => app, "path" => [_ | _] = path, "value" => value})
       when is_binary(app) and is_binary(value),
       do: Enum.all?(path, &is_binary/1)

  defp item?(_item), do: false

  @doc false
  # A present app's compile_env items, as config_conflict/3 takes them:
  # from its .app's properties (read_app/1), plus, for an installed one,
  # those its store entry recorded (`recorded`, nil when the entry has
  # none). Either missing, or a .app compile_env that is not a list, is
  # :unknown.
  @spec app_items({:ok, keyword()} | :error, [map()] | nil | :firmware) ::
          {:ok, [map()]} | :unknown
  def app_items({:ok, props}, recorded) do
    own = Keyword.get(props, :compile_env, [])

    cond do
      not (is_list(own) and Enum.all?(own, &match?({app, _, _} when is_atom(app), &1))) ->
        :unknown

      recorded == :firmware ->
        {:ok, Match.compile_env_items(props)}

      is_list(recorded) ->
        {:ok, recorded ++ Match.compile_env_items(props)}

      true ->
        :unknown
    end
  end

  def app_items(:error, _recorded), do: :unknown

  # The first item whose value `config` changes to another than the one
  # recorded, as Match's compile_env text.
  defp changed(items, config, current) do
    Enum.find_value(items, fn %{"app" => app, "path" => path} = item ->
      with {:ok, new} <- configured(config, app, path),
           {:miss, reason} <- Match.compile_env_reason([item], fn _app, _path -> new end),
           false <- new === current.(app, path) do
        reason.text
      else
        _ -> nil
      end
    end)
  end

  # What the app env holds under `path` once `config` is put, when `config`
  # sets its app's key; :untouched when it does not.
  defp configured(config, app, [key | rest]) do
    with {_app, kw} <- Enum.find(config, fn {a, _kw} -> Atom.to_string(a) == app end),
         {_key, value} <- Enum.find(kw, fn {k, _v} -> Atom.to_string(k) == key end) do
      {:ok, CompileEnv.dig(value, rest)}
    else
      _ -> :untouched
    end
  end

  ## config: for the apps the installer stands on

  # Every application OTP 27 to 29 ships: their installs' lib dirs. Off a
  # release, :code.root_dir()'s lib holds exactly these (a test pins it on
  # each OTP the suite runs on); in a release it holds every app of the
  # firmware, so it cannot tell OTP's apps apart on a device.
  @otp_apps ~w(asn1 common_test compiler crypto debugger dialyzer diameter edoc eldap
               erl_interface erts et eunit ftp inets jinterface kernel megaco mnesia observer
               odbc os_mon parsetools public_key reltool runtime_tools sasl snmp ssh ssl stdlib
               syntax_tools tftp tools wx xmerl)a
  # Elixir's own lib dir.
  @elixir_apps [:eex, :elixir, :ex_unit, :iex, :logger, :mix]
  # Apps this library reads env from (Precompiled.Config's fallbacks to
  # :nerves_precompiled and :nerves) or calls into for trust, transport and
  # device facts: CAStore's CA bundle (Precompiled.HTTP), Nerves.Runtime's
  # KV and firmware target (Device.Env), NervesTime's clock (the batch's
  # time checks). Its runtime closure is installer_apps/1's.
  @installer_reads [:nerves_precompiled, :nerves, :castore, :nerves_runtime, :nerves_time]

  @doc false
  @spec otp_apps() :: [atom()]
  def otp_apps(), do: @otp_apps

  @doc false
  # The first app `config` may not set, with why. An app of OTP or Elixir,
  # this library, an app in its runtime closure (`installer`), or one it
  # reads for trust, transport or device facts: what config: puts there
  # would change how this call and every later one in this VM verifies,
  # connects or reads the device, which only the firmware decides.
  @spec config_protected(keyword(), Enumerable.t()) :: :ok | {:error, term()}
  def config_protected(config, installer) do
    Enum.find_value(config, :ok, fn {app, _kw} ->
      case protected(app, installer) do
        nil -> nil
        kind -> {:error, {:config_protected, app, kind}}
      end
    end)
  end

  @doc false
  @spec protected(atom(), Enumerable.t()) :: :otp | :elixir | :installer | nil
  def protected(app, installer) do
    cond do
      app in @otp_apps -> :otp
      app in @elixir_apps -> :elixir
      app in @installer_reads or app in installer -> :installer
      true -> nil
    end
  end

  @doc false
  # This library and its runtime closure: every app its .app needs
  # (applications, included and optional applications), and theirs,
  # read with `read` (read_app/1 on a device). An app whose .app does not
  # read ends its branch.
  @spec installer_apps((atom() -> {:ok, keyword()} | :error)) :: MapSet.t(atom())
  def installer_apps(read), do: closure([:precompiled], MapSet.new(), read)

  defp closure([], seen, _read), do: seen

  defp closure([app | rest], seen, read) do
    if MapSet.member?(seen, app) do
      closure(rest, seen, read)
    else
      needs =
        case read.(app) do
          {:ok, props} ->
            for key <- [:applications, :included_applications, :optional_applications],
                dep <- List.wrap(props[key]),
                is_atom(dep),
                do: dep

          :error ->
            []
        end

      closure(needs ++ rest, MapSet.put(seen, app), read)
    end
  end

  @doc false
  # The .app an app on the code path was loaded from, or will be: the
  # firmware's own, or the store's (verified when it was installed).
  @spec read_app(atom()) :: {:ok, keyword()} | :error
  def read_app(app) do
    with dir when is_list(dir) <- :code.lib_dir(app),
         {:ok, bytes} <- File.read(Path.join([List.to_string(dir), "ebin", "#{app}.app"])),
         {:ok, props} <- Source.parse_app(bytes, Atom.to_string(app)) do
      {:ok, props}
    else
      _ -> :error
    end
  end
end
