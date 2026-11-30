# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.Output do
  @moduledoc false
  # The lines Precompiled prints, shaped like the host's: one per package
  # and step, then a summary. IO.puts/1 only, never Mix's shell, so the
  # output reads the same in IEx on the console and over ssh. No Mix, no
  # Hex.

  @width 33

  @doc false
  @spec env_line(Precompiled.Device.Env.t()) :: String.t()
  def env_line(env) do
    system =
      case env.system do
        {name, vsn} -> "system #{name} #{vsn}"
        nil -> "system none (pure_elixir builds only)"
      end

    "precompiled: #{system}, OTP #{env.otp}, Elixir #{env.elixir}, #{arch(env.cpu)}"
  end

  defp arch(cpu) when is_binary(cpu), do: cpu |> String.split("-") |> hd()
  defp arch(_), do: "unknown"

  @doc false
  # `tag` is PLAN, OK, NO or WARN.
  @spec line(String.t(), String.t(), String.t()) :: String.t()
  def line(name_vsn, tag, detail) do
    head = "precompiled: #{name_vsn}"
    pad = String.duplicate(" ", max(1, @width - String.length(head)))
    String.trim_trailing("#{head}#{pad}  #{String.pad_trailing(tag, 4)}  #{detail}")
  end

  @doc false
  # An optional dependency a package's build was not given on this device.
  @spec skipped_optional(atom(), atom()) :: String.t()
  def skipped_optional(app, dep),
    do: "precompiled: #{app}: skipped optional #{dep} (not on this device)"

  @doc false
  @spec summary(non_neg_integer(), non_neg_integer(), non_neg_integer()) :: String.t()
  def summary(n, bytes, ms),
    do: "precompiled: #{n} installed, #{kb(bytes)}, #{Float.round(ms / 1000, 1)} s"

  @doc false
  # What a network install moved (Device.Transfer.totals/1): fetched from
  # the network, and reused from the store instead.
  @spec transfer(Precompiled.Device.Transfer.totals()) :: String.t()
  def transfer(%{documents: docs, files: files}) do
    "precompiled: downloaded #{size(docs.fetched + files.fetched)} " <>
      "(documents #{size(docs.fetched)}, files #{size(files.fetched)}), " <>
      "reused #{size(docs.reused + files.reused)} from the cache " <>
      "(documents #{size(docs.reused)}, files #{size(files.reused)})"
  end

  @doc false
  # A staging ran out of space and the call emptied the document cache
  # (`freed` bytes) to try once more.
  @spec freed_documents(non_neg_integer()) :: String.t()
  def freed_documents(freed),
    do:
      "precompiled: no space left while staging; emptied the document cache " <>
        "(#{size(freed)}) and trying once more"

  @doc false
  @spec kb(non_neg_integer()) :: String.t()
  def kb(bytes), do: "#{round(bytes / 1024)} KB"

  @doc false
  # A size: KB as the plan lines print it, and MB with one decimal (as the
  # host's lines print it) from 1 MB up.
  @spec size(non_neg_integer()) :: String.t()
  def size(bytes) when bytes >= 1_048_576,
    do: "#{:erlang.float_to_binary(bytes / 1_048_576, decimals: 1)} MB"

  def size(bytes), do: kb(bytes)

  @doc false
  # The store cannot hold the plan's downloads, even after eviction. Free
  # is room under the store's own limit (max_bytes, Store.room/5), not on
  # the disk: a full disk is {:enospc, path} instead.
  @spec too_big(non_neg_integer(), non_neg_integer(), non_neg_integer(), Path.t(), nil | map()) ::
          String.t()
  def too_big(needed, free, limit, dir, largest) do
    head =
      "precompiled: not enough space: needs #{size(needed)}, #{size(free)} free " <>
        "under the store limit of #{size(limit)} in #{dir}"

    case largest do
      %{app: app, version: vsn, bytes: bytes} ->
        "#{head}; largest: #{app} #{vsn} (#{size(bytes)})"

      nil ->
        head
    end
  end

  @doc false
  # Prints `line` unless the call is quiet.
  @spec put(String.t(), boolean()) :: :ok
  def put(_line, true), do: :ok
  def put(line, _quiet), do: IO.puts(line)
end
