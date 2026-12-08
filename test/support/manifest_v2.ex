# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
# Temporary (format 3, slice C2): a verbatim copy of the format-2 module
# at 150abd3, renamed, the oracle of the format-3 equivalence suite
# (test/precompiled/format3_equivalence_test.exs). Delete with the suite.
defmodule Precompiled.ManifestV2 do
  @moduledoc false
  # A manifest document lists builds per version, each naming its target and
  # carrying the dependency's compile env. Its "format" is 2, the one shape
  # the portal serves; a document with any other "format", or none (the
  # retired target-keyed shape had none), is refused whole, never read.
  #
  # A build's optional `build.manager` (a string: "mix", "rebar3", "make",
  # ...) names the manager Mix built it with. It is not checked here, as no
  # other build field is: Match judges it per build, and a value that is
  # not a string makes that build a malformed entry, not the manifest.
  #
  # A version may also hold builds_with_inputs (0.6.0): builds whose
  # compile_inputs Match checks, and builds_closure (0.7.0): world builds,
  # which Match reads only where it knows the env's closure. A
  # builds_closure that is not a list is dropped, so the version's other
  # builds still serve. A version's `deterministic` object holds the same
  # lists for builds compiled with ERL_COMPILER_OPTIONS=deterministic, which
  # Match reads, in place of the version's own, only in a project that sets
  # exactly that option; one whose `builds` is not a list, or whose
  # `builds_with_inputs` is there and not a list, is dropped, as is its
  # `builds_closure` alone when that is not a list.
  #
  # `foreign_priv` (0.8.0), at a version and inside its `deterministic`
  # object: an object of the same lists, builds whose compile wrote Kino.JS
  # archives into kino's priv, and kino's own builds; read only after the
  # regular lists missed (`Precompiled.Match`). One whose `builds` is not a
  # list, or whose `builds_with_inputs` is there and not a list, is dropped
  # alone, as is its `builds_closure` alone when that is not a list.

  @format 2

  @spec normalize(map()) :: {:ok, map()} | {:fail, String.t()}
  def normalize(%{"format" => @format, "versions" => versions} = doc) when is_map(versions) do
    if Enum.all?(versions, fn {_, v} -> version_ok?(v) end),
      do: {:ok, Map.put(doc, "versions", Map.new(versions, &drop_bad_lists/1))},
      else: {:fail, "manifest malformed"}
  end

  def normalize(%{"format" => n}) when n !== @format,
    do: {:fail, "manifest format #{inspect(n)} not supported"}

  def normalize(_), do: {:fail, "manifest malformed"}

  # `builds_with_inputs` (0.6.0) holds builds whose compile_inputs a client
  # checks; a client before 0.6.0 reads `builds` alone.
  defp version_ok?(%{"builds" => b} = v) when is_list(b),
    do: is_list(Map.get(v, "builds_with_inputs", []))

  defp version_ok?(_v), do: false

  @dropped_unless_list ["builds_closure", "builds_host_native"]

  defp drop_bad_lists({version, v}) do
    v =
      v
      |> Map.reject(fn {k, list} -> k in @dropped_unless_list and not is_list(list) end)
      |> keep_foreign()

    case v do
      %{"deterministic" => lists} ->
        if is_map(lists) and version_ok?(lists),
          do:
            {version,
             Map.put(v, "deterministic", lists |> Map.reject(&bad_closure?/1) |> keep_foreign())},
          else: {version, Map.delete(v, "deterministic")}

      _ ->
        {version, v}
    end
  end

  # 0.8.0: a version's (or its `deterministic` object's) `foreign_priv`, the
  # builds whose compile wrote into kino's priv, kept only as an object of
  # lists; anything else is dropped alone, never the version.
  defp keep_foreign(%{"foreign_priv" => lists} = v) do
    if is_map(lists) and version_ok?(lists),
      do: Map.put(v, "foreign_priv", Map.reject(lists, &bad_closure?/1)),
      else: Map.delete(v, "foreign_priv")
  end

  defp keep_foreign(v), do: v

  defp bad_closure?({"builds_closure", list}), do: not is_list(list)
  defp bad_closure?(_entry), do: false
end
