# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.OtpFloor do
  @moduledoc false
  # The compiler floor: per OTP major, the first release whose compiler
  # output changed within that major, so that a build compiled before it is
  # not what a compile on it (or after it) produces. The OTP security
  # release of 2026-12-09 (CVE-2026-133560: the compiler's destructive-
  # update pass modified literals in place) is fixed in 27.3.4.21,
  # 28.5.0.10 and 29.2, and code compiled before the fix must be compiled
  # again. Within a major, OTP otherwise runs older code forward (Match's
  # otp_minor/3); across this floor it does not.
  #
  # A build compiled below the floor of its major misses for a user whose
  # release is at or above it (`toolchain_otp_compiler`). A user below the
  # floor, and a build at or above it, are judged as before. A build that
  # does not record the release that compiled it, or a user whose release
  # cannot be read, cannot show which side it is on: such a build passes
  # only where the user is known to be below the floor, and an unknown
  # user takes only builds known to be at or above it.
  #
  # The batch may sign `otp_compiler_floors` (major => release), which only
  # raises a floor (floors/1): never lowers one, so a source cannot open
  # what the client ships closed.

  alias Precompiled.Reason

  @floors %{"27" => "27.3.4.21", "28" => "28.5.0.10", "29" => "29.2"}

  @major ~r/\A(0|[1-9]\d{0,3})\z/
  @version ~r/\A\d{1,4}(\.\d{1,6}){0,5}\z/

  @spec builtin() :: %{String.t() => String.t()}
  def builtin(), do: @floors

  @doc false
  # The shipped floors raised by the batch's: per major the higher of the
  # two, the shipped spelling on a tie. An entry is read only as a major
  # (digits) to a release of that major (digits in dotted parts); anything
  # else is left out, and a value that is no map is none.
  @spec floors(term()) :: %{String.t() => String.t()}
  def floors(batch) when is_map(batch) do
    Enum.reduce(batch, @floors, fn
      {major, release}, acc when is_binary(major) and is_binary(release) ->
        with true <- major =~ @major,
             {:ok, [^major | _]} <- {:ok, String.split(release, ".")},
             {:ok, parts} <- parts(release),
             false <- not_above?(parts, acc[major]) do
          Map.put(acc, major, release)
        else
          _ -> acc
        end

      _entry, acc ->
        acc
    end)
  end

  def floors(_batch), do: @floors

  defp not_above?(_parts, nil), do: false

  defp not_above?(parts, current) do
    {:ok, c} = parts(current)
    {a, b} = pad(parts, c)
    a <= b
  end

  @doc false
  # The release that compiled `entry`'s beams: its `otp_compiler`, else,
  # for a host-native build, its `otp_full` (the builder's own release,
  # which compiled it). A system build's `otp_full` is the Nerves system's
  # release, not its compiler's, so it never counts here. nil when unknown.
  @spec built(term()) :: String.t() | nil
  def built(%{"build" => %{"otp_compiler" => v}}) when is_binary(v), do: v

  def built(%{"target" => "host_native", "build" => %{"otp_full" => v}}) when is_binary(v),
    do: v

  def built(_entry), do: nil

  @doc false
  # `built`, the release that compiled a build (nil unknown), against
  # `running`, the release a compile here runs (nil unknown), for the
  # user's OTP `major` under `floors`. A bare major as `running` reads as
  # that major's first release.
  @spec check(term(), term(), term(), map()) :: :ok | {:miss, Reason.t()}
  def check(built, running, major, floors) do
    case Map.get(floors, to_string(major)) do
      nil ->
        :ok

      floor ->
        if side(running, major, floor) == :below or side(built, major, floor) == :at_or_above,
          do: :ok,
          else:
            {:miss, Reason.new(:toolchain_otp_compiler, [shown(built), floor, shown(running)])}
    end
  end

  # Which side of `floor` a release is on: :unknown for one that does not
  # parse or is of another major than `major`.
  defp side(v, major, floor) do
    with {:ok, [m | _] = p} <- parts(v),
         true <- Integer.to_string(m) == to_string(major),
         {:ok, f} <- parts(floor) do
      {p, f} = pad(p, f)
      if p < f, do: :below, else: :at_or_above
    else
      _ -> :unknown
    end
  end

  # A release as a line names it: "?" for one that does not parse.
  defp shown(v), do: if(match?({:ok, _}, parts(v)), do: v, else: "?")

  defp parts(v) when is_binary(v) do
    if v =~ @version,
      do: {:ok, v |> String.split(".") |> Enum.map(&String.to_integer/1)},
      else: :error
  end

  defp parts(_v), do: :error

  defp pad(a, b) do
    n = max(length(a), length(b))
    {a ++ List.duplicate(0, n - length(a)), b ++ List.duplicate(0, n - length(b))}
  end

  @doc false
  # This VM's full release (27.3.4.21), as rebar3 reads it from
  # `releases/<major>/OTP_VERSION`; nil when that file cannot be read.
  @spec running() :: String.t() | nil
  def running() do
    release = List.to_string(:erlang.system_info(:otp_release))
    file = Path.join([List.to_string(:code.root_dir()), "releases", release, "OTP_VERSION"])

    case File.read(file) do
      {:ok, _} = read -> release |> Precompiled.Rebar3Arch.otp_version(read) |> String.trim()
      {:error, _} -> nil
    end
  end
end
