# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Manifest do
  @moduledoc false
  # Manifest documents come in two formats. Format 1 (the portal until
  # 2026-10) keys each version's entries by target; format 2 lists builds,
  # each naming its target and carrying the dependency's compile env. Only
  # format 2 reaches Match, so format 1 is translated here, with
  # dep_env "prod": every build the portal ever made compiled its package
  # the way Mix compiles dependencies, as prod.
  #
  # A build's optional `build.manager` (a string: "mix", "rebar3", "make",
  # ...) names the manager Mix built it with. It is not checked here, as no
  # other build field is: Match judges it per build, and a value that is
  # not a string makes that build a malformed entry, not the manifest.
  #
  # A format-2 version may also hold builds_with_inputs (0.6.0): builds
  # whose compile_inputs Match checks, and builds_closure (0.7.0): world
  # builds, which Match reads only where it knows the env's closure, and
  # builds_with_edges (0.7.1): builds the portal's call edges let through,
  # matched like builds. A builds_closure or builds_with_edges that is not a
  # list is dropped, so the version's other builds still serve.

  @spec normalize(map()) :: {:ok, map()} | {:fail, String.t()}
  def normalize(%{"format" => 2, "versions" => versions} = doc) when is_map(versions) do
    if Enum.all?(versions, fn {_, v} -> version_ok?(v) end),
      do: {:ok, Map.put(doc, "versions", Map.new(versions, &drop_bad_closure/1))},
      else: {:fail, "manifest malformed"}
  end

  def normalize(%{"format" => n}) when is_integer(n) and n > 2,
    do: {:fail, "manifest format #{n} not supported"}

  def normalize(%{"versions" => versions} = doc)
      when is_map(versions) and not is_map_key(doc, "format") do
    if Enum.all?(versions, fn {_, v} -> is_map(v) and Enum.all?(v, fn {_, e} -> is_map(e) end) end) do
      {:ok,
       doc
       |> Map.put("format", 2)
       |> Map.put(
         "versions",
         Map.new(versions, fn {v, entries} -> {v, %{"builds" => builds(entries)}} end)
       )}
    else
      {:fail, "manifest malformed"}
    end
  end

  def normalize(_), do: {:fail, "manifest malformed"}

  # `builds_with_inputs` (0.6.0) holds builds whose compile_inputs a client
  # checks; a client before 0.6.0 reads `builds` alone.
  defp version_ok?(%{"builds" => b} = v) when is_list(b),
    do: is_list(Map.get(v, "builds_with_inputs", []))

  defp version_ok?(_v), do: false

  # builds_closure and builds_with_edges that are not lists are dropped, so
  # the version's other builds still serve.
  defp drop_bad_closure({version, v}) when is_map(v) do
    {version,
     Enum.reduce(["builds_closure", "builds_with_edges"], v, fn key, acc ->
       case acc do
         %{^key => list} when not is_list(list) -> Map.delete(acc, key)
         _ -> acc
       end
     end)}
  end

  defp drop_bad_closure(pair), do: pair

  defp builds(entries) do
    for {target, entry} <- entries do
      entry
      |> Map.put("target", target)
      |> Map.update("build", %{"dep_env" => "prod"}, &with_dep_env/1)
    end
  end

  # A build that is not a map is left for Match to call malformed.
  defp with_dep_env(build) when is_map(build), do: Map.put_new(build, "dep_env", "prod")
  defp with_dep_env(build), do: build
end
