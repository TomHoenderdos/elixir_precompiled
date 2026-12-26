# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Systems do
  @moduledoc """
  The harness's own reading of the client's cross-release rule, from the
  systems table the verified batch names (`systems/by-sha/<sha>.json`, what
  each release of a Nerves system ships).

  A build for another release of the project's system stands in only when
  it has no native code (`native: false`), or is a portable native build
  (`native` and `portable` true) whose toolchain package and series equal
  the project release's, built on the release's OTP or an ancestor of it,
  and whose ELF needs (every library and symbol version) the release's
  libraries provide. Anything else matches the exact release only. The
  client also refuses a `native: false` build when the project's own
  sources read the system at compile time; the fixture's do not.
  """

  alias ChainTest.{HTTP, OtpSide}

  @max_bytes 4 * 1024 * 1024

  @doc """
  The systems table `info` names, fetched from `source` and kept only when
  its bytes hash to the name and decode to `{"format": 1, "systems": map}`;
  nil otherwise, as the client then matches exact releases only.
  """
  @spec fetch(String.t(), map(), pos_integer()) :: map() | nil
  def fetch(source, info, timeout) do
    with [rel] <- for(d <- Map.get(info || %{}, :documents, []), systems?(d), do: d),
         {:ok, bytes} <- HTTP.get("#{source}/#{rel}", timeout, max_bytes: @max_bytes) do
      decode(bytes, Path.basename(rel, ".json"))
    else
      _ -> nil
    end
  end

  @doc "The table in `bytes` when they hash to `sha` and have the client's shape, else nil."
  @spec decode(binary(), String.t()) :: map() | nil
  def decode(bytes, sha) do
    with true <- sha256(bytes) == sha,
         {:ok, %{"format" => 1, "systems" => table}} when is_map(table) <- JSON.decode(bytes) do
      table
    else
      _ -> nil
    end
  end

  defp systems?(rel), do: String.starts_with?(rel, "systems/by-sha/")

  @doc """
  Whether `build` (a manifest entry for system `t` at another release than
  `project`) may stand in for `project` under `table`.
  """
  @spec cross_release?(map(), String.t(), String.t(), map() | nil) :: boolean()
  def cross_release?(%{"build" => b}, t, project, table) do
    cond do
      b["native"] == false ->
        true

      b["native"] == true and b["portable"] == true and is_map(table) ->
        abi?(b, t, project, table)

      true ->
        false
    end
  end

  defp abi?(b, t, project, table) do
    case get_in(table, [t, project]) do
      %{"otp" => otp, "libs" => libs} = proj when is_binary(otp) and is_map(libs) ->
        same_series?(b["toolchain"], proj["toolchain"]) and otp_minor?(b["otp_full"], otp) and
          needs_met?(b["elf"], libs)

      _ ->
        false
    end
  end

  defp same_series?(%{"package" => pkg, "version" => v}, %{"package" => pkg, "series" => s})
       when is_binary(pkg) and is_binary(v) and is_binary(s) do
    case Regex.run(~r/\A(\d+)\.(\d+)\.\d+\z/, v) do
      [_, major, minor] -> "#{major}.#{minor}" == s
      nil -> false
    end
  end

  defp same_series?(_, _), do: false

  # Newer OTP releases load older code, not the reverse.
  defp otp_minor?(built, release) when is_binary(built) do
    major = fn v -> v |> String.split(".") |> hd() end
    major.(built) == major.(release) and OtpSide.relation(built, release) in [:same, :ancestor]
  end

  defp otp_minor?(_, _), do: false

  # A native build without ELF facts says nothing about what it needs.
  defp needs_met?(%{} = elf, libs) do
    Enum.all?(Map.get(elf, "needs") || %{}, fn {soname, versions} ->
      case Map.fetch(libs, soname) do
        {:ok, defined} when is_list(defined) ->
          Enum.all?(List.wrap(versions), &(not versioned?(&1) or &1 in defined))

        _ ->
          false
      end
    end)
  end

  defp needs_met?(_, _), do: false

  defp versioned?(name), do: is_binary(name) and name =~ ~r/\A.+?_\d+(\.\d+)*\z/

  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
end
