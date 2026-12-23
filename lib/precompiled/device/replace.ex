# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.Replace do
  @moduledoc false
  # What replace_existing_code decides, before anything changes: which
  # requested apps the firmware has and may give up (never OTP, Elixir,
  # the installer's closure or the caller's own app), at which version,
  # each module's class against the verified build (same, stripped,
  # shaken, differs) and the verdict per mode: replace, keep, or refuse.
  # Reads beams with :beam_lib and the VM's module info; loads no code.

  alias Precompiled.Device.Env
  alias Precompiled.Device.MixInstall

  @type mode :: :no | :yes | :stripped_only | :missing_docs | :missing_debug
  @type class :: :same | :stripped | :shaken | :differs
  @type firmware :: %{
          app: atom(),
          vsn: String.t(),
          lib_dir: Path.t(),
          modules: [module()],
          files: %{module() => charlist() | nil},
          kept: [module()]
        }
  @type selection :: %{
          requests: [{atom(), String.t() | nil}],
          replace: %{atom() => firmware()},
          kept: [atom()]
        }

  @modes [:no, :yes, :stripped_only, :missing_docs, :missing_debug]
  @selective [:stripped_only, :missing_docs, :missing_debug]
  @chunks [~c"Dbgi", ~c"Docs"]
  @summary_order [:stripped, :shaken, :same, :differs]

  @spec modes() :: [mode()]
  def modes(), do: @modes

  ## The firmware's copy

  @doc false
  # The app as the code path resolves it now: its .app's modules, each
  # one's file (nil when not on disk) and the protocols the release
  # consolidated, which stay.
  @spec firmware(atom()) :: {:ok, firmware()} | :error
  def firmware(app) do
    with dir when is_list(dir) <- :code.lib_dir(app),
         lib_dir = List.to_string(dir),
         {:ok, vsn} <- vsn(app, lib_dir),
         {:ok, props} <- MixInstall.read_app(app) do
      modules = Keyword.get(props, :modules, [])
      files = Map.new(modules, &{&1, file(&1)})

      {:ok,
       %{
         app: app,
         vsn: vsn,
         lib_dir: lib_dir,
         modules: modules,
         files: files,
         kept: Enum.filter(modules, &consolidated?(&1, files[&1]))
       }}
    else
      _ -> :error
    end
  end

  defp vsn(app, lib_dir) do
    case :application.get_key(app, :vsn) do
      {:ok, vsn} ->
        {:ok, to_string(vsn)}

      :undefined ->
        case Env.split(Path.basename(lib_dir)) do
          {:ok, ^app, vsn} -> {:ok, vsn}
          _ -> :error
        end
    end
  end

  defp file(mod) do
    case :code.which(mod) do
      path when is_list(path) and path != [] -> if File.regular?(path), do: path
      _ -> nil
    end
  end

  defp consolidated?(_mod, nil), do: false

  defp consolidated?(mod, path) do
    path |> List.to_string() |> Path.dirname() |> Path.basename() == "consolidated" and
      {:__protocol__, 1} in exports(mod, path)
  end

  ## Who may not be replaced

  @doc false
  # The kinds MixInstall.protected/2 names, then the app `pid` runs in or
  # whose code its stack runs: stopping or purging it would kill the call.
  @spec protected(atom(), pid()) :: nil | :otp | :elixir | :installer | :caller
  def protected(app, pid) do
    case MixInstall.protected(app, MixInstall.installer_apps(&MixInstall.read_app/1)) do
      nil -> if caller?(app, pid), do: :caller
      kind -> kind
    end
  end

  defp caller?(app, pid) do
    :application.get_application(pid) == {:ok, app} or leader_in?(app, pid) or
      runs_code?(app, pid)
  end

  defp leader_in?(app, pid) do
    case Process.info(pid, :group_leader) do
      {:group_leader, gl} -> :application.get_application(gl) == {:ok, app}
      nil -> false
    end
  end

  # The whole backtrace: :current_stacktrace stops at backtrace_depth frames.
  defp runs_code?(app, pid) do
    with {:ok, props} <- MixInstall.read_app(app),
         {:backtrace, bt} <- Process.info(pid, :backtrace) do
      frames =
        for line <- String.split(bt, "\n"),
            String.contains?(line, ["Return addr", "Program counter"]),
            do: line

      Enum.any?(Keyword.get(props, :modules, []), fn mod ->
        name = Atom.to_string(mod)
        Enum.any?(frames, &String.contains?(&1, ["('#{name}':", "(#{name}:"]))
      end)
    else
      _ -> false
    end
  end

  ## Before download

  @doc false
  # A keep known before anything is fetched: every firmware beam already
  # has the chunk the mode is about. Only exports show tree shaking, so
  # :stripped_only always downloads.
  @spec chunk_keep?(mode(), firmware()) :: boolean()
  def chunk_keep?(:missing_docs, fw), do: all_have?(fw, ~c"Docs")
  def chunk_keep?(:missing_debug, fw), do: all_have?(fw, ~c"Dbgi")
  def chunk_keep?(_mode, _fw), do: false

  defp all_have?(fw, chunk) do
    Enum.all?(classed(fw), fn mod ->
      file = fw.files[mod]
      file != nil and chunk in chunks(file)
    end)
  end

  @doc false
  # A firmware module the build's .app does not list (`names`, as
  # strings) differs, refused by a selective mode before download.
  @spec listed(mode(), atom(), firmware(), [String.t()]) ::
          :ok | {:error, {:code_differs, atom(), module()}}
  def listed(mode, app, fw, names) when mode in @selective do
    case Enum.find(classed(fw), &(Atom.to_string(&1) not in names)) do
      nil -> :ok
      mod -> {:error, {:code_differs, app, mod}}
    end
  end

  def listed(_mode, _app, _fw, _names), do: :ok

  ## After download

  @doc false
  # Each module of either copy but the kept protocols, against the
  # verified build `beams`.
  @spec classify(firmware(), [{module(), binary()}]) :: %{module() => class()}
  def classify(fw, beams) do
    build = Map.new(beams)
    fw_mods = classed(fw)
    build_only = for {mod, _} <- beams, mod not in fw.kept, mod not in fw_mods, do: mod

    Map.new(fw_mods, fn mod ->
      case build do
        %{^mod => bin} -> {mod, class(mod, fw.files[mod], bin)}
        _ -> {mod, :differs}
      end
    end)
    |> Map.merge(Map.new(build_only, &{&1, :shaken}))
  end

  defp class(mod, file, bin) do
    build_md5 = md5(bin)

    case fw_md5(mod, file) do
      # Either copy unreadable: not known to be the same code.
      _ when build_md5 == nil ->
        :differs

      nil ->
        :differs

      ^build_md5 ->
        fw_chunks = if file, do: chunks(file), else: []
        if Enum.all?(chunks(bin), &(&1 in fw_chunks)), do: :same, else: :stripped

      _ ->
        fw = MapSet.new(exports(mod, file))
        build = MapSet.new(exports(mod, bin))
        if MapSet.subset?(fw, build) and fw != build, do: :shaken, else: :differs
    end
  end

  defp fw_md5(_mod, file) when file != nil, do: md5(file)

  defp fw_md5(mod, nil),
    do: if(:erlang.module_loaded(mod), do: mod.module_info(:md5))

  defp md5(beam) do
    case :beam_lib.md5(beam) do
      {:ok, {_, md5}} -> md5
      _ -> nil
    end
  end

  defp exports(mod, nil),
    do: if(:erlang.module_loaded(mod), do: mod.module_info(:exports), else: [])

  defp exports(_mod, beam) do
    case :beam_lib.chunks(beam, [:exports]) do
      {:ok, {_, [exports: exports]}} -> exports
      _ -> []
    end
  end

  defp chunks(beam) do
    case :beam_lib.chunks(beam, @chunks, [:allow_missing_chunks]) do
      {:ok, {_, found}} ->
        for {id, data} <- found,
            data != :missing_chunk,
            not (id == ~c"Dbgi" and no_debug_info?(data)),
            do: id

      _ ->
        []
    end
  end

  # debug_info: false still writes Dbgi, as {debug_info_v1, Backend, none}
  # (Elixir) or {debug_info_v1, Backend, {none, Opts}} (Erlang). Only the
  # term's head is read, as bytes: no atoms, no abstract code decoded.
  defp no_debug_info?(<<131, 80, _size::32, compressed::binary>>),
    do: none_head?(inflate_head(compressed))

  defp no_debug_info?(<<131, term::binary>>), do: none_head?(term)
  defp no_debug_info?(_data), do: false

  defp none_head?(<<104, 3, rest::binary>>) do
    with {"debug_info_v1", rest} <- atom_ext(rest),
         {_backend, rest} <- atom_ext(rest) do
      case rest do
        <<104, 2, opts::binary>> -> match?({"none", _}, atom_ext(opts))
        _ -> match?({"none", _}, atom_ext(rest))
      end
    else
      _ -> false
    end
  end

  defp none_head?(_term), do: false

  # ATOM_UTF8_EXT, SMALL_ATOM_UTF8_EXT, ATOM_EXT, SMALL_ATOM_EXT.
  defp atom_ext(<<118, len::16, name::binary-size(len), rest::binary>>), do: {name, rest}
  defp atom_ext(<<119, len::8, name::binary-size(len), rest::binary>>), do: {name, rest}
  defp atom_ext(<<100, len::16, name::binary-size(len), rest::binary>>), do: {name, rest}
  defp atom_ext(<<115, len::8, name::binary-size(len), rest::binary>>), do: {name, rest}
  defp atom_ext(_bytes), do: :error

  # The first bounded piece of the inflated term: enough for its head.
  defp inflate_head(compressed) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z)

      case :zlib.safeInflate(z, compressed) do
        {_, out} -> IO.iodata_to_binary(out)
      end
    rescue
      _ -> ""
    catch
      _, _ -> ""
    after
      :zlib.close(z)
    end
  end

  defp classed(fw), do: fw.modules -- fw.kept

  @doc false
  # :yes replaces any copy; a selective mode refuses a :differs module,
  # then replaces only when the build adds what it is about.
  @spec verdict(mode(), atom(), %{module() => class()}, firmware(), [{module(), binary()}]) ::
          :replace | :keep | {:error, {:code_differs, atom(), module()}}
  def verdict(:yes, _app, _classes, _fw, _beams), do: :replace

  def verdict(mode, app, classes, fw, beams) when mode in @selective do
    case classes |> Enum.filter(&match?({_, :differs}, &1)) |> Enum.sort() do
      [{mod, :differs} | _] -> {:error, {:code_differs, app, mod}}
      [] -> if gain?(mode, classes, fw, beams), do: :replace, else: :keep
    end
  end

  def verdict(:no, _app, _classes, _fw, _beams), do: :keep

  defp gain?(:stripped_only, classes, _fw, _beams),
    do: Enum.any?(classes, fn {_, class} -> class in [:stripped, :shaken] end)

  defp gain?(:missing_docs, _classes, fw, beams), do: lacks?(fw, beams, ~c"Docs")
  defp gain?(:missing_debug, _classes, fw, beams), do: lacks?(fw, beams, ~c"Dbgi")

  # A module both copies have whose build has `chunk` and firmware not.
  defp lacks?(fw, beams, chunk) do
    fw_mods = classed(fw)

    Enum.any?(beams, fn {mod, bin} ->
      file = fw.files[mod]

      mod in fw_mods and chunk in chunks(bin) and
        (file == nil or chunk not in chunks(file))
    end)
  end

  ## Selection

  @doc false
  # The requested apps the firmware has and `mode` replaces, each pinned
  # to the firmware's version; a chunk keep leaves the requests. An app
  # this VM loaded from the store (`active`) is the plan's, as today.
  @spec select([{atom(), String.t() | nil}], Env.t(), %{atom() => String.t()}, mode(), pid()) ::
          {:ok, selection()} | {:error, term()}
  def select(requests, _env, _active, :no, _caller),
    do: {:ok, %{requests: requests, replace: %{}, kept: []}}

  def select(requests, env, active, mode, caller) do
    Enum.reduce_while(requests, {:ok, %{requests: [], replace: %{}, kept: []}}, fn
      {app, req} = request, {:ok, acc} ->
        case select_one(app, req, env, active, mode, caller) do
          :leave -> {:cont, {:ok, %{acc | requests: acc.requests ++ [request]}}}
          {:keep, _fw} -> {:cont, {:ok, %{acc | kept: acc.kept ++ [app]}}}
          {:replace, fw} -> {:cont, {:ok, replace(acc, app, fw)}}
          {:error, _} = error -> {:halt, error}
        end
    end)
  end

  defp replace(acc, app, fw),
    do: %{acc | requests: acc.requests ++ [{app, fw.vsn}], replace: Map.put(acc.replace, app, fw)}

  defp select_one(app, req, env, active, mode, caller) do
    cond do
      Map.has_key?(active, app) or not Map.has_key?(env.present, app) ->
        :leave

      kind = protected(app, caller) ->
        {:error, {:replace_protected, app, kind}}

      true ->
        case firmware(app) do
          {:ok, fw} -> pinned(app, req, mode, fw)
          :error -> :leave
        end
    end
  end

  defp pinned(app, req, mode, fw) do
    cond do
      not meets?(fw.vsn, req) -> {:error, {:already_present, app, fw.vsn}}
      chunk_keep?(mode, fw) -> {:keep, fw}
      true -> {:replace, fw}
    end
  end

  defp meets?(_vsn, nil), do: true

  # Equal strings first: "2.5" is the firmware's version though Version cannot read it.
  defp meets?(vsn, vsn), do: true

  # MixInstall pads OTP-style versions privately: exact match for a version,
  # and a vsn Version cannot read meets no requirement.
  defp meets?(vsn, req) do
    case Version.parse(req) do
      {:ok, _} ->
        vsn == req

      :error ->
        with {:ok, version} <- Version.parse(vsn),
             {:ok, requirement} <- Version.parse_requirement(req) do
          Version.match?(version, requirement)
        else
          _ -> false
        end
    end
  end

  @doc false
  # "stripped 8, same 1".
  @spec summary(%{module() => class()}) :: String.t()
  def summary(classes) do
    counts = classes |> Map.values() |> Enum.frequencies()

    @summary_order
    |> Enum.filter(&Map.has_key?(counts, &1))
    |> Enum.map_join(", ", &"#{&1} #{counts[&1]}")
  end
end
