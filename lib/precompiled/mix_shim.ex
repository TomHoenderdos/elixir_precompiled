# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.MixShim do
  @moduledoc """
  Defines a `Mix` module on a runtime that has none, such as Nerves
  Livebook's, so a notebook's `Mix.install/2` installs with
  `Precompiled.mix_install/2`.

  Call `define/0` once at boot, for example in the firmware's
  `Application.start/2`:

      def start(_type, _args) do
        _ = Precompiled.MixShim.define()
        ...
      end

  The `Mix` it defines has three functions:

    * `install(deps, opts \\\\ [])` is `Precompiled.mix_install/2`: it
      takes the deps and options that function takes, returns `:ok` or
      raises `Precompiled.InstallError`;
    * `install_project_dir/0` always returns a path, where Elixir's
      returns `nil` until `Mix.install/2` has run, so code that joins
      onto it works: the cache home `Precompiled.Config` names
      (`config :precompiled, home:`, `PRECOMPILED_HOME`, else the user
      cache dir), or `/data/precompiled` when there is none. It never
      raises. Livebook's runtime calls it after an evaluation while a
      `Mix` module is loaded and keeps it for a later runtime, whose
      `Mix.install/2` starts from it only when that is Elixir's Mix;
    * `installed?/0` says whether a `Precompiled.mix_install/2` call in
      this VM returned `:ok`, as `Mix.installed?/0` says whether
      `Mix.install/2` ran.

  Nothing else of Mix is there: a call to another `Mix` function raises
  `UndefinedFunctionError`. `Code.ensure_loaded?(Mix)` is then true in the
  whole VM, so another library that checks for Mix may change what it
  does, or call a `Mix` function the shim does not have. This library's
  own host functions tell the shim, and any other `Mix`, from Elixir's.

  Nothing calls `define/0` on its own, and it never replaces a `Mix`:

    * `:ok` when it defined `Mix`, or this function had already defined
      it;
    * `{:error, :mix_present}` when a `Mix` is loaded from, or found on
      the code path as, a beam file: Elixir's Mix on a host and in tests,
      or one compiled into the firmware. Nothing is defined, so the call
      needs no `Mix.env()` or target check around it;
    * `{:error, :mix_defined}` when another `Mix` module defined at run
      time, with no beam file, is loaded: it is left as it is.

  It raises when `Mix` does not compile, as when another process defines
  a `Mix` at the same moment.
  """

  # Marks the Mix that define/0 defined, apart from Elixir's and from
  # any other defined at run time.
  @marker :__precompiled_mix_shim__

  @doc """
  Defines `Mix` when this runtime has none. See the module documentation.
  """
  @spec define() :: :ok | {:error, :mix_present | :mix_defined}
  def define() do
    # Two calls at once define it once: the second sees the first's.
    :global.trans({{__MODULE__, :define}, self()}, &locked_define/0, [node()])
  end

  @doc false
  # Mix.install_project_dir/0 of the shim. Elixir's returns nil until
  # Mix.install/2 has run; this always returns a path, so code that joins
  # onto it works, and never raises: the cache home
  # Precompiled.Config.load/1 names (`config :precompiled, home:`,
  # PRECOMPILED_HOME, else the user cache dir), else the device store's
  # default dir. Livebook keeps it for a later runtime's Mix.install/2,
  # which only Elixir's Mix reads.
  @spec project_dir() :: Path.t()
  def project_dir() do
    case Precompiled.Config.configured_home() do
      home when is_binary(home) and home != "" -> home
      _ -> Precompiled.Device.Source.default_dir()
    end
  rescue
    _ -> Precompiled.Device.Source.default_dir()
  catch
    _, _ -> Precompiled.Device.Source.default_dir()
  end

  @doc false
  # Elixir's Mix is loaded or loads: what the library's host code checks
  # before it calls Mix. A Mix defined at run time, as define/0's, comes
  # from no file and is not Elixir's; one compiled into a firmware has no
  # Mix.installed?/0, which Elixir's has (since 1.13).
  @spec real_mix?() :: boolean()
  def real_mix?() do
    Code.ensure_loaded?(Mix) and :code.which(Mix) != [] and
      function_exported?(Mix, :installed?, 0)
  end

  # :code.which/1 names the file a loaded module came from, else the
  # first one on the code path, without loading it: in embedded mode,
  # where Code.ensure_loaded?/1 loads nothing, Elixir's Mix on the code
  # path is found too. A module defined at run time came from no file.
  defp locked_define() do
    case :code.which(Mix) do
      :non_existing -> create()
      [] -> if function_exported?(Mix, @marker, 0), do: :ok, else: {:error, :mix_defined}
      _file -> {:error, :mix_present}
    end
  end

  defp create() do
    {:module, Mix, _beam, _} = Module.create(Mix, body(), Macro.Env.location(__ENV__))
    :ok
  end

  # Compiled at run time, so the Mix-free check never sees it: it calls
  # Precompiled only, never Mix.
  defp body() do
    marker = @marker

    quote do
      @moduledoc """
      `Mix.install/2` for a runtime with no Mix, defined by
      `Precompiled.MixShim.define/0`.
      """

      @doc false
      @spec unquote(marker)() :: true
      def unquote(marker)(), do: true

      @doc "Installs `deps` with `Precompiled.mix_install/2`."
      @spec install([term()], keyword()) :: :ok
      def install(deps, opts \\ []), do: Precompiled.mix_install(deps, opts)

      @doc "This library's cache home, as a path: there is no Mix project."
      @spec install_project_dir() :: Path.t()
      def install_project_dir(), do: Precompiled.MixShim.project_dir()

      @doc "Whether a `Precompiled.mix_install/2` call in this VM returned `:ok`."
      @spec installed?() :: boolean()
      def installed?(), do: Precompiled.mix_install_completed?()
    end
  end
end
