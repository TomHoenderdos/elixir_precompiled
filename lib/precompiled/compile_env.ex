# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.CompileEnv do
  @moduledoc false
  # The project's compile-time config, as a build entry's compile_env list
  # names it: application, then a key path. The running application env is
  # the authority in both contexts (loadconfig on a host, the firmware's
  # config on a device).

  @spec lookup(String.t(), [String.t()]) :: {:ok, term()} | :error
  def lookup(app, [first | rest]) do
    with {:ok, app_atom} <- safe_existing_atom(app),
         {:ok, first_atom} <- safe_existing_atom(first),
         {:ok, value} <- Application.fetch_env(app_atom, first_atom) do
      dig(value, rest)
    end
  end

  @doc false
  # What lookup/2 finds under `path` inside a key's `value`.
  @spec dig(term(), [String.t()]) :: {:ok, term()} | :error
  def dig(value, path), do: Enum.reduce_while(path, {:ok, value}, &step/2)

  defp step(key, {:ok, v}) do
    case safe_existing_atom(key) do
      {:ok, k} -> lookup_in(v, k)
      :error -> {:halt, :error}
    end
  end

  defp lookup_in(kw, k) when is_list(kw) do
    if Keyword.keyword?(kw) and Keyword.has_key?(kw, k),
      do: {:cont, {:ok, kw[k]}},
      else: {:halt, :error}
  end

  defp lookup_in(%{} = m, k) do
    if Map.has_key?(m, k), do: {:cont, {:ok, m[k]}}, else: {:halt, :error}
  end

  defp lookup_in(_, _), do: {:halt, :error}

  # A manifest-derived app or key that was never an atom in this VM cannot be
  # in the project's config; don't grow the atom table from untrusted input.
  defp safe_existing_atom(s) do
    {:ok, String.to_existing_atom(s)}
  rescue
    ArgumentError -> :error
  end
end
