# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.OtpSide do
  @moduledoc """
  The harness's own reading of the client's compiler boundary rule: a build
  is selectable only when the OTP release that compiled it
  (`build.otp_compiler`) is known to be on the same side of every boundary
  of the running OTP major as the running compiler. The OTP security
  release of 2026-12-09 is that boundary: 27.3.4.21, 28.5.0.10 and 29.2,
  shipping compiler 8.6.1.9, 9.0.6.5 and 10.0.9.

  Sides follow OTP's version tree ("Versions", "Order of Versions"): a
  version is with the fix when it is the fixed version or a descendant of
  it, before it when it is an ancestor, and unknown otherwise. Unknown is on
  neither side, so a build without `otp_compiler` is never selectable.

  The running side is read from the `compiler` application's version, else
  from the full release in `releases/<major>/OTP_VERSION`.
  """

  # The client's shipped boundaries; a batch can only add to them.
  @boundaries %{
    "27" => [%{otp: "27.3.4.21", compiler: "8.6.1.9"}],
    "28" => [%{otp: "28.5.0.10", compiler: "9.0.6.5"}],
    "29" => [%{otp: "29.2", compiler: "10.0.9"}]
  }

  @type running :: %{compiler: String.t() | nil, otp_full: String.t() | nil}

  @doc "This VM's compiler application version and full OTP release, each nil when unknown."
  @spec running() :: running()
  def running(), do: %{compiler: running_compiler(), otp_full: running_otp()}

  @doc """
  Whether `built` (a build's `otp_compiler`, nil when absent) is on the same,
  known side of every boundary of OTP `major` as `running`.
  """
  @spec same_side?(term(), running(), String.t()) :: boolean()
  def same_side?(built, running, major) do
    @boundaries
    |> Map.get(to_string(major), [])
    |> Enum.all?(fn boundary ->
      build = release_side(built, major, boundary.otp)
      build != :unknown and build == user_side(running, major, boundary)
    end)
  end

  defp user_side(running, major, boundary) do
    compiler = Map.get(running, :compiler)

    if parts(compiler) != :error,
      do: compiler_side(compiler, boundary.compiler),
      else: release_side(Map.get(running, :otp_full), major, boundary.otp)
  end

  defp compiler_side(compiler, boundary) do
    {:ok, [s | _]} = parts(compiler)
    {:ok, [b | _]} = parts(boundary)
    if s == b, do: side(compiler, boundary), else: :unknown
  end

  defp release_side(v, major, boundary) do
    case parts(v) do
      {:ok, [m | _]} -> if Integer.to_string(m) == to_string(major), do: side(v, boundary)
      :error -> nil
    end || :unknown
  end

  defp side(v, boundary) do
    case relation(v, boundary) do
      r when r in [:same, :descendant] -> :with
      :ancestor -> :before
      :undefined -> :unknown
    end
  end

  @doc """
  How version `a` relates to `b` in OTP's version tree, as
  `versions:compare/2` defines it: `:same`, `:ancestor`, `:descendant` or
  `:undefined`. A normal version (at most three parts) gets its omitted
  trailing zeros back.
  """
  @spec relation(term(), term()) :: :same | :ancestor | :descendant | :undefined
  def relation(a, b) do
    with {:ok, a} <- tree_parts(a), {:ok, b} <- tree_parts(b) do
      cmp(normal(a), normal(b), length(a) <= 3, length(b) <= 3)
    else
      _ -> :undefined
    end
  end

  defp normal(v) when length(v) < 3, do: v ++ List.duplicate(0, 3 - length(v))
  defp normal(v), do: v

  defp cmp([x | a], [x | b], an, bn), do: cmp(a, b, an, bn)
  defp cmp([], [], _an, _bn), do: :same
  defp cmp([], _b, _an, _bn), do: :ancestor
  defp cmp(_a, [], _an, _bn), do: :descendant

  defp cmp([x | a], [y | _], an, _bn) when x < y,
    do: if(an or a == [], do: :ancestor, else: :undefined)

  defp cmp([_ | _], [_ | b], _an, bn),
    do: if(bn or b == [], do: :descendant, else: :undefined)

  # A release or application version: two to six dotted parts.
  defp parts(v), do: split(v, ~r/\A\d{1,4}(\.\d{1,6}){1,5}\z/)

  defp tree_parts(v), do: split(v, ~r/\A\d{1,6}(\.\d{1,6}){0,7}\z/)

  defp split(v, re) when is_binary(v) do
    if v =~ re,
      do: {:ok, v |> String.split(".") |> Enum.map(&String.to_integer/1)},
      else: :error
  end

  defp split(_v, _re), do: :error

  defp running_compiler() do
    _ = Application.load(:compiler)

    case Application.spec(:compiler, :vsn) do
      vsn when is_list(vsn) -> known(List.to_string(vsn))
      _ -> nil
    end
  end

  # A patched release ("29.1**") does not say which compiler runs.
  defp running_otp() do
    release = List.to_string(:erlang.system_info(:otp_release))
    file = Path.join([List.to_string(:code.root_dir()), "releases", release, "OTP_VERSION"])

    case File.read(file) do
      {:ok, bytes} -> bytes |> String.trim_trailing("\n") |> known()
      _ -> nil
    end
  end

  defp known(v), do: if(parts(v) != :error, do: v)
end
