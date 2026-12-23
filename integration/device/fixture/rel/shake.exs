# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule DeviceFixture.Shake do
  @moduledoc false
  # A release step (fixture mix.exs, DEVICE_SHAKE=Mod.fun/arity): recompiles
  # Mod from its build's debug info without fun/arity and puts the result,
  # stripped as the release strips it, over the release's copy. This is the
  # firmware copy a tree shaker leaves behind.

  def run(%Mix.Release{} = release, spec) do
    {mod, fun, arity} = parse(spec)
    built = built(mod)

    [released] = Path.wildcard(Path.join([release.path, "lib", "*", "ebin", "#{mod}.beam"]))

    {:ok, {^mod, [debug_info: {:debug_info_v1, backend, data}]}} =
      :beam_lib.chunks(built, [:debug_info])

    {:ok, forms} = backend.debug_info(:erlang_v1, mod, data, [])

    unless Enum.any?(forms, &match?({:function, _, ^fun, ^arity, _}, &1)),
      do: Mix.raise("DEVICE_SHAKE: #{spec} is not a function of #{inspect(mod)}")

    forms = Enum.flat_map(forms, &without(&1, fun, arity))
    {:ok, ^mod, bin} = :compile.forms(forms, [:binary, :deterministic, :return_errors])
    {:ok, {^mod, stripped}} = :beam_lib.strip(bin)
    File.write!(released, with_docs(stripped, released))
    Mix.shell().info("DEVICE_SHAKE: #{Path.relative_to(released, release.path)} without #{spec}")
    release
  end

  defp parse(spec) do
    with [_, mod, fun, arity] <- Regex.run(~r/^(.+)\.([^.\/]+)\/(\d+)$/, spec),
         {:module, mod} <- Code.ensure_loaded(Module.concat([mod])) do
      {mod, String.to_atom(fun), String.to_integer(arity)}
    else
      _ -> Mix.raise("DEVICE_SHAKE: #{inspect(spec)} is not Mod.fun/arity of a loaded module")
    end
  end

  # The build's own copy, with its debug info; the release's is stripped.
  defp built(mod) do
    case :code.which(mod) do
      path when is_list(path) -> path
      _ -> Mix.raise("DEVICE_SHAKE: no beam for #{inspect(mod)}")
    end
  end

  defp without({:function, _, fun, arity, _}, fun, arity), do: []

  defp without({:attribute, line, :export, exports}, fun, arity),
    do: [{:attribute, line, :export, List.delete(exports, {fun, arity})}]

  defp without({:attribute, _, kind, {{fun, arity}, _}}, fun, arity)
       when kind in [:spec, :callback],
       do: []

  defp without(form, _fun, _arity), do: [form]

  # A release built with strip_beams: [keep: ["Docs"]] keeps the Docs chunk.
  defp with_docs(bin, released) do
    case :beam_lib.chunks(String.to_charlist(released), [~c"Docs"], [:allow_missing_chunks]) do
      {:ok, {_, [{~c"Docs", docs}]}} when is_binary(docs) ->
        {:ok, _, chunks} = :beam_lib.all_chunks(bin)
        {:ok, out} = :beam_lib.build_module(chunks ++ [{~c"Docs", docs}])
        out

      _ ->
        bin
    end
  end
end
