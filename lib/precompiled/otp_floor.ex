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
  # in 27.3.4.21, 28.5.0.10 and 29.2, which ship compiler 8.6.1.9, 9.0.6.5
  # and 10.0.9 (otp_versions.table), and code compiled before the fix must
  # be compiled again.
  #
  # A build passes only when, for EVERY boundary of the user's major, the
  # release that compiled it is known to be on the same side as the
  # user's: a pre-fix build never stands in for a fixed compile, nor a
  # fixed build for a pre-fix one (`toolchain_otp_compiler`). A side that
  # cannot be read is unknown, and unknown is on neither side.
  #
  # Sides follow OTP's version tree, not number order (OTP's "Versions"
  # guide, "Order of Versions"; relation/2): a version is with a fix when
  # it is the fixed version or a descendant of it, before it when it is an
  # ancestor of it, and unknown when the order is undefined, such as a
  # release on another branch (28.5.1 against 28.5.0.10) or a compiler on
  # another branch (9.0.7 against 9.0.6.5). A descendant holds every change
  # of its ancestors, so a later release on the fixed line (29.2.1, 29.3,
  # 28.5.0.11) is with the fix, and nothing else is assumed.
  #
  # The user's side is read from the running `compiler` application's
  # version where the boundary names one (the compiler application is what
  # compiles, and `otp_patch_apply` can update it alone); only where the
  # compiler is not known, or the boundary names none, from the full OTP
  # release (`releases/<major>/OTP_VERSION`; a patched `29.1**` reads as
  # unknown). A compiler of another series than the boundary's is unknown.
  # A build's side is read from the OTP release that compiled it
  # (built/1).
  #
  # The batch may sign `otp_compiler_floors`: per major a release, or
  # `{"otp", "compiler"}`, or a list of those, each added as a boundary
  # unless it is the same as or an ancestor of one the major has
  # (floors/1). It never replaces or drops one, so a source cannot reopen
  # what the client ships closed. An install records the boundaries it was
  # matched under, and a run with no batch judges it by those and the
  # shipped ones.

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
  @max_entries 16

  @type boundary :: %{otp: String.t(), compiler: String.t() | nil}
  @type floors :: %{String.t() => [boundary()]}
  @type running :: %{otp: String.t() | nil, compiler: String.t() | nil}

  @spec builtin() :: floors()
  def builtin(), do: @shipped

  @doc false
  # The shipped boundaries plus `extra`'s: per major (digits) a release of
  # that major, or `%{"otp", "compiler"}` (the compiler optional), or a
  # list of those (at most 16), each added unless it is the same as or an
  # ancestor of a boundary the major has. Anything else is left out, and a
  # value that is no map adds nothing. Also reads what to_json/1 wrote.
  @spec floors(term()) :: floors()
  def floors(extra) when is_map(extra) do
    Enum.reduce(extra, @shipped, fn
      {major, entries}, acc when is_binary(major) ->
        if major =~ @major,
          do:
            entries
            |> List.wrap()
            |> Enum.take(@max_entries)
            |> Enum.reduce(acc, &add(major, &1, &2)),
          else: acc

      _entry, acc ->
        acc
    end)
  end

  def floors(_extra), do: @shipped

  defp add(major, release, acc) when is_binary(release),
    do: add(major, %{"otp" => release}, acc)

  defp add(major, %{"otp" => release} = entry, acc) when is_binary(release) do
    # JSON null, as the batch decodes it, is no compiler.
    compiler = with :null <- Map.get(entry, "compiler"), do: nil
    current = Map.get(acc, major, [])

    with [^major | _] <- String.split(release, "."),
         {:ok, _} <- parts(release),
         true <- compiler == nil or match?({:ok, _}, parts(compiler)),
         true <- Enum.all?(current, &(relation(release, &1.otp) not in [:same, :ancestor])) do
      Map.put(acc, major, current ++ [%{otp: release, compiler: compiler}])
    else
      _ -> acc
    end
  end

  defp add(_major, _entry, acc), do: acc

  @doc false
  # `floors` as JSON for an install's provenance, a boundary without a
  # compiler without the key (`:json` writes nil as "nil"); floors/1 reads
  # it back.
  @spec to_json(floors()) :: map()
  def to_json(floors),
    do:
      Map.new(floors, fn {major, boundaries} ->
        {major, Enum.map(boundaries, &boundary_json/1)}
      end)

  defp boundary_json(%{otp: otp, compiler: nil}), do: %{"otp" => otp}
  defp boundary_json(%{otp: otp, compiler: compiler}), do: %{"otp" => otp, "compiler" => compiler}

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
      build = release_side(built, major, boundary.otp)
      {user, shown} = user_side(running, major, boundary)

      if build == user and build != :unknown,
        do: nil,
        else: {:miss, reason(built, build, boundary, shown, user)}
    end)
  end

  # The args are what a report sends, names and versions only, so an
  # unknown side is "?" there; the line says it in words.
  defp reason(built, build, boundary, shown, user) do
    args = [shown(built), word(build), boundary.otp, shown, word(user)]

    text =
      Reason.render(:toolchain_otp_compiler, [
        shown(built),
        said(build),
        boundary.otp,
        shown,
        said(user)
      ])

    Reason.new(:toolchain_otp_compiler, args, text)
  end

  defp word(:before), do: "before"
  defp word(:with), do: "with"
  defp word(:unknown), do: "?"

  defp said(:unknown), do: "not known whether with or before"
  defp said(side), do: word(side)

  # The user's side and what decided it, as the line names it: the
  # compiler application where the boundary names one and it is known
  # ("compiler-10.0.9"), else the full release, else "?".
  defp user_side(running, major, boundary) do
    compiler = Map.get(running, :compiler)

    if is_binary(boundary.compiler) and match?({:ok, _}, parts(compiler)),
      do: {compiler_side(compiler, boundary.compiler), "compiler-" <> compiler},
      else:
        {release_side(Map.get(running, :otp), major, boundary.otp), shown(Map.get(running, :otp))}
  end

  # A compiler of another series (first part) than the boundary's is
  # unknown: it says nothing about this major's fix.
  defp compiler_side(compiler, boundary) do
    {:ok, [s | _]} = parts(compiler)
    {:ok, [b | _]} = parts(boundary)
    if s == b, do: side(compiler, boundary), else: :unknown
  end

  # Which side of `boundary` a release of `major` is on: :unknown for one
  # that does not parse or is of another major.
  defp release_side(v, major, boundary) do
    with {:ok, [m | _]} <- parts(v),
         true <- Integer.to_string(m) == to_string(major) do
      side(v, boundary)
    else
      _ -> :unknown
    end
  end

  defp side(v, boundary) do
    case relation(v, boundary) do
      r when r in [:same, :descendant] -> :with
      :ancestor -> :before
      :undefined -> :unknown
    end
  end

  @doc false
  # How version `a` relates to version `b` in OTP's version tree, as
  # OTP's `versions:compare/2` defines it ("Versions", "Algorithm for
  # Comparing Versions"): :same, :ancestor (b holds every change of a),
  # :descendant, or :undefined (another branch, or a value that is no
  # version: dotted parts of digits, a bare major included). A normal
  # version (at most three parts) is read with its omitted trailing zeros
  # put back.
  @spec relation(term(), term()) :: :same | :ancestor | :descendant | :undefined
  def relation(a, b) do
    with {:ok, a} <- tree_parts(a),
         {:ok, b} <- tree_parts(b) do
      cmp(normal(a), normal(b), length(a) <= 3, length(b) <= 3)
    else
      _ -> :undefined
    end
  end

  defp tree_parts(v) when is_binary(v) do
    if v =~ ~r/\A\d{1,6}(\.\d{1,6}){0,7}\z/,
      do: {:ok, v |> String.split(".") |> Enum.map(&String.to_integer/1)},
      else: :error
  end

  defp tree_parts(_v), do: :error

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

  # A release as a line names it: "?" for one that does not parse.
  defp shown(v), do: if(match?({:ok, _}, parts(v)), do: v, else: "?")

  defp parts(v) when is_binary(v) do
    if v =~ @version,
      do: {:ok, v |> String.split(".") |> Enum.map(&String.to_integer/1)},
      else: :error
  end

  defp parts(_v), do: :error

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
