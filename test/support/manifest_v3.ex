# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
# Temporary (format 3, slice C2): the format-2 to format-3 converter of the
# equivalence suite (test/precompiled/format3_equivalence_test.exs). Delete
# with the suite.
defmodule Precompiled.ManifestV3 do
  @moduledoc false
  # A format-2 document as the portal writes the same rows in format 3: per
  # version one `builds` list, the format-2 lists in this order, each kept
  # in its own order, and every entry of a `builds_closure` list marked
  # `"closure_only": true`:
  #
  #   L1 builds, L2 builds_with_inputs, L3 builds_closure,
  #   L4 builds_host_native,
  #   L11-L13 foreign_priv.{builds, builds_with_inputs, builds_closure},
  #   L14-L16 relocated.{...},
  #   L5-L7 deterministic.{...},
  #   L8-L10 deterministic.foreign_priv.{...}
  #
  # Entries are taken as they are: the kind markers (`target`,
  # `foreign_priv`, `build.foreign_priv_target`, `relocation`) and
  # `build.erl_compiler_options` are already on every format-2 entry.

  @spec from_v2(map()) :: map()
  def from_v2(%{"versions" => versions} = doc) when is_map(versions) do
    doc
    |> Map.put("format", 3)
    |> Map.put(
      "versions",
      Map.new(versions, fn {v, lists} -> {v, %{"builds" => builds(lists)}} end)
    )
  end

  defp builds(v) do
    det = object(v, "deterministic")

    lists(v) ++
      list(v, "builds_host_native") ++
      lists(object(v, "foreign_priv")) ++
      lists(object(v, "relocated")) ++
      lists(det) ++
      lists(object(det, "foreign_priv"))
  end

  defp lists(v),
    do:
      list(v, "builds") ++
        list(v, "builds_with_inputs") ++
        Enum.map(list(v, "builds_closure"), &closure_only/1)

  defp closure_only(%{} = entry), do: Map.put(entry, "closure_only", true)
  defp closure_only(entry), do: entry

  defp object(v, key) do
    case v[key] do
      %{} = o -> o
      _ -> %{}
    end
  end

  defp list(v, key) do
    case v[key] do
      l when is_list(l) -> l
      _ -> []
    end
  end
end
