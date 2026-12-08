# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Manifest do
  @moduledoc false
  # A manifest document lists, per version, one `builds` list: every build
  # of that version, whatever its kind, each naming its target and carrying
  # the dependency's compile env. Its "format" is 3, the one shape the
  # portal serves; a document with any other "format" (format 2 held a
  # version's builds under several lists), or none, is refused whole, never
  # read. So is one whose `versions` is not an object, or a version that is
  # not an object with a `builds` list.
  #
  # Nothing inside a build is checked here: Match tells each entry's kind
  # by its own fields (Precompiled.Match.kind/1) and judges it, and an odd
  # entry is a miss for that build, never a refusal of the document. A
  # version's other keys are left alone and never read.

  @format 3

  @spec normalize(map()) :: {:ok, map()} | {:fail, String.t()}
  def normalize(%{"format" => @format, "versions" => versions} = doc) when is_map(versions) do
    if Enum.all?(versions, fn {_, v} -> match?(%{"builds" => b} when is_list(b), v) end),
      do: {:ok, doc},
      else: {:fail, "manifest malformed"}
  end

  def normalize(%{"format" => n}) when n !== @format,
    do: {:fail, "manifest format #{inspect(n)} not supported"}

  def normalize(_), do: {:fail, "manifest malformed"}
end
