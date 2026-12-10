# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.OtpFloor do
  @moduledoc false
  # Compiler boundaries: per OTP major, the releases at which the
  # compiler's output changed within that major, so that a build compiled
  # on one side of a boundary is not what a compile on the other side
  # produces. The OTP security release of 2026-12-09 (CVE-2026-133560: the
  # compiler's destructive-update pass modified literals in place) is fixed
  # in 27.3.4.21, 28.5.0.10 and 29.2 (compiler 8.6.1.9, 9.0.6.5 and
  # 10.0.9), and code compiled before the fix must be compiled again.
  #
  # A build passes only when, for EVERY boundary of the user's major, the
  # release that compiled it is known to be on the same side as the
  # user's: a pre-fix build never stands in for a fixed compile, nor a
  # fixed build for a pre-fix one (`toolchain_otp_compiler`). A side that
  # cannot be read is unknown, and unknown is on neither side: a build
  # that does not record its compiler release, or a user whose release
  # cannot be read, misses wherever the major has a boundary.
  #
  # The user's side is read from the running `compiler` application's
  # version where the boundary names one (exact: the compiler application
  # is what compiles, and `otp_patch_apply` can update it alone), else from
  # the full OTP release (`releases/<major>/OTP_VERSION`, unknown when it
  # is marked patched with `**`). A build's side is read from the OTP
  # release that compiled it (built/1).
  #
  # The batch may sign `otp_compiler_floors` (major => release), which
  # adds a boundary above the shipped ones (floors/1): it never replaces or
  # drops one, so a source cannot reopen what the client ships closed.

  alias Precompiled.Reason

  @shipped %{
    "27" => [%{otp: "27.3.4.21", compiler: "8.6.1.9"}],
    "28" => [%{otp: "28.5.0.10", compiler: "9.0.6.5"}],
    "29" => [%{otp: "29.2", compiler: "10.0.9"}]
  }

  @major ~r/\A(0|[1-9]\d{0,3})\z/
  # A release or application version: two to six dotted parts. A bare
  # major says nothing about a boundary inside it.
  @version ~r/\A\d{1,4}(\.\d{1,6}){1,5}\z/

  @type boundary :: %{otp: String.t(), compiler: String.t() | nil}
  @type floors :: %{String.t() => [boundary()]}
  @type running :: %{otp: String.t() | nil, compiler: String.t() | nil}

  @spec builtin() :: floors()
  def builtin(), do: @shipped

  @doc false
  # The shipped boundaries plus the batch's: a batch entry is a major
  # (digits) to a release of that major (digits in dotted parts), added as
  # a boundary of its own when it is above every boundary that major has.
  # Anything else is left out, and a value that is no map adds nothing.
  @spec floors(term()) :: floors()
  def floors(batch) when is_map(batch) do
    Enum.reduce(batch, @shipped, fn
      {major, release}, acc when is_binary(major) and is_binary(release) ->
        with true <- major =~ @major,
             [^major | _] <- String.split(release, "."),
             {:ok, parts} <- parts(release),
             current = Map.get(acc, major, []),
             true <- Enum.all?(current, &above?(parts, &1.otp)) do
          Map.put(acc, major, current ++ [%{otp: release, compiler: nil}])
        else
          _ -> acc
        end

      _entry, acc ->
        acc
    end)
  end

  def floors(_batch), do: @shipped

  defp above?(parts, release) do
    {:ok, r} = parts(release)
    {a, b} = pad(parts, r)
    a > b
  end

  @doc false
  # The release that compiled `entry`'s beams: its `otp_compiler`, else,
  # for a host-native build, its `otp_full` (the builder's own release,
  # which compiled it). A system build's `otp_full` is the Nerves system's
  # release, not its compiler's, so it never counts here. nil when unknown.
  # Taken as the signed manifest states it: the beams' own CInf compiler
  # version is not compared at install.
  @spec built(term()) :: String.t() | nil
  def built(%{"build" => %{"otp_compiler" => v}}) when is_binary(v), do: v

  def built(%{"target" => "host_native", "build" => %{"otp_full" => v}}) when is_binary(v),
    do: v

  def built(_entry), do: nil

  @doc false
  # `built`, the release that compiled a build (nil unknown), against
  # `running` (running/0's shape), for the user's OTP `major` under
  # `floors`: :ok only when the two are known to be on the same side of
  # every boundary of that major.
  @spec check(term(), running(), term(), floors()) :: :ok | {:miss, Reason.t()}
  def check(built, running, major, floors) do
    floors
    |> Map.get(to_string(major), [])
    |> Enum.find_value(:ok, fn boundary ->
      build = side(built, major, boundary.otp)
      user = user_side(running, major, boundary)

      if build == user and build != :unknown,
        do: nil,
        else: {:miss, reason(built, build, boundary, running, user)}
    end)
  end

  defp reason(built, build, boundary, running, user),
    do:
      Reason.new(:toolchain_otp_compiler, [
        shown(built),
        word(build),
        boundary.otp,
        shown_running(running),
        word(user)
      ])

  defp word(:before), do: "before"
  defp word(:with), do: "with"
  defp word(:unknown), do: "?"

  # The compiler application's version where the boundary names one and
  # the running one is of the same series (its first part), else the full
  # release.
  defp user_side(running, major, boundary) do
    compiler = Map.get(running, :compiler)

    with c when is_binary(c) <- boundary.compiler,
         {:ok, [s | _]} <- parts(compiler),
         {:ok, [^s | _]} <- parts(c) do
      compare(compiler, c)
    else
      _ -> side(Map.get(running, :otp), major, boundary.otp)
    end
  end

  # Which side of `boundary` a release of `major` is on: :unknown for one
  # that does not parse or is of another major.
  defp side(v, major, boundary) do
    with {:ok, [m | _]} <- parts(v),
         true <- Integer.to_string(m) == to_string(major) do
      compare(v, boundary)
    else
      _ -> :unknown
    end
  end

  defp compare(v, boundary) do
    {:ok, p} = parts(v)
    {:ok, b} = parts(boundary)
    {p, b} = pad(p, b)
    if p < b, do: :before, else: :with
  end

  # A release as a line names it: "?" for one that does not parse.
  defp shown(v), do: if(match?({:ok, _}, parts(v)), do: v, else: "?")

  defp shown_running(running) do
    otp = Map.get(running, :otp)
    compiler = Map.get(running, :compiler)

    cond do
      match?({:ok, _}, parts(otp)) -> otp
      match?({:ok, _}, parts(compiler)) -> "compiler-" <> compiler
      true -> "?"
    end
  end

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
  # What a compile here runs: the full OTP release and the compiler
  # application's version, each nil when unknown.
  @spec running() :: running()
  def running(), do: %{otp: running_otp(), compiler: running_compiler()}

  @doc false
  # This VM's full release (27.3.4.21) from
  # `<root>/releases/<major>/OTP_VERSION`, trailing newlines trimmed; nil
  # when the file cannot be read (a Mix release has none), holds no
  # release, or is marked patched (`**`: `otp_patch_apply` may have
  # replaced the compiler, so the release no longer says which compiler
  # runs). `read` is the file read, for tests.
  @spec running_otp((Path.t() -> {:ok, binary()} | {:error, term()})) :: String.t() | nil
  def running_otp(read \\ &File.read/1) do
    release = List.to_string(:erlang.system_info(:otp_release))
    file = Path.join([List.to_string(:code.root_dir()), "releases", release, "OTP_VERSION"])

    # A patched release ("29.1**") is no release parts/1 reads.
    with {:ok, bytes} when is_binary(bytes) <- read.(file),
         v = String.trim_trailing(bytes, "\n"),
         {:ok, _} <- parts(v) do
      v
    else
      _ -> nil
    end
  end

  @doc false
  # The running `compiler` application's version (10.0.9), nil when it is
  # not known. `spec` reads it, for tests.
  @spec running_compiler((-> term())) :: String.t() | nil
  def running_compiler(spec \\ &compiler_vsn/0) do
    case spec.() do
      vsn when is_list(vsn) -> vsn |> List.to_string() |> known()
      vsn when is_binary(vsn) -> known(vsn)
      _ -> nil
    end
  end

  defp known(vsn), do: if(match?({:ok, _}, parts(vsn)), do: vsn)

  defp compiler_vsn() do
    _ = Application.load(:compiler)
    Application.spec(:compiler, :vsn)
  end
end
