# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.Env do
  @moduledoc false
  # What a running device is, read once per call: os-release for the Nerves
  # system, Nerves.Runtime.KV (when loaded) for the platform and
  # architecture, the release's own nerves_runtime for the target the
  # firmware was built for (firmware_mix_target/2), the VM for OTP, Elixir
  # and CPU, and for the apps present the loaded applications plus the
  # release's lib/<app>-<vsn> directories of apps that are shipped but not
  # loaded, matched later by name and exact version. Where both name an app
  # the loaded version wins. No Mix, no Hex.

  @default_os_release ["/usr/lib/os-release", "/etc/os-release"]
  # Device.Store's provenance file, which every entry of its store carries.
  @store_provenance ".precompiled.json"

  defstruct [
    :system,
    :platform,
    :arch,
    :otp,
    :otp_full,
    :compiler,
    :elixir,
    :cpu,
    :mix_target,
    present: %{},
    mounts: []
  ]

  @type app_info :: %{vsn: String.t(), loaded?: boolean()}
  @type t :: %__MODULE__{
          system: {String.t(), String.t()} | nil,
          platform: String.t() | nil,
          arch: String.t() | nil,
          otp: String.t(),
          otp_full: String.t() | nil,
          compiler: String.t() | nil,
          elixir: String.t(),
          cpu: String.t(),
          mix_target: String.t() | nil,
          present: %{atom() => app_info()},
          mounts: [{mountpoint :: String.t(), options :: [String.t()]}]
        }

  @spec load(keyword()) :: t()
  def load(opts \\ []) do
    kv = Keyword.get(opts, :kv, &nerves_kv/0).() || %{}
    os_release_paths = Keyword.get(opts, :os_release_paths, @default_os_release)
    loaded = Keyword.get_lazy(opts, :loaded, &Application.loaded_applications/0)
    lib_dir = Keyword.get_lazy(opts, :lib_dir, &release_lib_dir/0)

    %__MODULE__{
      system: Precompiled.OsRelease.system(os_release_paths),
      platform: kv["nerves_fw_platform"],
      arch: kv["nerves_fw_architecture"],
      otp: Keyword.get_lazy(opts, :otp, fn -> to_string(:erlang.system_info(:otp_release)) end),
      # The full release (29.2) and the compiler application's version,
      # which the compiler boundaries read (OtpFloor.running/0); a Mix
      # release has no OTP_VERSION, so on a device the compiler (an
      # application Elixir needs) is what is known.
      otp_full: Keyword.get_lazy(opts, :otp_full, &Precompiled.OtpFloor.running_otp/0),
      compiler: Keyword.get_lazy(opts, :compiler, &Precompiled.OtpFloor.running_compiler/0),
      elixir: Keyword.get_lazy(opts, :elixir, &System.version/0),
      cpu:
        Keyword.get_lazy(opts, :cpu, fn ->
          to_string(:erlang.system_info(:system_architecture))
        end),
      mix_target:
        Keyword.get_lazy(opts, :mix_target, fn ->
          firmware_mix_target(Nerves.Runtime, lib_dir)
        end),
      present: present(loaded, lib_dir),
      mounts: mounts(Keyword.get(opts, :mounts_path, "/proc/mounts"))
    }
  end

  defp release_lib_dir(), do: Path.join(to_string(:code.root_dir()), "lib")

  @doc false
  # The target the firmware was built for, as nerves_runtime's
  # mix_target/0 (0.13.0 and later) returns it: an atom its compile took
  # from Mix.target() in the same `mix firmware` run that would compile a
  # dependency into this firmware. Read only from the release's own copy,
  # <lib_dir>/<app>-<vsn>/ebin/<module>.beam: an app this tool installed has
  # another path, or carries the store's provenance file, and its constant
  # would be the portal's build target. The path is checked before the
  # module is loaded, so nothing from elsewhere is loaded to ask it, and
  # again after, so the module that answers is the one checked. No such
  # module, no mix_target/0, an answer that is not a target name, a raise or
  # an exit: nil, not known. Called through apply/3 as nerves_kv/0 is.
  # `load` stands for Code.ensure_loaded?/1 in tests.
  @spec firmware_mix_target(module(), Path.t(), (module() -> boolean())) :: String.t() | nil
  def firmware_mix_target(mod, lib_dir, load \\ &Code.ensure_loaded?/1) do
    with true <- release_beam?(mod, lib_dir),
         true <- load.(mod),
         true <- release_beam?(mod, lib_dir),
         true <- function_exported?(mod, :mix_target, 0),
         target when is_atom(target) and target not in [nil, true, false, :""] <-
           apply(mod, :mix_target, []) do
      Atom.to_string(target)
    else
      _ -> nil
    end
  rescue
    # Catches everything: as for the KV store, a target that cannot be read
    # is one not known.
    _ -> nil
  catch
    _, _ -> nil
  end

  defp release_beam?(mod, lib_dir) do
    case :code.which(mod) do
      path when is_list(path) -> release_path?(List.to_string(path), mod, lib_dir)
      _ -> false
    end
  end

  defp release_path?(path, mod, lib_dir) do
    lib = Path.split(lib_dir)

    case Enum.split(Path.split(path), length(lib)) do
      {^lib, [app_dir, "ebin", beam]} ->
        app_dir not in [".", ".."] and beam == "#{mod}.beam" and
          not File.exists?(Path.join([lib_dir, app_dir, @store_provenance]))

      _ ->
        false
    end
  end

  # Nerves.Runtime is not a dependency of this library: called through
  # apply/3 only when it is loaded, so neither the compiler nor xref sees a
  # reference.
  defp nerves_kv() do
    if Code.ensure_loaded?(Nerves.Runtime.KV),
      do: apply(Nerves.Runtime.KV, :get_all_active, []),
      else: nil
  rescue
    # Catches everything: the KV store is optional context, and one that
    # raises or exits is the same as none.
    _ -> nil
  catch
    _, _ -> nil
  end

  defp present(loaded, lib_dir) do
    from_lib =
      for name <- ls(lib_dir),
          {:ok, app, vsn} <- [split_release(name)],
          into: %{},
          do: {app, %{vsn: vsn, loaded?: false}}

    Enum.reduce(loaded, from_lib, fn {app, _desc, vsn}, acc ->
      Map.put(acc, app, %{vsn: to_string(vsn), loaded?: true})
    end)
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      _ -> []
    end
  end

  # "<app>-<vsn>": the version starts at the first "-" followed by a digit,
  # so a pre-release (foo-1.0.0-rc.1) keeps its whole version and a dashed
  # name (my-app-1.0.0) keeps its whole name. The version must parse, and
  # the app must already be an atom. Device.Store names its entries the
  # same way but parses them itself, without the atom rule: a cached app
  # need not be named in this VM yet.
  @doc false
  @spec split(String.t()) :: {:ok, atom(), String.t()} | :error
  def split(name) do
    case Regex.run(~r/\A(.+?)-(\d.*)\z/, name, capture: :all_but_first) do
      [app, vsn] -> app_vsn(app, vsn)
      _ -> :error
    end
  end

  @doc false
  # split/1 for a dir of the release's own lib dir: the firmware ships it,
  # so its app is present even when nothing has named the atom yet. The
  # atom is made only for a plain app name.
  @spec split_release(String.t()) :: {:ok, atom(), String.t()} | :error
  def split_release(name) do
    case Regex.run(~r/\A([a-z][a-z0-9_]*)-(\d.*)\z/, name, capture: :all_but_first) do
      [app, vsn] -> app_vsn(app, vsn, &{:ok, String.to_atom(&1)})
      _ -> split(name)
    end
  end

  defp app_vsn(app, vsn, to_atom \\ &existing/1) do
    with {:ok, _} <- Version.parse(pad(vsn)),
         {:ok, atom} <- to_atom.(app) do
      {:ok, atom, vsn}
    else
      _ -> :error
    end
  end

  # OTP app versions have two to four parts (kernel-10.4, ssl-11.7.8.1);
  # Version needs exactly three before any pre-release or build suffix.
  defp pad(vsn) do
    case Regex.run(~r/\A(\d+(?:\.\d+)*)(.*)\z/, vsn, capture: :all_but_first) do
      [core, rest] -> three(String.split(core, ".")) <> rest
      _ -> vsn
    end
  end

  defp three([a, b]), do: "#{a}.#{b}.0"
  defp three([a, b, c | _]), do: "#{a}.#{b}.#{c}"
  defp three(parts), do: Enum.join(parts, ".")

  defp existing(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> :error
  end

  defp mounts(path) do
    case File.read(path) do
      {:ok, text} ->
        for line <- String.split(text, "\n"),
            [_dev, mountpoint, _type, options | _] <- [String.split(line, " ")],
            do: {mountpoint, String.split(options, ",")}

      _ ->
        []
    end
  end
end
