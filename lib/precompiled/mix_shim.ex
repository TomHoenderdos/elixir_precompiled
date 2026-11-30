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
    * `install_project_dir/0` returns `nil`. Livebook's runtime calls it
      after each evaluation while a `Mix` module is loaded, and keeps
      nothing for `nil`: a later runtime starts `Mix.install/2` from that
      directory, which only Elixir's Mix reads;
    * `installed?/0` says whether a `Precompiled.mix_install/2` call in
      this VM returned `:ok`, as `Mix.installed?/0` says whether
      `Mix.install/2` ran.

  Nothing else of Mix is there: a call to another `Mix` function raises
  `UndefinedFunctionError`. `Code.ensure_loaded?(Mix)` is then true in the
  whole VM, so another library that checks for Mix may change what it
  does, or call a `Mix` function the shim does not have. This library's
  own host functions tell the shim from Elixir's Mix.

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
  # Elixir's Mix is loaded or loads: what the library's host code checks
  # before it calls Mix. A Mix defined at run time, as define/0's, comes
  # from no file and is not Elixir's.
  @spec real_mix?() :: boolean()
  def real_mix?(), do: Code.ensure_loaded?(Mix) and :code.which(Mix) != []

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

      @doc "`nil`: there is no Mix project directory to keep."
      @spec install_project_dir() :: nil
      def install_project_dir(), do: nil

      @doc "Whether a `Precompiled.mix_install/2` call in this VM returned `:ok`."
      @spec installed?() :: boolean()
      def installed?(), do: Precompiled.mix_install_completed?()
    end
  end
end
