# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.InstallError do
  @moduledoc """
  Raised by `Precompiled.mix_install/2` when it installs nothing.
  `raise Precompiled.InstallError, "text"` and `message: "text"` work too,
  with `reason` nil.

  `reason` is the term: one of `Precompiled.install/2`'s error reasons
  (listed in `Precompiled`), or one of `mix_install/2`'s own:

    * `{:bad_dep, dep}`, `{:bad_requirement, app, requirement}`;
    * `{:dep_option, app, key, value}`, a dependency option a device cannot
      honour (`path:`, `git:`, `only:`, ...);
    * `{:mix_option, key, value}`, a `Mix.install/2` option a device
      cannot honour (`lockfile:`, `config_path:`, a non-empty
      `system_env:`), or an `install/2` option `mix_install/2` does not
      take (`dry_run:`, `report:`, `start:`);
    * `{:config_protected, app, :otp | :elixir | :installer}`, `config:`
      for an app of OTP or Elixir, or one this library runs on or reads
      (itself, its runtime closure, `castore`, `nerves_runtime`,
      `nerves_time`);
    * `{:elixir, requirement, version}`, the `elixir:` option misses;
    * `{:firmware_version, app, version, requirement}`, an app the
      firmware has at a version the requirement misses;
    * `{:installed_version, app, version, requirement}`, the same for an
      app installed earlier in this VM;
    * `{:version_unreadable, app, version, requirement}`, an app the device
      has at a version no requirement can be checked against (OTP's
      four-part versions such as `11.7.8.1`);
    * `{:config_compile_env, app, version, :firmware | :installed, text}`,
      `config:` changes what an app the device has read at compile time;
    * `{:config_unchecked, app, version, :firmware | :installed}`, any
      `config:` while an app the device has has compile-time reads that
      cannot be told (a firmware `.app` that does not read, or an app
      loaded from a store that this client did not activate in this VM);
    * `{:start_failed, app, why}`, an app that did not start;
    * `{:replace_protected, app, :otp | :elixir | :installer | :caller}`, an
      app `replace_existing_code` never replaces;
    * `{:code_differs, app, mod}`, a firmware module that differs from the
      build without being a reduced copy (only `:yes` replaces it);
    * `{:replace_failed, app, why}`, a replace refused before its swap, or
      failed and undone: the firmware code is in place;
    * `{:restore_failed, app, why}`, one whose undo failed too: reboot to
      restore the firmware code.

  `message` says it in words.
  """

  alias Precompiled.Device.Output

  defexception [:reason, :message]

  @type t :: %__MODULE__{reason: term(), message: String.t()}

  @impl true
  def exception(message) when is_binary(message), do: %__MODULE__{message: message}

  def exception(opts) when is_list(opts) do
    reason = Keyword.get(opts, :reason)
    %__MODULE__{reason: reason, message: Keyword.get_lazy(opts, :message, fn -> say(reason) end)}
  end

  # A reason holding a term its clause does not expect is still a message.
  defp say(reason) do
    text(reason)
  rescue
    _ -> "install failed: #{inspect(reason)}"
  end

  @hex_only "it installs only signed builds of Hex packages"
  @system_env "is not supported on a device: it cannot check a build against environment " <>
                "variables set for its compile"

  @doc false
  # The message for `reason`: one sentence, in the words the lines use.
  @spec text(term()) :: String.t()
  def text({:bad_dep, dep}) do
    "#{inspect(dep)} is not a dependency: give :app, {:app, requirement}, {:app, opts} " <>
      "or {:app, requirement, opts}"
  end

  def text({:bad_requirement, app, req}),
    do: "#{app}: #{inspect(req)} is not a version requirement"

  def text({:dep_option, app, key, value}), do: "#{app}: #{dep_option(key, value)}"
  def text({:mix_option, key, value}), do: mix_option(key, value)

  def text({:elixir, req, running}),
    do:
      "this install declared it supports only Elixir #{req} but this device runs Elixir #{running}"

  def text({:firmware_version, app, vsn, req}) do
    "the firmware has #{app} #{vsn}, which does not match #{inspect(req)}; a device does not " <>
      "replace an app its firmware has unless replace_existing_code asks for it, and then only " <>
      "at the firmware's version: change the requirement (to #{inspect("~> " <> vsn)}) " <>
      "or update the firmware"
  end

  def text({:version_unreadable, app, vsn, req}) do
    "#{app} #{vsn}, which this device has, is no semantic version: the requirement " <>
      "#{inspect(req)} cannot be checked against it; give #{inspect(app)} without a requirement"
  end

  def text({:installed_version, app, vsn, req}) do
    "#{app} #{vsn}, installed earlier in this VM, does not match #{inspect(req)}; a loaded " <>
      "app is never replaced: run Precompiled.uninstall(#{inspect(app)}) (with cascade: true " <>
      "when other installed apps need it) and then this again, or reboot (nothing installed " <>
      "is loaded at boot)"
  end

  def text({:config_protected, app, kind}) do
    "config: may not set #{inspect(app)}: #{protected(kind)}, and a notebook may not " <>
      "reconfigure it on a device"
  end

  def text({:config_unchecked, app, vsn, :installed}) do
    "config: cannot be checked: #{app} #{vsn}, loaded from the store, was not activated " <>
      "by this client in this VM, so what it read at compile time, of any app, is not " <>
      "known: reboot, or run Precompiled.uninstall(#{inspect(app)}), then run this again"
  end

  def text({:config_unchecked, app, vsn, :firmware}) do
    "config: cannot be checked: #{app} #{vsn}, in the firmware, has a .app this client " <>
      "cannot read, so what it read at compile time, of any app, is not known, and a " <>
      "device cannot recompile it: drop config:, or update the firmware"
  end

  def text({:config_compile_env, app, vsn, where, why}) do
    "config: changes what #{app} #{vsn} (#{where(where)}) read at compile time (#{why}); " <>
      "a device cannot recompile it"
  end

  # install/2's reasons.
  def text({:bad_request, request}), do: "#{inspect(request)} is not a request"

  def text({:bad_option, key}) when is_atom(key),
    do: "#{inspect(key)} is not an option, or its value is not one it takes"

  def text({:bad_option, opts}), do: "the options are not a keyword list: #{inspect(opts)}"
  def text({:bad_source, source}), do: "#{inspect(source)} is not a source this library reads"

  def text({:source_not_allowed, source}) do
    shown = if is_binary(source), do: source, else: inspect(source)

    "a call names only a file:// bundle as its source, not #{shown}: a network source is set " <>
      "in the firmware's config (config :precompiled, :device, source: ...)"
  end

  def text({:content_not_allowed, _origins}) do
    "content origins are set in the firmware's config only " <>
      "(config :precompiled, :device, content: [...])"
  end

  def text({:clock_unsynchronized, _now}) do
    "the batch looks expired or not yet valid, and the clock is not NTP-synchronized yet; " <>
      "wait for NTP, then retry"
  end

  def text({:missing_app, app}) do
    "the firmware has no #{inspect(app)}, which an online install needs: add it to the " <>
      "release, or install from a file:// bundle"
  end

  def text({:batch, why}), do: "the signed batch was refused: #{why}"
  def text({:no_build, pkg, why}), do: "no build of #{pkg} matches this device: #{why}"

  def text({:needs, needs}) do
    "it needs #{Enum.map_join(needs, ", ", fn {app, vsn} -> "#{app} #{vsn}" end)}, and " <>
      "closure: false installs no dependencies"
  end

  def text({:not_allowed, app}) do
    "#{app} is not in the firmware's allow list (config :precompiled, :device, allow: [...])"
  end

  def text({:already_present, app, vsn}),
    do:
      "the device already has #{app} #{vsn}, and replace_existing_code does not replace it " <>
        "(it is :no, or the mode finds nothing to replace it for, or another version was asked)"

  def text({:replace_protected, app, kind}) do
    why =
      case kind do
        :otp -> "an app of OTP"
        :elixir -> "an app of Elixir"
        :installer -> "an app this library runs on or reads"
        :caller -> "the app this call runs in, or whose code it runs"
      end

    "#{app} is #{why}, and is never replaced"
  end

  def text({:code_differs, app, mod}) do
    "the firmware's #{inspect(mod)} of #{app} differs from the build without being a reduced " <>
      "copy of it; only replace_existing_code: :yes replaces it"
  end

  def text({:replace_failed, app, why}),
    do: "replacing #{app} failed (#{inspect(why)}); the firmware code is in place"

  def text({:in_use, mod, pids}) when is_list(pids) do
    "#{inspect(mod)} is running in other processes (#{Enum.map_join(pids, ", ", &inspect/1)}): " <>
      "stop those processes and call again"
  end

  def text({:restore_failed, app, why}),
    do:
      "restoring the firmware code of #{app} failed (#{inspect(why)}); " <>
        "reboot to restore the firmware code"

  def text({:module_loaded, mod, path}),
    do: "module #{inspect(mod)} is already loaded, from #{path}"

  def text({:module_conflict, mod, path}),
    do: "module #{inspect(mod)} is already on the code path, at #{path}"

  def text({:noexec, mount}),
    do: "the store is on #{mount}, mounted noexec: native code cannot load from it"

  def text({:conflict, app, vsns}),
    do: "one install needs two versions of #{app}: #{Enum.join(vsns, " and ")}"

  def text({:too_big, needed, free}) do
    "not enough space: needs #{Output.size(needed)}, #{Output.size(free)} free under the " <>
      "store limit (max_bytes:)"
  end

  def text({:too_many, n, max}), do: "#{n} apps to install, more than max_closure: #{max}"
  def text({:enospc, path}), do: "no space left on device, at #{path}"
  def text({:unsafe_store, why}), do: "the store is unsafe: #{unsafe(why)}"
  def text({:rename, posix}), do: "the store refused a commit: #{posix(posix)}"
  def text({:bad_staging, path}), do: "the store refused a commit: bad staging dir #{path}"
  def text({:fetch, pkg, why}), do: "#{pkg}: #{why}"
  def text({:elf, why}) when is_binary(why), do: why
  def text({:libs, app, %{text: why}}), do: "#{app}: #{why}"

  def text({:on_load_failed, mod, why}),
    do: "the on_load of #{inspect(mod)} failed: #{inspect(why)}"

  def text({:start_failed, app, {:load, why}}), do: "#{app} did not load: #{inspect(why)}"

  def text({:start_failed, app, {dep, why}}) when is_atom(dep),
    do: "#{app} did not start: #{dep}: #{Application.format_error(why)}"

  def text({:start_failed, app, why}), do: "#{app} did not start: #{inspect(why)}"
  def text(:busy), do: "another install holds the store; try again"

  def text(:disabled),
    do: "installing is turned off in this firmware (config :precompiled, :device, enabled: false)"

  def text({:internal, why}), do: "internal error: #{why}"
  def text(posix) when is_atom(posix), do: "the store refused a commit: #{posix(posix)}"
  def text(other), do: "install failed: #{inspect(other)}"

  defp protected(:otp), do: "it is part of OTP"
  defp protected(:elixir), do: "it is part of Elixir"
  defp protected(:installer), do: "the installer runs on it or reads it"

  defp where(:firmware), do: "in the firmware"
  defp where(:installed), do: "installed earlier"

  defp dep_option(key, _value) when key in [:git, :github, :path, :in_umbrella],
    do: "#{key}: is not supported on a device: #{@hex_only}"

  defp dep_option(key, _value)
       when key in [:ref, :branch, :tag, :submodules, :sparse, :subdir, :depth],
       do: "#{key}: names a git source, which a device does not install from: #{@hex_only}"

  defp dep_option(:organization, _value),
    do: "organization: is not supported on a device: a private package is never built"

  defp dep_option(:repo, value),
    do: "repo: #{inspect(value)} is not supported on a device: builds are of hex.pm packages only"

  defp dep_option(:hex, value) do
    "hex: #{inspect(value)} is not supported on a device: it installs the package named " <>
      "as the app"
  end

  defp dep_option(:env, value),
    do:
      "env: #{inspect(value)} is not supported on a device: it installs builds compiled as :prod"

  defp dep_option(:compile, _value),
    do: "compile: is not supported on a device: a custom compile command builds something else"

  defp dep_option(:manager, _value),
    do: "manager: is not supported on a device: it takes the build Mix makes by default"

  defp dep_option(:system_env, _value), do: "system_env: #{@system_env}"

  defp dep_option(:app, value),
    do: "app: #{inspect(value)} is not supported on a device: it loads every app from its .app"

  defp dep_option(key, _value) when key in [:only, :targets] do
    "#{key}: is not supported on a device: it has no Mix env or target to pick deps by; " <>
      "list only the deps to install"
  end

  defp dep_option(key, value),
    do: "#{key}: #{inspect(value)} is not a dependency option a device can honour"

  defp mix_option(:config_path, _value),
    do: "config_path: is not supported on a device: give the values with config:"

  defp mix_option(:lockfile, _value),
    do:
      "lockfile: is not supported on a device: it cannot hold every dependency to a lock's versions"

  defp mix_option(:system_env, _value), do: "system_env: #{@system_env}"

  defp mix_option(key, _value) when key in [:dry_run, :report] do
    "#{key}: is an option of Precompiled.install/2: call it with dry_run: true to plan " <>
      "without installing"
  end

  defp mix_option(:start, _value),
    do: "start: is an option of Precompiled.install/2; use start_applications:"

  defp mix_option(:quiet, _value), do: "quiet: true contradicts verbose: true"
  defp mix_option(key, value), do: "#{key}: #{inspect(value)} is not supported on a device"

  defp unsafe(:writable_by_others), do: "writable by others"
  defp unsafe(:symlink), do: "a symlink"
  defp unsafe(:not_a_directory), do: "not a directory"
  defp unsafe(:not_owner), do: "not owned by this VM's user"
  defp unsafe(:marker), do: "its marker (.precompiled-store) is not a regular file"
  defp unsafe({:create, posix}), do: "cannot be created (#{posix(posix)})"
  defp unsafe({:stat, posix}), do: "cannot be read (#{posix(posix)})"
  defp unsafe({:unwritable, posix}), do: "cannot be written (#{posix(posix)})"
  defp unsafe({:marker, posix}), do: "its marker cannot be written (#{posix(posix)})"
  defp unsafe(other), do: inspect(other)

  defp posix(posix) when is_atom(posix), do: to_string(:file.format_error(posix))
  defp posix(other), do: inspect(other)
end
