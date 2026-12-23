# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.ReplaceFixture do
  @moduledoc false
  # Pairs of one app: the portal's full build and a firmware copy of it,
  # stripped, shaken or changed, for Device.Replace's tests.

  alias Precompiled.DeviceFixture

  @doc """
  Compiles `sources` once with docs and debug_info into `<dir>/build/<app>-<vsn>`,
  then writes the firmware copy to `<dir>/firmware/<app>-<vsn>`.

  `opts[:firmware]`: `:full` (default), `:stripped`, `:keep_docs` (stripped,
  Docs put back), `:no_debug_info` (compiled again with debug_info off,
  which still writes a `Dbgi` chunk holding none), `{:shaken, mod,
  {fun, arity}}` (compiled again without that public function) or
  `{:extra_export, mod, {fun, arity}}`. `opts[:debug_info]` (default true)
  is the build's.
  `opts[:firmware_only]` and `opts[:build_only]` are sources only that copy
  has. A source starting with `-module(` is Erlang. Each `.app` names its
  own modules, and `opts[:mod]` as its callback module. `modules` are the build's.
  """
  @spec pair(Path.t(), atom(), String.t(), [String.t()], keyword()) ::
          %{firmware: Path.t(), build: Path.t(), modules: [module()]}
  def pair(dir, app, vsn, sources, opts \\ []) do
    build = Path.join([dir, "build", "#{app}-#{vsn}"])
    firmware = Path.join([dir, "firmware", "#{app}-#{vsn}"])

    debug_info? = Keyword.get(opts, :debug_info, true)
    build_mods = compile(Path.join(build, "ebin"), dir, app, vsn, sources, debug_info?)
    extra = compile(Path.join(build, "ebin"), dir, app, vsn, Keyword.get(opts, :build_only, []))
    write_app(build, app, vsn, build_mods ++ extra, opts[:mod])

    fw_ebin = Path.join(firmware, "ebin")
    File.mkdir_p!(fw_ebin)

    fw_mods =
      case Keyword.get(opts, :firmware, :full) do
        :full ->
          copy_beams(build, fw_ebin, build_mods)

        :stripped ->
          paths = copy_beams(build, fw_ebin, build_mods) |> beam_paths(fw_ebin)
          {:ok, _} = :beam_lib.strip_files(Enum.map(paths, &String.to_charlist/1))
          build_mods

        :keep_docs ->
          mods = copy_beams(build, fw_ebin, build_mods)
          for path <- beam_paths(mods, fw_ebin), do: keep_docs(path)
          mods

        :no_debug_info ->
          compile(fw_ebin, dir, app, vsn, sources, false)

        {change, mod, fun_arity} when change in [:shaken, :extra_export] ->
          # Only `mod` is compiled again: a recompile moves line numbers, so md5.
          changed = Enum.map(sources, &change_source(&1, change, mod, fun_arity))
          recompiled = Path.join(dir, "recompile")
          compile(recompiled, dir, app, vsn, changed)
          File.cp!(Path.join(recompiled, "#{mod}.beam"), Path.join(fw_ebin, "#{mod}.beam"))
          copy_beams(build, fw_ebin, build_mods -- [mod])
          build_mods
      end

    only = compile(fw_ebin, dir, app, vsn, Keyword.get(opts, :firmware_only, []))
    write_app(firmware, app, vsn, fw_mods ++ only, opts[:mod])

    %{firmware: firmware, build: build, modules: build_mods}
  end

  @doc """
  The firmware map `Device.Replace.firmware/1` would return for the copy at
  `lib_dir`, read from disk without the code path.
  """
  @spec firmware(Path.t(), atom(), String.t(), keyword()) :: map()
  def firmware(lib_dir, app, vsn, opts \\ []) do
    modules = app_modules(lib_dir, app)

    %{
      app: app,
      vsn: vsn,
      lib_dir: lib_dir,
      modules: modules,
      files: Map.new(modules, &{&1, String.to_charlist(beam_path(lib_dir, &1))}),
      kept: Keyword.get(opts, :kept, [])
    }
  end

  @doc "The build's beams as `[{module, binary}]`, in its `.app`'s order."
  @spec beams(Path.t(), atom()) :: [{module(), binary()}]
  def beams(lib_dir, app) do
    for mod <- app_modules(lib_dir, app), do: {mod, File.read!(beam_path(lib_dir, mod))}
  end

  defp app_modules(lib_dir, app) do
    {:ok, [{:application, ^app, props}]} =
      :file.consult(String.to_charlist(Path.join([lib_dir, "ebin", "#{app}.app"])))

    props[:modules]
  end

  defp beam_path(lib_dir, mod), do: Path.join([lib_dir, "ebin", "#{mod}.beam"])

  # Writes each source's beams into `ebin`; Elixir ones through
  # DeviceFixture.compile_app/5, which purges what it compiled.
  defp compile(ebin, dir, app, vsn, sources, debug_info? \\ true)

  defp compile(_ebin, _dir, _app, _vsn, [], _debug_info?), do: []

  defp compile(ebin, dir, app, vsn, sources, debug_info?) do
    File.mkdir_p!(ebin)
    {erlang, elixir} = Enum.split_with(sources, &String.starts_with?(&1, "-module("))

    elixir_mods =
      if elixir == [] do
        []
      else
        tmp = Path.join(dir, "compile-#{System.unique_integer([:positive])}")
        root = with_docs(debug_info?, fn -> DeviceFixture.compile_app(tmp, app, vsn, elixir) end)
        mods = app_modules(root, app)
        for mod <- mods, do: File.cp!(beam_path(root, mod), Path.join(ebin, "#{mod}.beam"))
        File.rm_rf!(tmp)
        mods
      end

    erlang_mods =
      for source <- erlang do
        {mod, bin} = compile_erlang(source, debug_info?)
        File.write!(Path.join(ebin, "#{mod}.beam"), bin)
        mod
      end

    elixir_mods ++ erlang_mods
  end

  # mix test compiles with docs: false, debug_info: false; a full build has both.
  defp with_docs(debug_info?, fun) do
    previous = Code.compiler_options()
    Code.compiler_options(docs: true, debug_info: debug_info?)

    try do
      fun.()
    after
      Code.compiler_options(docs: previous.docs, debug_info: previous.debug_info)
    end
  end

  defp compile_erlang(source, debug_info?) do
    {:ok, tokens, _} = :erl_scan.string(String.to_charlist(source))

    forms =
      tokens
      |> Enum.chunk_while(
        [],
        fn
          {:dot, _} = dot, acc -> {:cont, Enum.reverse([dot | acc]), []}
          tok, acc -> {:cont, [tok | acc]}
        end,
        fn acc -> {:cont, acc} end
      )
      |> Enum.reject(&(&1 == []))
      |> Enum.map(fn toks ->
        {:ok, form} = :erl_parse.parse_form(toks)
        form
      end)

    debug = if debug_info?, do: [:debug_info], else: []
    {:ok, mod, bin} = :compile.forms(forms, [:binary | debug])
    {mod, bin}
  end

  defp copy_beams(build, fw_ebin, mods) do
    for mod <- mods, do: File.cp!(beam_path(build, mod), Path.join(fw_ebin, "#{mod}.beam"))
    mods
  end

  defp beam_paths(mods, ebin), do: Enum.map(mods, &Path.join(ebin, "#{&1}.beam"))

  defp keep_docs(path) do
    full = File.read!(path)
    {:ok, {_mod, [{~c"Docs", docs}]}} = :beam_lib.chunks(full, [~c"Docs"])
    {:ok, {_mod, stripped}} = :beam_lib.strip(full)
    {:ok, _mod, chunks} = :beam_lib.all_chunks(stripped)
    {:ok, bin} = :beam_lib.build_module(chunks ++ [{~c"Docs", docs}])
    File.write!(path, bin)
  end

  defp change_source(source, change, mod, {fun, arity}) do
    source
    |> Code.string_to_quoted!()
    |> Macro.prewalk(fn
      {:defmodule, meta, [name, [do: body]]} = node ->
        if module_name(name) == mod,
          do: {:defmodule, meta, [name, [do: change_body(body, change, fun, arity)]]},
          else: node

      node ->
        node
    end)
    |> Macro.to_string()
  end

  # Drops the def and the @doc right before it.
  defp change_body(body, :shaken, fun, arity) do
    forms =
      body
      |> block()
      |> Enum.reverse()
      |> Enum.reduce({[], false}, fn form, {acc, dropped?} ->
        cond do
          def?(form, fun, arity) -> {acc, true}
          dropped? and match?({:@, _, [{:doc, _, _}]}, form) -> {acc, false}
          true -> {[form | acc], false}
        end
      end)
      |> elem(0)

    {:__block__, [], forms}
  end

  defp change_body(body, :extra_export, fun, arity) do
    args = Macro.generate_unique_arguments(arity, __MODULE__)
    extra = quote(do: def(unquote(fun)(unquote_splicing(args)), do: nil))
    {:__block__, [], block(body) ++ [extra]}
  end

  defp block({:__block__, _, forms}), do: forms
  defp block(form), do: [form]

  defp def?({:def, _, [{:when, _, [head | _]} | _]}, fun, arity),
    do: def?({:def, [], [head]}, fun, arity)

  defp def?({:def, _, [{fun, _, args} | _]}, fun, arity), do: length(List.wrap(args)) == arity
  defp def?(_form, _fun, _arity), do: false

  defp module_name({:__aliases__, _, parts}), do: Module.concat(parts)
  defp module_name(atom) when is_atom(atom), do: atom

  defp write_app(root, app, vsn, modules, mod) do
    File.mkdir_p!(Path.join(root, "ebin"))

    props = [
      description: String.to_charlist("#{app}"),
      vsn: String.to_charlist(vsn),
      modules: modules,
      registered: [],
      applications: [:kernel, :stdlib, :elixir]
    ]

    props = if mod, do: props ++ [mod: {mod, []}], else: props

    File.write!(
      Path.join([root, "ebin", "#{app}.app"]),
      :io_lib.format(~c"~p.~n", [{:application, app, props}])
    )
  end
end
