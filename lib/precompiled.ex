# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled do
  @moduledoc """
  Installs signed precompiled libraries into a running Nerves device, with
  no Mix, no Hex and no compiler.

      Precompiled.install(:recon)
      Precompiled.install({:circuits_gpio, "2.3.1"})
      Precompiled.install([:recon, {:circuits_gpio, "~> 2.3"}])
      Precompiled.install(:recon, dry_run: true)
      Precompiled.install(:recon, source: "file:///media/usb/precompiled")
      Precompiled.mix_install([:recon, {:circuits_gpio, "~> 2.3"}])
      Precompiled.list()
      Precompiled.uninstall(:recon)
      Precompiled.report()

  A call selects the build that matches the device (its Nerves system and
  version, OTP, Elixir, CPU and the apps it already has, by name and exact
  version), verifies every byte through the signed root, batch, manifest
  and file hashes, stages the files under the store directory, and loads
  and starts them. Absent runtime dependencies are installed with it, as
  one unit for the running VM: anything that fails leaves the code path
  and the loaded apps as they were. The store is a cache and may change
  before a later step fails: least recently used entries can be evicted
  for room, and builds that verified and were committed stay in it,
  unloaded, for a later call. Nothing is compiled and nothing unsigned is
  loaded. An app the firmware has is replaced only when you ask for it with
  `replace_existing_code`, and only by the build of the same version.

  It is available by default. Nothing runs on its own: only someone with a
  shell on the device calls it. The files stay in the store across reboots
  as a cache, but nothing is loaded at boot.

  ## Cache

  Installed builds stay in `dir` across reboots, but nothing is loaded at
  boot. Installing the same build again loads it from there without
  downloading, after checking every cached file against the signed hashes
  of the current batch. The cache is bounded by `max_bytes` and evicts the
  least recently used builds that are not loaded. `Precompiled.clean/0`
  empties it.

  A network install also keeps the documents it fetches by sha256 (each
  manifest and the batch's systems table) in `dir/.documents`, and the
  next call reads them from there: a copy is used only when its bytes
  hash to the sha256 the verified batch names, so it is byte for byte
  what the source would send, and any other copy is removed and the
  document downloaded. The batch and the root are never kept there.
  `max_document_bytes` bounds it, apart from `max_bytes`, least recently
  used first, so the store can take up to both (96 MB by default). When
  staging finds the disk full, the call empties the document cache and
  stages once more. A dry run only reads it; a `file://` bundle install
  never reads or writes it. Each network install that asked the source
  for the batch prints one line with what it downloaded and what the
  store gave it instead, documents and files apart.

  ## Options

  | Option | Default | Meaning |
  | --- | --- | --- |
  | `:source` | `config :precompiled, :device, source:`, else the official API | Per call: `file://DIR` for a bundle only. A network source (`https://...`, or `http://` on loopback only) is set in the firmware's config, never per call: a call naming one is refused with `{:source_not_allowed, source}` (see the Trust guide). The default is `https://compatibility.nerves-project.org/api/precompiled`, checked against the root this library ships. |
  | `:deadline_seconds` | as on the host | Same meaning as the host config key. |
  | `:cacerts_path` | none | A PEM CA bundle to verify an `https` source with (a path). |
  | `:dir` | `/data/precompiled` | The store. Its trust state lives in `DIR/.trust`: a call with another `:dir` gets its own trust state (root chain and sequence floors), starting again from the shipped root. |
  | `:start` | `true` | Start the installed apps (`:temporary`) after loading them. |
  | `:closure` | `true` | Install absent runtime dependencies. An optional one (in the `.app`'s `optional_applications` or marked optional in the build's `declared`) is installed only when it is in the request, as in `install([:axon, :kino])`; otherwise the build installs without it and a line names it, and a build locked without it is preferred. `false` refuses with `{:needs, [...]}` instead. |
  | `:replace_existing_code` | `:no` | Replace a requested app the firmware has with the portal build of the same version: `:no`, `:yes`, `:stripped_only`, `:missing_docs` or `:missing_debug` (see "Replacing a firmware app" in the device guide). A call value wins over the firmware's config. Any other value is `{:bad_option, :replace_existing_code}`. |
  | `:max_closure`, `:max_bytes` | 25, 64 MB | Bounds on the apps of one call and on the store's size. |
  | `:max_document_bytes` | 32 MB | Bound on the store's document cache (see Cache), counted apart from `:max_bytes`, so the store can take both; `0` keeps no documents. |
  | `:dry_run` | `false` | Select and plan, verify the trust chain, fetch the manifests and `.app` files only. Returns the plan, whose `transfer` says what it fetched and reused. It writes no entry, staging dir, document or eviction: only the trust state in `DIR/.trust`, and the store dir and its marker when they do not exist yet. |
  | `:report` | none | With `dry_run: true`, write the device facts and the plan as JSON to this path (for `mix precompiled.bundle --device-report`). |
  | `:quiet` | `false` | Print nothing. |

  Another trust anchor than the shipped `priv/precompiled/root.json` is
  set in the firmware's config only (`config :precompiled,
  :device, root: path`), never per call. So are content origins
  (`content: [url]`, mirrors or CDNs): a call passing `:content` gets
  `{:error, {:content_not_allowed, origins}}`.

  The device facts, the clock check, the trust anchor and the network
  source have test seams (`:env`, `:clock_synchronized?`, `:root`, an
  `https` or loopback `:source`), and so do the directories the device's
  libraries are looked up in (`:lib_roots`, `/lib` and `/usr/lib`
  otherwise), the retries on a busy store and the waits before a download
  is retried. A call may pass them only when this library is built in its
  own test env and its application env has `test_seams: true`, as its own
  test suite sets; otherwise, as in every build a firmware or project
  makes, they are refused as unknown options, and the firmware's
  `:device` config never sets them.

  `config :precompiled, :device, enabled: false` in the firmware
  disables `install/2` (`{:error, :disabled}`); `list/1`, `uninstall/2`
  and `clean/1` keep working, so what is installed can still be removed.
  `allow: [app]` limits installs to those apps, closure members included.
  Both are read from the firmware's config only: a call can neither pass,
  widen nor clear them. The same config may set the defaults of `source`,
  `content`, `root`, `cacerts_path`, `deadline_seconds`, `dir`,
  `max_bytes`, `max_document_bytes`, `max_closure`, `start`, `closure`,
  `replace_existing_code` and `quiet`; any other key there is ignored.

  An online call does not wait for NTP: it goes ahead with the clock as it
  is, and the batch's own time checks (expiry, a future issue time, a
  clock before this library's build) decide. When one of them refuses the
  batch and the clock is not synchronized yet (`NervesTime.synchronized?/0`,
  when `nerves_time` is in the firmware), the call says to wait for NTP
  and returns `{:error, {:clock_unsynchronized, now}}`; with a
  synchronized clock it is the batch refusal. A `file://` bundle with a signed
  `offline.json` needs no clock and no network at all; one without it is
  bounded by its batch's own expiry, judged against the device clock (no
  NTP needed, but a clock before this library's build is refused).

  ## Return values

    * `{:ok, [%Precompiled.Installed{}]}`, the apps this call installed
      (empty when everything was already there);
    * with `dry_run: true`, `{:ok, %Precompiled.Plan{}}`;
    * `{:error, reason}`, where `reason` is one of:
      * `{:bad_request, term}`, `{:bad_option, key}`, `{:bad_source, s}`;
      * `{:source_not_allowed, s}`, a per-call source that is not `file://`;
      * `{:content_not_allowed, origins}`, per-call content origins (set
        them in the firmware's `:device` config);
      * `{:clock_unsynchronized, now}`, the batch's times do not hold and
        the clock is not NTP-synchronized yet;
      * `{:missing_app, app}`, a network app the firmware leaves out;
      * `{:batch, why}`, the trust chain refused (`why` is the client's
        batch refusal text);
      * `{:no_build, pkg, why}`, the first failed rule of the build that
        got furthest;
      * `{:needs, [{app, vsn}]}`, with `closure: false`;
      * `{:not_allowed, app}`;
      * `{:already_present, app, vsn}`, the firmware has it and the mode does
        not replace it (or the version asked for is not the firmware's);
      * `{:replace_protected, app, :otp | :elixir | :installer | :caller}`, an
        app that is never replaced: OTP's, Elixir's, one this library runs
        on or reads (itself, its runtime closure, `castore`,
        `nerves_runtime`, `nerves_time`), or the one the call runs in or
        whose code the calling process runs;
      * `{:code_differs, app, mod}`, a selective mode found a firmware
        module whose code differs without being a reduced copy of the
        build's (only `:yes` replaces it);
      * `{:replace_failed, app, why}`, the replace was refused before its
        swap, or the swap failed and was undone: the firmware code is in
        place;
      * `{:restore_failed, app, why}`, the restore failed too: reboot to
        restore the firmware code;
      * `{:module_loaded | :module_conflict, mod, path}`;
      * `{:noexec, mount}`;
      * `{:conflict, app, [vsn]}`, two versions of one app in one call;
      * `{:too_big, needed, free}` (in bytes, `free` under `max_bytes`; the
        line printed names the store and the largest build),
        `{:too_many, n, max}`;
      * `{:enospc, path}`, a full disk while staging or committing;
      * `{:unsafe_store, why}`;
      * `{:rename, posix}`, `{:bad_staging, path}`, or a posix atom such
        as `:eacces`, when the store refuses a commit;
      * `{:fetch, pkg, why}`, a file that did not verify;
      * `{:elf, why}`, a native library built for another CPU;
      * `{:libs, app, reason}`, a native build needs a library the device
        does not have, or a symbol version its library does not define.
        `reason.code` is `:needed_lib_missing` or `:symbol_version_missing`
        (`:malformed_entry` for needs that do not read), `reason.args` its
        soname and version, and `reason.text` the line;
      * `{:on_load_failed, mod, reason}`;
      * `{:start_failed, app, reason}`;
      * `{:in_use, mod, pids}`, `{:in_use_by, [app]}`, `{:not_installed, app}`;
      * from `uninstall/2`: `{:stop_failed, app, why}`, the app would not
        stop or unload, and `{:in_use, app}`, with `remove: true`, when
        its files are still in use;
      * `{:report, path, why}`, the dry run's report could not be written;
      * `:busy`, another call holds the store;
      * `:disabled`;
      * `{:internal, message}`.

  `install/2` never raises on the network or on bad input.
  `mix_install/2`, `Mix.install/2` for a device (Nerves Livebook), returns
  `:ok` or raises `Precompiled.InstallError` with one of these reasons, or
  one of its own.

  The store's lock serializes calls on this node. An installed app whose
  `start/2` itself calls `install/2` waits out the retries and gets
  `{:error, :busy}`.
  """

  alias Precompiled.Check
  alias Precompiled.CompileEnv
  alias Precompiled.Device.Documents
  alias Precompiled.Device.Elf
  alias Precompiled.Device.Env
  alias Precompiled.Device.Libs
  alias Precompiled.Device.Loader
  alias Precompiled.Device.MixInstall
  alias Precompiled.Device.Outcome
  alias Precompiled.Device.Output
  alias Precompiled.Device.Plan
  alias Precompiled.Device.Replace
  alias Precompiled.Device.Rules
  alias Precompiled.Device.Source
  alias Precompiled.Device.Store
  alias Precompiled.Device.Transfer
  alias Precompiled.Fetch
  alias Precompiled.Match
  alias Precompiled.Trust

  @defaults [
    start: true,
    closure: true,
    max_closure: 25,
    max_bytes: 64 * 1_048_576,
    max_document_bytes: 32 * 1_048_576,
    dry_run: false,
    quiet: false,
    lock_retries: 60,
    replace_existing_code: :no
  ]
  @common_keys [:dir, :quiet]
  @install_keys @common_keys ++
                  [
                    :source,
                    :content,
                    :cacerts_path,
                    :deadline_seconds,
                    :start,
                    :closure,
                    :max_closure,
                    :max_bytes,
                    :max_document_bytes,
                    :dry_run,
                    :replace_existing_code,
                    :report
                  ]
  # Test seams: they replace the device facts and the clock check, so a
  # call may pass them only while `:test_seams` is set in this library's
  # application env and the library was built in its own test env (its
  # own test suite; seams?/0). Otherwise they are unknown options.
  # :root swaps the trust anchor: per call only as a seam, otherwise the
  # firmware's :device config sets it.
  # :lib_roots replaces /lib and /usr/lib, where the device's libraries
  # are looked up.
  # :before_put is called by mix_install/2 between its checks and its put
  # of config: (tests of the store's lock).
  # :stage replaces Fetch.stage_verified/5 (tests of a full disk).
  # :lock_retries is how often a call retries a store another call holds
  # (60 otherwise; tests of the store's lock).
  # :fetch_retry_waits_ms are the waits before each retry of a download
  # that failed transiently (Precompiled.HTTP's own otherwise).
  @seam_keys [
    :env,
    :clock_synchronized?,
    :root,
    :lib_roots,
    :before_put,
    :stage,
    :lock_retries,
    :fetch_retry_waits_ms
  ]
  @uninstall_keys @common_keys ++ [:force, :cascade, :remove]
  @network_apps [:ssl, :inets, :public_key]
  # Set once a mix_install/2 call returned :ok in this VM: Mix.installed?/0
  # of the Mix that Precompiled.MixShim defines.
  @mix_install_completed {__MODULE__, :mix_install_completed}

  @type request :: atom() | {atom(), String.t()}

  @doc """
  Installs, loads and starts `request` and its absent runtime
  dependencies. See the module documentation for the options and reasons.
  """
  @spec install(request() | [request()], keyword()) ::
          {:ok, [Precompiled.Installed.t()]} | {:ok, Precompiled.Plan.t()} | {:error, term()}
  def install(request, opts \\ []) do
    request |> install_result(opts) |> said(opts)
  rescue
    e -> {:error, {:internal, Exception.message(e)}}
  catch
    kind, reason when kind in [:exit, :throw] ->
      {:error, {:internal, inspect({kind, reason})}}
  end

  # install/2 without the line it prints for an error: mix_install/2
  # raises the error instead.
  defp install_result(request, opts) do
    with {:ok, requests} <- normalize(request),
         :ok <- enabled(),
         {:ok, merged} <- normalize_opts(opts, install_keys()),
         :ok <- config_only(opts),
         {:ok, config} <- Source.config(merged),
         :ok <- network_apps(config) do
      Store.with_lock(fn -> locked_install(requests, config, merged) end, merged[:lock_retries])
    else
      error -> refused_early(error, opts)
    end
  rescue
    e -> {:error, {:internal, Exception.message(e)}}
  catch
    kind, reason when kind in [:exit, :throw] ->
      {:error, {:internal, inspect({kind, reason})}}
  end

  @doc """
  `Mix.install/2` on a running device: installs `deps` with one
  `install/2` call, skipping what the device already has. Returns `:ok`,
  or raises `Precompiled.InstallError`, whose message says why in words.
  On a runtime with no Mix, such as Nerves Livebook's,
  `Precompiled.MixShim.define/0` defines a `Mix` whose `install/2` is
  this function.

      Precompiled.mix_install([:recon, {:circuits_gpio, "~> 2.3"}])
      Precompiled.mix_install([:demo], config: [demo: [mode: :fast]])

  `deps` takes every shape `Mix.install/2` takes: `:app`,
  `{:app, requirement}`, `{:app, opts}` and `{:app, requirement, opts}`,
  for Hex packages.

    * A dep the device has, in its firmware or installed earlier in this
      VM, is skipped when its version meets the requirement (any version
      when none is given). Another version raises, unless
      `replace_existing_code` replaces the dep at the firmware's version. OTP's versions read as OTP shortens them (`10.4` is
      `10.4.0`); a four-part one (`11.7.8.1`) is checked against no
      requirement.
    * Everything else installs in one `install/2` call, so its closure,
      optional dependency and conflict rules see the whole list.
    * The same deps again (a notebook re-run) install nothing and ask the
      source nothing. A call with more deps installs the new ones, where
      `Mix.install/2` would raise: a device's VM outlives a notebook.

  A dependency option a device cannot honour raises, naming the dep and
  the option:

  | Option | Here |
  | --- | --- |
  | `:git`, `:github`, `:path`, `:in_umbrella` and the git options, `:organization` | Refused: only signed builds of public Hex packages exist. |
  | `:repo`, `:hex` | Taken when they name hex.pm (`"hexpm"`) and the app's own package; refused otherwise. |
  | `:env` | `:prod` taken; refused otherwise: builds are compiled as `:prod`. |
  | `:compile`, `:manager`, a non-empty `:system_env`, `app: false` | Refused: Mix would build the dependency another way. |
  | `:only`, `:targets` | Refused: a device has no Mix env or target to pick deps by. |
  | `:runtime` | `false`: installed and loaded, not started. The others are then started after the install, and one that fails to start raises with the apps left loaded. |
  | `:override`, `:optional`, `:warn_if_outdated` | Ignored: a device pins every dependency to the exact version the build that needs it was compiled with, and refuses a conflict rather than overriding it. |
  | anything else | Refused. |

  The options of `Mix.install/2`:

  | Option | Here |
  | --- | --- |
  | `:config` | Put into the application env (`persistent: true`) before anything is planned, as `Mix.install/2` does before it compiles: builds are compared with these values. It raises, changing nothing, when it names an app of OTP or Elixir, or one this library runs on or reads (itself, its runtime closure, `castore`, `nerves_runtime`, `nerves_time`): those decide how this call and every later one verifies, connects and reads the device. It raises too when it changes a key that an app the device has read at compile time, as far as that is known: for an app installed earlier, from any store dir, every read its build was matched on, which this VM records when it activates the build; for a firmware app, only its `.app`'s, which Mix writes for the `compile_env/3` reads of `Application` only. While any app the device has has reads that cannot be told, every `config:` is refused, naming that app: its reads may be of any app's keys. The checks, the put and the install run under the store's lock; nothing is put when the call is refused, an unsafe store included. It stays put when the install then fails. |
  | `:start_applications` | `false` loads without starting. |
  | `:elixir` | Raises when this Elixir misses it. |
  | `:verbose` | `true` prints `install/2`'s lines whatever the firmware's `quiet` says, and one line per dep skipped. |
  | `:config_path`, `:lockfile`, a non-empty `:system_env` | Refused: a device cannot check a build against a config file's env, a lock's versions or variables set for the compile. |
  | `:force`, `:consolidate_protocols`, `:compilers`, `:stop_unused_applications`, `:runtime_config` | Ignored: they change no build here. A cached build is checked against the current batch on every install, so `force: true` would fetch the same bytes. |

  Any other option is `install/2`'s (`:source` as a `file://` bundle,
  `:dir`, `:quiet`, ...), except `:dry_run`, `:report` and `:start`, which
  raise. The firmware's `:device` config applies as for `install/2`, but
  for its `start` default: `start_applications:` decides, as in
  `Mix.install/2`. `replace_existing_code:` works as for `install/2`, from
  the call or the config, but a firmware dep of OTP or Elixir, or one this
  library runs on or reads, stays skipped instead of refused; a replaced
  dep keeps the run state and start type it had. `force:` is accepted and
  ignored. A call refused before it installs records that no install ran,
  as `install/2` does, for `report/1`.
  """
  @spec mix_install([term()], keyword()) :: :ok
  def mix_install(deps, opts \\ []) do
    case mix_installed(deps, opts) do
      :ok ->
        :persistent_term.put(@mix_install_completed, true)
        :ok

      {:error, reason} ->
        raise Precompiled.InstallError, reason: reason
    end
  end

  @doc false
  @spec mix_install_completed?() :: boolean()
  def mix_install_completed?(), do: :persistent_term.get(@mix_install_completed, false)

  defp mix_installed(deps, opts) do
    case mix_checked(deps, opts) do
      {:ok, deps, mix, merged} ->
        fn -> mix_locked(deps, mix, merged) end
        |> Store.with_lock(merged[:lock_retries])
        |> mix_started(mix, opts)

      error ->
        refused_early(error, record_opts(opts))
    end
  rescue
    e -> {:error, {:internal, Exception.message(e)}}
  catch
    kind, reason when kind in [:exit, :throw] ->
      {:error, {:internal, inspect({kind, reason})}}
  end

  # What needs no device, store or env: the deps and the options.
  defp mix_checked(deps, opts) do
    with {:ok, deps} <- MixInstall.deps(deps),
         {:ok, mix, call} <- MixInstall.options(opts, System.version()),
         :ok <- protected_config(mix.config),
         {:ok, merged} <- normalize_opts(call, install_keys()),
         :ok <- config_only(call) do
      {:ok, deps, mix, merged}
    end
  end

  # Under the store's lock, one section: what the device has, whether
  # config: may be put, the put and the install. Another call can neither
  # load an app between the check and the put, nor see the put before the
  # install that it is for. Nothing is put when the call is refused here.
  defp mix_locked(deps, mix, merged) do
    env = Keyword.get_lazy(merged, :env, &Env.load/0)
    installed = installed_apps()

    with {:ok, absent, skipped} <- MixInstall.present(deps, installed, env.present),
         {:ok, absent, skipped} <- mix_replacing(absent, skipped, env, installed, merged),
         :ok <- config_ok(mix.config, installed, env),
         {:ok, config} <- install_config(absent, merged) do
      if is_function(merged[:before_put], 0), do: merged[:before_put].()
      if mix.config != [], do: Application.put_all_env(mix.config, persistent: true)
      if mix.verbose?, do: for(s <- skipped, do: Output.put(skipped_line(s), false))

      # The install starts what it installs, unless a dep it installs is
      # runtime: false: then it only loads, and the rest is started after.
      not_started = for d <- absent, not d.start?, do: d.app
      call_starts? = mix.start? and not_started == []
      opts = Keyword.put(merged, :start, call_starts?)

      with {:ok, installed} <- locked_absent(absent, config, opts) do
        ours = if call_starts?, do: [], else: started_after(installed) -- not_started
        {:ok, ours ++ for({d, _vsn, _where} <- skipped, d.start?, do: d.app)}
      end
    else
      {:error, _} = error -> {:refused, error}
    end
  end

  # A replacement keeps the run state and start type it had.
  defp started_after(installed), do: for(i <- installed, i.role != :replacement, do: i.app)

  # A firmware dep the mode replaces is installed (pinned to the firmware's
  # version) instead of skipped; install/2's own path then replaces it. An
  # app of OTP, Elixir or the installer stays skipped, as before the option.
  defp mix_replacing(absent, skipped, env, installed, merged) do
    mode = merged[:replace_existing_code]

    firmware =
      for {dep, _vsn, :firmware} = s <- skipped,
          mode == :no or Replace.protected(dep.app, self()) in [nil, :caller],
          do: {s, {dep.app, dep.req}}

    case Replace.select(Enum.map(firmware, &elem(&1, 1)), env, installed, mode, self()) do
      {:ok, %{replace: replace}} ->
        moved = for {{dep, _, _} = s, _} <- firmware, fw = replace[dep.app], do: {s, fw}
        pinned = for {{dep, _, _}, fw} <- moved, do: %{dep | req: fw.vsn}
        {:ok, absent ++ pinned, skipped -- Enum.map(moved, &elem(&1, 0))}

      {:error, _} = error ->
        error
    end
  end

  # The checks install/2 makes before its lock, when there is something to
  # install, and the store's own check its install makes first: every
  # refusal found before config: is put. The store is checked on a call
  # that installs nothing too, as install/2 refuses every call on an
  # unsafe one.
  defp install_config([], merged) do
    with :ok <- store_safe(Path.expand(merged[:dir])), do: {:ok, nil}
  end

  defp install_config(_absent, merged) do
    with :ok <- enabled(),
         {:ok, config} <- Source.config(merged),
         :ok <- network_apps(config),
         :ok <- store_safe(config.dir) do
      {:ok, config}
    end
  end

  defp store_safe(dir) do
    case Store.check_root(dir) do
      :absent -> :ok
      result -> result
    end
  end

  defp locked_absent([], _config, _opts), do: {:ok, []}

  defp locked_absent(absent, config, opts) do
    absent
    |> Enum.map(fn %{app: app, req: req} -> {app, req} end)
    |> locked_install(config, opts)
  end

  defp mix_started({:ok, to_start}, mix, _opts),
    do: if(mix.start?, do: start_all(to_start), else: :ok)

  defp mix_started({:refused, error}, _mix, opts), do: refused_early(error, record_opts(opts))
  defp mix_started(error, _mix, _opts), do: error

  # A refusal is recorded whatever the call passed, dry_run: included.
  defp record_opts(opts) do
    if is_list(opts) and Keyword.keyword?(opts), do: Keyword.delete(opts, :dry_run), else: opts
  end

  # Mix.install/2 starts every dep but those it was told not to; one that
  # does not start raises, the apps staying loaded.
  defp start_all(apps) do
    Enum.find_value(Enum.uniq(apps), :ok, fn app ->
      case Application.ensure_all_started(app, :temporary) do
        {:ok, _started} -> nil
        {:error, why} -> {:error, {:start_failed, app, why}}
      end
    end)
  end

  defp skipped_line({dep, vsn, where}) do
    detail = if where == :firmware, do: "in the firmware", else: "installed earlier"
    Output.line("#{dep.app} #{vsn}", "OK", detail)
  end

  # The apps loaded in this VM from a store, whatever its dir: those this
  # VM's loader activated, and any other loaded from a store entry (its lib
  # dir holds the entry's provenance file). app => version.
  defp installed_apps() do
    for {app, _desc, vsn} <- Application.loaded_applications(),
        Loader.activated?(app) or store_entry?(app),
        into: %{},
        do: {app, to_string(vsn)}
  end

  defp store_entry?(app) do
    case :code.lib_dir(app) do
      dir when is_list(dir) -> Store.entry_dir?(List.to_string(dir))
      _ -> false
    end
  end

  defp config_ok([], _installed, _env), do: :ok

  defp config_ok(config, installed, env),
    do: MixInstall.config_conflict(config, present_apps(installed, env), &CompileEnv.lookup/2)

  # Each app the device has with its compile_env items: an installed one's
  # as this VM recorded them when it activated the build (Loader; :unknown
  # without that record), then the firmware's (its .app's).
  defp present_apps(installed, env) do
    ours = for {app, vsn} <- installed, do: {app, vsn, :installed, Loader.matched_env(app)}

    firmware =
      for {app, %{vsn: vsn}} <- env.present, not Map.has_key?(installed, app) do
        {app, vsn, :firmware, MixInstall.app_items(MixInstall.read_app(app))}
      end

    ours ++ firmware
  end

  defp protected_config([]), do: :ok

  defp protected_config(config),
    do: MixInstall.config_protected(config, MixInstall.installer_apps(&MixInstall.read_app/1))

  @doc """
  The apps in the store, each with whether it is loaded in this VM (`[]`
  when there is no store yet), or `{:error, reason}`: a bad option, an
  unsafe store, `{:internal, message}`. Prints one line per app unless
  `quiet: true`.
  """
  @spec list(keyword()) :: [Precompiled.Installed.t()] | {:error, term()}
  def list(opts \\ []) do
    with {:ok, opts} <- common_opts(opts),
         :ok <- Store.check_root(opts[:dir]) do
      items = opts[:dir] |> Store.list() |> Enum.map(&installed/1)
      for i <- items, do: say(opts, list_line(i))
      items
    else
      {:error, reason} -> said({:error, reason}, opts)
      :absent -> []
    end
  rescue
    e -> {:error, {:internal, Exception.message(e)}}
  catch
    kind, reason when kind in [:exit, :throw] ->
      {:error, {:internal, inspect({kind, reason})}}
  end

  @doc """
  Unloads an installed app: stops it, unloads it, purges its modules and
  takes its directory off the code path. Its files stay in the store as a
  cache unless `remove: true`.

  Refuses `{:in_use_by, apps}` while other installed apps that are loaded
  need it, unless `cascade: true` (which unloads them first). Refuses
  `{:in_use, mod, pids}` while other processes run its code, unless
  `force: true`.

  An app that replaced a firmware app is restored instead: its store
  modules are dropped and the firmware's code loads and starts again, with
  the start type it had, and `remove: true` then deletes the store entry.
  Installed apps that need it are not in the way (the same version comes
  back), so `cascade:` has no meaning there.
  Nothing restores it at boot: a reboot brings the firmware code back.

  "In use" means code: processes running the app's modules, as
  `:code.soft_purge/1` sees them. Data is not detected: an open NIF
  resource or a reference into the app (a GPIO handle from
  `Circuits.GPIO.open/2`, say) held by a shell or another process does not
  stop the uninstall. Close such handles (`Circuits.GPIO.close/1`) before
  uninstalling.
  """
  @spec uninstall(atom(), keyword()) :: :ok | {:error, term()}
  def uninstall(app, opts \\ []) do
    with :ok <- app_request(app),
         {:ok, opts} <- normalize_opts(opts, uninstall_keys()) do
      dir = Path.expand(opts[:dir])

      Store.with_lock(
        fn ->
          case Store.check_root(dir) do
            :ok -> locked_uninstall(app, dir, opts, [app])
            :absent -> {:error, {:not_installed, app}}
            error -> error
          end
        end,
        opts[:lock_retries]
      )
    end
  rescue
    e -> {:error, {:internal, Exception.message(e)}}
  catch
    kind, reason when kind in [:exit, :throw] ->
      {:error, {:internal, inspect({kind, reason})}}
  end

  @doc """
  Empties the cache: removes every store entry that is not loaded in this
  VM, and every document the document cache keeps. Keeps `.trust` and
  whatever this VM is running from. Runs under the store's lock. Prints
  one summary line unless `quiet: true`. `bytes` counts the documents too.
  """
  @spec clean(keyword()) ::
          {:ok, %{removed: [atom()], bytes: non_neg_integer(), kept: [atom()]}} | {:error, term()}
  def clean(opts \\ []) do
    with {:ok, opts} <- common_opts(opts) do
      dir = Path.expand(opts[:dir])

      Store.with_lock(
        fn ->
          case Store.check_root(dir) do
            :ok -> locked_clean(dir, opts)
            :absent -> {:ok, %{removed: [], bytes: 0, kept: []}}
            error -> error
          end
        end,
        opts[:lock_retries]
      )
    end
  rescue
    e -> {:error, {:internal, Exception.message(e)}}
  catch
    kind, reason when kind in [:exit, :throw] ->
      {:error, {:internal, inspect({kind, reason})}}
  end

  defp locked_clean(dir, opts) do
    active = active(Store.list(dir))
    result = Store.clean(dir, active)
    say(opts, clean_line(result))
    {:ok, Map.take(result, [:removed, :bytes, :kept])}
  end

  defp clean_line(%{removed: removed, bytes: bytes, kept: kept, documents: documents}) do
    docs = if documents > 0, do: ", #{documents} documents", else: ""
    head = "precompiled: cache cleaned, #{length(removed)} removed#{docs} (#{Output.kb(bytes)})"
    if kept == [], do: head, else: "#{head}, kept loaded: #{Enum.join(kept, ", ")}"
  end

  # :source as install/2 takes it: config_only/1 refuses a network one per
  # call, and a file:// bundle has nowhere to send to.
  @report_keys [:yes, :contact, :dump, :dir, :source]
  # Seams: the question's answer and whether a terminal is there to ask on.
  @report_seams [:gets, :interactive?]

  @typedoc """
  What `report/1` did. `{:sent, id, false}` is a new report and its id (what
  retracting it needs); `{:sent, nil, true}` is one the source had already
  received. The rest: dumped, cancelled (a no, or no terminal to ask on),
  no install to report, an invalid `contact:`, reporting turned off in the
  firmware, or an error.
  """
  @type report_outcome ::
          {:sent, String.t() | nil, boolean()}
          | :dumped
          | :cancelled
          | :no_report
          | :invalid
          | :off
          | {:error, term()}

  @doc """
  Sends what the last `install/2` on this device hit, missed and failed to
  the configured source's `/reports`, after showing it and asking
  `Send this report to <host>? [y/N]`. Only `y` or `yes` sends.

      Precompiled.install(:circuits_gpio)
      Precompiled.report()                    # show, ask, send
      Precompiled.report(yes: true)           # no question
      Precompiled.report(contact: "@me")      # a handle for follow-up questions
      Precompiled.report(dump: true)          # print the exact JSON, send nothing

  Options: `yes: true` skips the question; `contact:` adds a handle (at
  most 100 characters); `dump: true` prints the JSON and `dump: path`
  writes it, sending nothing; `:dir` is the store, as for `install/2`.

  The question is asked only in an interactive shell (IEx on the console
  or over ssh). Without one (an `rpc`, a script) it shows the summary and
  cancels, unless `yes: true`. The source is the firmware's config (or the
  official API), never a per-call option, and never a `file://` bundle.

  Sent: each candidate's name, version, HIT/MISS/FAIL, reason code and
  arguments; the Elixir and OTP versions, OS family and architecture; the
  target, Nerves system and its version when the source knows that system
  (otherwise `custom`); and the version and checksum of each package the
  install planned and of its build's dependencies. Never sent: paths,
  host name, serial number, config values, environment variables or the
  printed details. A new report prints its id, the one thing needed to
  retract it (`DELETE <source>/reports/<id>`). Never raises.
  """
  @spec report(keyword()) :: report_outcome()
  def report(opts \\ []) do
    with {:ok, opts} <- report_opts(opts),
         :ok <- config_only(opts),
         :ok <- reporting_enabled(),
         {:ok, config} <- Source.config(Keyword.take(opts, [:dir, :source])),
         :ok <- network_source(config) do
      Precompiled.Report.run(report_where(config), report_run_opts(opts))
    end
  rescue
    e ->
      IO.puts("precompiled: report not sent: internal error (#{inspect(e.__struct__)})")
      {:error, :internal}
  catch
    kind, _reason when kind in [:exit, :throw] ->
      IO.puts("precompiled: report not sent: internal error (#{kind})")
      {:error, :internal}
  end

  defp report_opts(opts) do
    known = @report_keys ++ seams(@report_seams)

    cond do
      not (is_list(opts) and Keyword.keyword?(opts)) -> {:error, {:bad_option, opts}}
      key = Enum.find(Keyword.keys(opts), &(&1 not in known)) -> {:error, {:bad_option, key}}
      not is_boolean(Keyword.get(opts, :yes, false)) -> {:error, {:bad_option, :yes}}
      not is_binary(Keyword.get(opts, :dir, "")) -> {:error, {:bad_option, :dir}}
      true -> {:ok, opts}
    end
  end

  defp reporting_enabled() do
    if Keyword.get(device_config(), :enabled) == false do
      IO.puts("precompiled: off; nothing to report")
      :off
    else
      :ok
    end
  end

  defp network_source(%{bundle: true}) do
    IO.puts("precompiled: the source is a file:// bundle; reports go to a network source")
    {:error, :bundle_source}
  end

  defp network_source(_config), do: :ok

  defp report_where(config) do
    dir = config.dir

    %{
      config: config,
      project_dir: dir,
      read: fn -> Outcome.read(dir) end,
      payload: &Outcome.payload/2,
      header: &Outcome.header/1,
      no_report: "precompiled: no install recorded in #{dir}; run Precompiled.install/2 first"
    }
  end

  defp report_run_opts(opts) do
    yes = Keyword.get(opts, :yes, false)
    interactive? = Keyword.get_lazy(opts, :interactive?, &interactive?/0)
    gets = Keyword.get(opts, :gets, &IO.gets/1)

    gets =
      if interactive?,
        do: gets,
        else: fn _prompt ->
          IO.puts("precompiled: no terminal to ask on; pass yes: true to send")
          :eof
        end

    [yes: yes, contact: Keyword.get(opts, :contact), dump: dump(opts[:dump]), gets: gets]
  end

  defp dump(true), do: :stdout
  defp dump(path) when is_binary(path), do: path
  defp dump(_), do: nil

  # A shell someone types into: IEx on the console or over ssh echoes and
  # completes; an rpc, a script or a notebook does neither.
  defp interactive?() do
    case :io.getopts(:standard_io) do
      opts when is_list(opts) ->
        Keyword.get(opts, :terminal) == true or Keyword.get(opts, :echo) == true or
          is_function(Keyword.get(opts, :expand_fun))

      _ ->
        false
    end
  end

  ## Requests and options

  defp normalize(requests) when is_list(requests) and requests != [] do
    Enum.reduce_while(requests, {:ok, []}, fn r, {:ok, acc} ->
      case normalize_one(r) do
        {:ok, one} -> {:cont, {:ok, acc ++ [one]}}
        _ -> {:halt, {:error, {:bad_request, requests}}}
      end
    end)
  end

  defp normalize(request) do
    with {:ok, one} <- normalize_one(request), do: {:ok, [one]}
  end

  defp normalize_one({app, req} = r) when is_binary(req) do
    if app_request(app) == :ok and requirement?(req),
      do: {:ok, {app, req}},
      else: {:error, {:bad_request, r}}
  end

  defp normalize_one(app) do
    with :ok <- app_request(app), do: {:ok, {app, nil}}
  end

  defp app_request(app) when is_atom(app) and app not in [nil, true, false], do: :ok
  defp app_request(other), do: {:error, {:bad_request, other}}

  defp requirement?(req),
    do: match?({:ok, _}, Version.parse(req)) or match?({:ok, _}, Version.parse_requirement(req))

  defp enabled() do
    if Keyword.get(device_config(), :enabled) == false, do: {:error, :disabled}, else: :ok
  end

  defp device_config(), do: Source.device_config()

  # A network source learns which apps a device asks for, so a call may
  # not name one: a pasted snippet with a lookalike host would leak them.
  # It comes from the firmware's config or is the official API. A call
  # names only a file:// bundle, which reads the local disk. Under
  # :test_seams (this library's own suite) a per-call network source is a
  # seam like :root, for the local fixture server.
  # Content origins (mirrors, CDNs) learn the same, so they are the
  # firmware's config alone, with no seam: a bundle's empty list is set
  # by Source, never by the caller.
  defp config_only(opts) do
    case {Keyword.fetch(opts, :source), Keyword.fetch(opts, :content)} do
      {_, {:ok, content}} -> {:error, {:content_not_allowed, content}}
      {{:ok, "file://" <> _}, _} -> :ok
      {{:ok, source}, _} -> source_seam(source)
      _ -> :ok
    end
  end

  defp source_seam(source) do
    if :source in seams([:source]),
      do: :ok,
      else: {:error, {:source_not_allowed, source}}
  end

  # The open ones of `keys`, seam option keys: all of them while
  # `:test_seams` is set, none otherwise. The client re-review's R10: the
  # application env is read only when this library is built in its own
  # test env (as R8's relocation_prefix). Built as a dependency, as every
  # firmware and project builds it, none is ever open.
  if Mix.env() == :test do
    defp seams(keys),
      do: if(Application.get_env(:precompiled, :test_seams) == true, do: keys, else: [])
  else
    defp seams(_keys), do: []
  end

  defp install_keys(), do: @install_keys ++ seams(@seam_keys)
  defp uninstall_keys(), do: @uninstall_keys ++ seams([:lock_retries])

  # Only the keys `known` documents: a misspelt one (dry_rn: true) is
  # refused rather than ignored, and :allow and :enabled are the
  # firmware's config alone.
  defp normalize_opts(opts, known) when is_list(opts) do
    with true <- Keyword.keyword?(opts) || {:error, {:bad_option, opts}},
         nil <- Enum.find(Keyword.keys(opts), &(&1 not in known)) do
      merged =
        @defaults
        |> Keyword.merge(dir: Source.default_dir())
        |> Keyword.merge(device_config())
        |> Keyword.merge(opts)

      with :ok <- valid_opts(merged), do: {:ok, merged}
    else
      key when is_atom(key) -> {:error, {:bad_option, key}}
      error -> error
    end
  end

  defp normalize_opts(other, _known), do: {:error, {:bad_option, other}}

  # list/1 and clean/1 take only @common_keys (and the :lock_retries
  # default or seam), but accept the same opts list as install/2 or
  # uninstall/2 without refusing it: a true unknown key (a typo) is still
  # refused, everything else is just unused.
  defp common_opts(opts) do
    with {:ok, opts} <- normalize_opts(opts, install_keys() ++ uninstall_keys()) do
      {:ok, Keyword.take(opts, [:lock_retries | @common_keys])}
    end
  end

  @required [
    :dir,
    :start,
    :closure,
    :dry_run,
    :quiet,
    :max_closure,
    :max_bytes,
    :max_document_bytes,
    :lock_retries
  ]
  @optional [
    :replace_existing_code,
    :report,
    :clock_synchronized?,
    :allow,
    :env,
    :lib_roots,
    :fetch_retry_waits_ms,
    :before_put,
    :stage
  ]

  defp valid_opts(opts) do
    bad =
      Enum.find(@required, &(not ok?(&1, opts[&1]))) ||
        Enum.find(@optional, &(Keyword.has_key?(opts, &1) and not ok?(&1, opts[&1])))

    if bad, do: {:error, {:bad_option, bad}}, else: :ok
  end

  defp ok?(key, v) when key in [:start, :closure, :dry_run, :quiet], do: is_boolean(v)

  defp ok?(:replace_existing_code, v), do: v in Replace.modes()

  defp ok?(:dir, v), do: is_binary(v)
  defp ok?(:max_closure, v), do: is_integer(v) and v > 0

  defp ok?(key, v) when key in [:max_bytes, :max_document_bytes, :lock_retries],
    do: is_integer(v) and v >= 0

  defp ok?(:report, v), do: is_binary(v)
  defp ok?(key, v) when key in [:clock_synchronized?, :before_put], do: is_function(v, 0)
  defp ok?(:stage, v), do: is_function(v, 5)
  defp ok?(:allow, v), do: is_nil(v) or (is_list(v) and Enum.all?(v, &is_atom/1))
  defp ok?(:env, v), do: is_struct(v, Env)
  defp ok?(:lib_roots, v), do: is_list(v) and Enum.all?(v, &is_binary/1)

  defp ok?(:fetch_retry_waits_ms, v),
    do: is_list(v) and Enum.all?(v, &(is_integer(&1) and &1 >= 0))

  ## The checks before the lock

  defp network_apps(%{bundle: true}), do: :ok
  defp network_apps(_config), do: missing_app(@network_apps)

  @doc false
  # The first of `apps` this release does not ship.
  @spec missing_app([atom()]) :: :ok | {:error, {:missing_app, atom()}}
  def missing_app(apps) do
    case Enum.find(apps, &match?({:error, _}, :code.lib_dir(&1))) do
      nil -> :ok
      app -> {:error, {:missing_app, app}}
    end
  end

  # No call waits for NTP: right after boot NervesTime's saved or estimated
  # time is usually close enough, and the batch's own time checks (expiry,
  # a future issue time, staleness, a clock before this library's build)
  # decide. Only when one of them refuses an online batch and NTP has not
  # answered yet is the clock named as the likely cause. A bundle is never
  # gated on NTP: a device reading one is usually offline, and NervesTime
  # reports unsynchronized without a network.
  defp clock_refusal({:error, {:batch, why}} = error, %{bundle: true}, _opts)
       when is_binary(why),
       do: error

  defp clock_refusal({:error, {:batch, why}} = error, _config, opts) when is_binary(why) do
    synchronized? = Keyword.get(opts, :clock_synchronized?, &nerves_time_synced?/0)

    if Trust.clock_refusal?(why) and synchronized?.() != true do
      say(
        opts,
        "precompiled: the batch looks expired or not yet valid, and the clock is " <>
          "not NTP-synchronized yet; wait for NTP, then retry"
      )

      {:error, {:clock_unsynchronized, DateTime.utc_now()}}
    else
      error
    end
  end

  defp clock_refusal(result, _config, _opts), do: result

  # NervesTime is not a dependency of this library: called through apply/3
  # only when it is loaded. Without it the clock is taken as set.
  defp nerves_time_synced?() do
    if Code.ensure_loaded?(NervesTime),
      do: apply(NervesTime, :synchronized?, []) == true,
      else: true
  rescue
    # Catches everything: a NervesTime that raises or exits counts as not
    # synchronized, an error the caller can report, never a crash.
    _ -> false
  catch
    _, _ -> false
  end

  ## Install, under the store's lock

  defp locked_install(requests, config, opts) do
    # The run's network deadline counts from here, not from before a wait
    # for the lock.
    config = config |> Map.delete(:deadline_at) |> Check.with_deadline()

    with :ok <- Store.ensure_root(config.dir) do
      if not opts[:dry_run], do: Store.sweep(config.dir)
      env = Keyword.get_lazy(opts, :env, &Env.load/0)
      say(opts, Output.env_line(env))
      memo = :ets.new(__MODULE__, [:set, :private])
      config = with_store_cache(config, opts)

      try do
        plan_and_install(requests, env, config, opts, memo)
      after
        # Every staging dir this call made: a committed one was renamed
        # away, anything left is removed, whatever ended the call.
        for {{:staging, path}, _} <- :ets.tab2list(memo), do: File.rm_rf(path)
        :ets.delete(memo)
        # The documents this call fetched, written only now, after the
        # install: they never take room this call's staging needed.
        Documents.flush(config.documents)
      end
    end
  end

  # A network install keeps the documents it fetches by sha256 (the
  # manifests and the systems table) in the store's document cache, and
  # reads them from there on the next call; a dry run only reads it. It
  # counts what it fetches and what the store gives it instead
  # (Device.Transfer). A bundle is on local storage already: its calls
  # leave the cache alone and count nothing.
  defp with_store_cache(%{bundle: true} = config, _opts), do: config

  defp with_store_cache(config, opts) do
    dir = Store.documents_dir(config.dir)

    %{
      config
      | documents: Documents.open(dir, opts[:max_document_bytes], not opts[:dry_run]),
        transfer: Transfer.new()
    }
  end

  defp plan_and_install(requests, env, config, opts, memo) do
    entries = Store.list(config.dir)
    active = active(entries)
    mode = opts[:replace_existing_code]

    record = fn facts ->
      {ok?, facts} = Map.pop(facts, :ok?, false)

      facts =
        Map.merge(facts, %{
          env: env,
          transfer: Transfer.totals(config.transfer),
          replacements: replacements(memo, requests, ok?)
        })

      record(config.dir, opts, facts)
    end

    with {:ok, selection} <- select(requests, env, active, mode, opts),
         :ok <-
           not_present(selection.requests, env, active, selection.replace) |> refused_early(opts) do
      for app <- selection.kept, vsn = env.present[app].vsn do
        selected(memo, app, vsn, mode, :keep)
        say(opts, keep_line("#{app} #{vsn}"))
      end

      for {app, fw} <- selection.replace, do: selected(memo, app, fw.vsn, mode, :replace)

      if selection.requests == [] do
        all_kept(selection, env, config, opts, record, memo)
      else
        asked(selection, env, config, entries, active, memo, opts, record)
      end
    end
  end

  # Every request a firmware app with nothing to gain: the source is not asked.
  defp all_kept(selection, env, config, opts, record, memo) do
    if opts[:dry_run] do
      present = for app <- selection.kept, do: {app, env.present[app].vsn}
      plan = %Precompiled.Plan{present: present, transfer: Transfer.totals(config.transfer)}
      dry_run(plan, env, opts, memo)
    else
      record.(%{lines: [], ok?: true})
      {:ok, []}
    end
  end

  defp asked(selection, env, config, entries, active, memo, opts, record) do
    requests = selection.requests

    result =
      with {:ok, batch} <-
             config
             |> Source.batch()
             |> clock_refusal(config, opts)
             |> refused(requests, record) do
        config = Source.with_batch(config, batch)
        ctx = ctx(env, config, batch, entries, active, memo, opts, selection.replace)
        listed = listed(batch)
        record = fn facts -> record.(Map.update(facts, :listed, listed, &(listed ++ &1))) end

        state = %{
          env: env,
          config: config,
          batch: batch,
          active: active,
          opts: opts,
          memo: memo,
          lib_roots: ctx.lib_roots,
          replace: selection.replace,
          kept: selection.kept
        }

        planned(requests, ctx, state, record)
      end

    # What the call fetched and what the store gave it instead, once the
    # source was asked, whatever it answered; a bundle counts nothing.
    if config.transfer, do: say(opts, Output.transfer(Transfer.totals(config.transfer)))
    result
  end

  defp select(requests, env, active, mode, opts) do
    case Replace.select(requests, env, active, mode, self()) do
      {:ok, selection} -> {:ok, selection}
      error -> refused_early(error, opts)
    end
  end

  # Each selected app's verdict, for the report document, in the run's table.
  defp selected(memo, app, vsn, mode, verdict) do
    r = %{app: app, version: vsn, mode: mode, verdict: verdict, classes: %{}}
    :ets.insert(memo, {{:replacement, app}, r})
  end

  # A replace verdict of a call that failed did not replace: restored, or never swapped.
  defp replacements(memo, requests, ok?) do
    for {app, _req} <- requests, [{_, r}] <- [:ets.lookup(memo, {:replacement, app})] do
      if not ok? and r.verdict == :replace, do: %{r | verdict: :failed}, else: r
    end
  end

  defp selected(memo),
    do: for({_, r} <- :ets.match_object(memo, {{:replacement, :_}, :_}), do: r) |> Enum.sort()

  # The decision once the classes are known: :keep, :replace or :refused.
  defp decided(memo, app, verdict, classes) do
    case :ets.lookup(memo, {:replacement, app}) do
      [{key, r}] -> :ets.insert(memo, {key, %{r | verdict: verdict, classes: counts(classes)}})
      [] -> true
    end
  end

  defp counts(classes) do
    for {class, n} <- classes |> Map.values() |> Enum.frequencies(),
        into: %{},
        do: {Atom.to_string(class), n}
  end

  defp keep_line(name_vsn),
    do: Output.line(name_vsn, "KEEP", "firmware copy already has what the build has")

  # A firmware module the build's .app does not list: a selective mode
  # refuses before anything is downloaded.
  defp listed_ok(plan, state) do
    Enum.find_value(plan.installs, :ok, fn
      %{role: :replacement, app: app, build: build} ->
        names =
          for %{"path" => path} <- build["ebin"] || [],
              is_binary(path) and String.ends_with?(path, ".beam"),
              do: Path.basename(path, ".beam")

        case Replace.listed(state.opts[:replace_existing_code], app, state.replace[app], names) do
          :ok ->
            nil

          error ->
            decided(state.memo, app, :refused, %{})
            error
        end

      _install ->
        nil
    end)
  end

  defp planned(requests, ctx, %{config: config, batch: batch, opts: opts} = state, record) do
    plan_opts = [
      manifest: Source.manifest_fun(config, batch),
      closure: opts[:closure],
      max_closure: opts[:max_closure],
      allow: Keyword.get(device_config(), :allow)
    ]

    with {:ok, plan} <- Plan.build_coded(requests, ctx, plan_opts),
         :ok <- listed_ok(plan, state) do
      for i <- plan.installs, do: say(opts, plan_line(i))
      for w <- plan.warnings, do: say(opts, Output.line("", "WARN", w))
      for {app, dep} <- plan.skipped, do: say(opts, Output.skipped_optional(app, dep))

      if opts[:dry_run] do
        kept = for app <- state.kept, do: {app, state.env.present[app].vsn}
        plan = %{plan | present: plan.present ++ kept, transfer: Transfer.totals(config.transfer)}
        dry_run(plan, state.env, opts, state.memo)
      else
        plan |> apply_plan(state) |> applied(plan, ctx.systems, record, state.memo)
      end
    else
      {:error, {:no_build, name, reason, version}} ->
        record.(%{lines: Outcome.missed(name, reason, version), systems: ctx.systems})
        {:error, {:no_build, name, reason.text}}

      {:error, _} = error ->
        record.(%{lines: [], systems: ctx.systems})
        error
    end
  end

  # A call refused before it took the lock: the store's record says no
  # install ran, so report/1 never sends an older install's outcome. The
  # store is the call's :dir when it names one, else the firmware's.
  defp refused_early(:ok, _opts), do: :ok

  defp refused_early(error, opts) do
    dry_run? = is_list(opts) and Keyword.keyword?(opts) and opts[:dry_run] == true
    if not dry_run?, do: Outcome.record_refusal(refusal_dir(opts))
    error
  end

  defp refusal_dir(opts) do
    with true <- is_list(opts) and Keyword.keyword?(opts),
         dir when is_binary(dir) <- opts[:dir] do
      dir
    else
      _ -> Keyword.get(device_config(), :dir, Source.default_dir())
    end
  end

  # What the install found, for report/1: every call but a dry run.
  defp record(dir, opts, facts) do
    if not opts[:dry_run], do: Outcome.record(dir, facts)
    :ok
  end

  defp refused({:error, {:batch, why}} = error, requests, record) when is_binary(why) do
    record.(%{lines: Outcome.refused(requests, why)})
    error
  end

  defp refused({:error, {:clock_unsynchronized, _}} = error, requests, record) do
    record.(%{lines: Outcome.refused(requests, "batch refused: clock not synchronized")})
    error
  end

  defp refused(result, _requests, _record), do: result

  # A kept or refused replacement has no line: its verdict is in replacements.
  defp applied({:error, why} = result, plan, systems, record, memo) do
    if replace_refused?(why),
      do: record.(%{lines: [], systems: systems}),
      else: applied_lines(result, plan, systems, record, memo)

    result
  end

  defp applied(result, plan, systems, record, memo),
    do: applied_lines(result, plan, systems, record, memo)

  # Refused before its swap changed anything, so no build was at fault.
  defp replace_refused?({:code_differs, _app, _mod}), do: true
  defp replace_refused?({:in_use, _mod, _pids}), do: true
  defp replace_refused?({:replace_failed, _app, {:no_firmware_file, _mod}}), do: true
  defp replace_refused?({:replace_failed, _app, {:kept_load_failed, _mod, _why}}), do: true
  defp replace_refused?(_why), do: false

  defp applied_lines(result, plan, systems, record, memo) do
    installs =
      Enum.reject(plan.installs, fn i ->
        match?(
          [{_, %{verdict: v}}] when v in [:keep, :refused],
          :ets.lookup(memo, {:replacement, i.app})
        )
      end)

    {lines, lock} = Outcome.applied(installs, result)
    targets = for i <- plan.installs, is_binary(i.target), uniq: true, do: i.target

    # The planned builds' own dependencies are names the source lists too.
    deps =
      for %{build: %{"build" => %{"deps" => deps}}} <- plan.installs,
          is_map(deps),
          name <- Map.keys(deps),
          do: name

    record.(%{
      lines: lines,
      lock: lock,
      systems: systems,
      targets: targets,
      listed: deps,
      ok?: match?({:ok, _}, result)
    })

    result
  end

  # Every package name the verified batch (or offline document) lists.
  defp listed(batch) do
    case Map.get(batch, :manifests) do
      names when is_map(names) -> for name <- Map.keys(names), is_binary(name), do: name
      _ -> []
    end
  end

  # A requested app the device has, and that this library did not load,
  # is refused before anything is fetched.
  defp not_present(requests, env, active, replace) do
    Enum.find_value(requests, :ok, fn {app, _req} ->
      case {active[app], env.present[app]} do
        {nil, %{vsn: vsn}} ->
          if not Map.has_key?(replace, app), do: {:error, {:already_present, app, vsn}}

        _ ->
          nil
      end
    end)
  end

  defp ctx(env, config, batch, entries, active, memo, opts, replace) do
    %{
      replace: MapSet.new(Map.keys(replace)),
      env: env,
      app_spec:
        Source.app_spec_fun(config,
          memo: memo,
          budget: 4 * opts[:max_closure],
          entries: entries
        ),
      installed: Map.new(entries, &{&1.app, &1.provenance["files_sha256"]}),
      active: active,
      config: &CompileEnv.lookup/2,
      pin: nil,
      systems: if(Check.nerves_system?(env.system), do: Check.systems_table(config, batch)),
      otp_floors: Precompiled.OtpFloor.floors(Map.get(batch, :otp_compiler_floors)),
      lib_roots: Keyword.get_lazy(opts, :lib_roots, &Libs.default_roots/0)
    }
  end

  # Store entries loaded in this VM from that entry: app => version.
  defp active(entries), do: Map.new(for e <- entries, loaded?(e), do: {e.app, e.version})

  defp loaded?(entry) do
    List.keymember?(Application.loaded_applications(), entry.app, 0) and
      :code.lib_dir(entry.app) == String.to_charlist(entry.path)
  end

  defp too_big_said({:error, {:too_big, needed, free}} = error, checked, state) do
    misses = for {install, :miss} <- checked, do: install
    largest = Enum.max_by(misses, & &1.bytes, fn -> nil end)
    limit = state.opts[:max_bytes]
    say(state.opts, Output.too_big(needed, free, limit, state.config.dir, largest))
    error
  end

  defp too_big_said(result, _checked, _state), do: result

  ## Dry run

  defp dry_run(plan, env, opts, memo) do
    case opts[:report] do
      nil -> {:ok, plan}
      path -> with :ok <- write_report(path, plan, env, memo), do: {:ok, plan}
    end
  end

  defp write_report(path, plan, env, memo) do
    report = %{
      "format" => 1,
      "env" => %{
        "system" => system_json(env.system),
        "platform" => env.platform || :null,
        "arch" => env.arch || :null,
        "otp" => env.otp,
        "otp_full" => env.otp_full || :null,
        "compiler" => env.compiler || :null,
        "elixir" => env.elixir,
        "cpu" => env.cpu,
        "present" => Map.new(env.present, fn {app, info} -> {Atom.to_string(app), info.vsn} end)
      },
      "plan" => %{
        "installs" => Enum.map(plan.installs, &install_json/1),
        "present" => Enum.map(plan.present, fn {app, vsn} -> [Atom.to_string(app), vsn] end),
        "warnings" => plan.warnings,
        "bytes" => plan.bytes,
        "replacements" => Enum.map(selected(memo), &selected_json/1)
      }
    }

    case File.write(path, :json.encode(report)) do
      :ok -> :ok
      {:error, why} -> {:error, {:report, path, why}}
    end
  end

  # Each selected app's verdict before download: replace or keep.
  defp selected_json(r) do
    %{
      "app" => Atom.to_string(r.app),
      "version" => r.version,
      "mode" => Atom.to_string(r.mode),
      "verdict" => Atom.to_string(r.verdict)
    }
  end

  defp system_json({name, vsn}), do: %{"name" => name, "version" => vsn}
  defp system_json(nil), do: :null

  defp install_json(i) do
    json = %{
      "app" => Atom.to_string(i.app),
      "version" => i.version,
      "target" => i.target,
      "role" => Atom.to_string(i.role),
      "bytes" => i.bytes,
      "manifest_sha256" => i.manifest.sha
    }

    # The verdict before download; the classes need the build's beams.
    if i.role == :replacement, do: Map.put(json, "verdict", "replace"), else: json
  end

  ## Stage, verify, commit, activate

  defp apply_plan(%{installs: []}, _state), do: {:ok, []}

  defp apply_plan(plan, state) do
    t0 = System.monotonic_time(:millisecond)
    %{config: config, opts: opts} = state
    checked = check_cache(plan.installs, config.dir)
    plan_bytes = Enum.sum(for {install, :miss} <- checked, do: install.bytes)

    for {install, {:hit, _path}} <- checked,
        do: Transfer.add(config.transfer, :files, :reused, install.bytes)

    keep = for {install, {:hit, _path}} <- checked, do: install.app

    with {:ok, victims} <-
           config.dir
           |> Store.room(plan_bytes, opts[:max_bytes], state.active, keep)
           |> too_big_said(checked, state),
         :ok <- noexec(plan.installs, state),
         # Room first: on a nearly full /data a stale cache must go before
         # the download, or staging hits ENOSPC. Only unloaded, unused
         # entries are victims, so this never touches what runs.
         :ok <- Store.evict(config.dir, victims),
         {:ok, placed} <- place_all(checked, state),
         {:ok, decided} <- verify_placed(placed, state),
         {:ok, committed} <- commit_all(placed, state),
         {:ok, installed} <- activate_all(committed, decided, state) do
      for i <- installed, do: Store.touch(config.dir, i.app, i.version)
      ms = System.monotonic_time(:millisecond) - t0
      say(opts, summary_line(installed, ms))
      {:ok, installed}
    end
  end

  # Only a miss downloaded anything: the summary counts those bytes, and
  # names how many of the rest came from the cache instead.
  defp summary_line(installed, ms) do
    {hits, misses} = Enum.split_with(installed, & &1.from_cache?)
    miss_bytes = Enum.sum(for i <- misses, do: i.bytes)
    line = Output.summary(length(installed), miss_bytes, ms)
    if hits == [], do: line, else: "#{line} (#{length(hits)} from cache)"
  end

  # Whether each planned install already has an exact, verified copy on
  # disk. Checked once, before room is computed, so a hit never counts
  # toward the bytes a miss needs and is never itself a candidate for
  # eviction (`keep`, below).
  defp check_cache(installs, dir) do
    for i <- installs, do: {i, Store.cached(dir, i.app, i.version, i.build)}
  end

  defp noexec(installs, state) do
    if Enum.any?(installs, &native?/1) do
      case Store.noexec(state.config.dir, state.env.mounts) do
        nil -> :ok
        mount -> {:error, {:noexec, mount}}
      end
    else
      :ok
    end
  end

  defp native?(install) do
    # A malformed entry is not native here; staging refuses it later as a
    # fetch error ("unsafe path or mode").
    Enum.any?(install.build["priv"] || [], fn f ->
      name = if is_map(f) and is_binary(f["path"]), do: Path.basename(f["path"]), else: ""

      String.ends_with?(name, ".so") or String.contains?(name, ".so.") or
        (is_map(f) and is_integer(f["mode"]) and Bitwise.band(f["mode"], 0o111) != 0)
    end)
  end

  # {:cached, path} for a hit (nothing downloaded), {:staged, path} for a
  # miss staged under .staging. Either way `path` has a readable `ebin`
  # (and `priv`) to run the checks below against.
  defp place_all(checked, state) do
    Enum.reduce_while(checked, {:ok, []}, fn
      {install, {:hit, path}}, {:ok, acc} ->
        {:cont, {:ok, acc ++ [{install, {:cached, path}}]}}

      {install, :miss}, {:ok, acc} ->
        case stage_with_room(install, state) do
          {:ok, staging} -> {:cont, {:ok, acc ++ [{install, {:staged, staging}}]}}
          error -> {:halt, error}
        end
    end)
  end

  # The document cache counts apart from max_bytes, so on a small /data the
  # documents kept by earlier calls can take the room a staging needs: on a
  # full disk the call empties the cache, keeps no documents itself, and
  # stages once more. With nothing to free the error stands at once.
  defp stage_with_room(install, %{config: config} = state) do
    case stage(install, state) do
      {:error, {:enospc, _}} = full ->
        case Documents.free(config.documents, Store.documents_dir(config.dir)) do
          0 ->
            full

          freed ->
            say(state.opts, Output.freed_documents(freed))
            stage(install, state)
        end

      other ->
        other
    end
  end

  # A failed staging is removed at once: on a full disk its partial files
  # hold the room a second try needs.
  defp stage(install, %{config: config, memo: memo, opts: opts}) do
    staging = Store.staging(config.dir, install.app, install.version)
    :ets.insert(memo, {{:staging, staging}, true})
    name = Atom.to_string(install.app)
    verify_app = &verify_app(&1, name, install.version)
    stage_verified = Keyword.get(opts, :stage, &Fetch.stage_verified/5)

    case stage_verified.(config, install.app, install.build, staging, verify_app: verify_app) do
      {:ok, _stats} ->
        {:ok, staging}

      {:fail, why} ->
        File.rm_rf(staging)
        {:error, stage_reason(name, why, staging)}
    end
  rescue
    e in File.Error -> {:error, stage_reason(Atom.to_string(install.app), e, config.dir)}
  end

  @doc false
  # A full disk while staging is {:enospc, path}, as on commit; anything
  # else is the fetch failure it was.
  @spec stage_reason(String.t(), String.t() | Exception.t(), Path.t()) :: term()
  def stage_reason(_name, %File.Error{reason: :enospc}, path), do: {:enospc, path}
  def stage_reason(name, %File.Error{} = e, _path), do: {:fetch, name, Exception.message(e)}

  def stage_reason(name, why, path) when is_binary(why) do
    if String.contains?(why, "no space left on device"),
      do: {:enospc, path},
      else: {:fetch, name, why}
  end

  # The staged .app must be the planned app at the planned version.
  defp verify_app(path, name, version) do
    with {:ok, bytes} <- File.read(path),
         {:ok, props} <- Source.parse_app(bytes, name),
         true <- to_string(props[:vsn]) == version do
      :ok
    else
      {:fail, _} = fail -> fail
      _ -> {:fail, "staged .app is not #{name} #{version}"}
    end
  end

  # Also decides each replacement from its verified beams: app =>
  # {:replace, classes, firmware_only} or :keep. A kept build still
  # commits, as cache.
  defp verify_placed(placed, state) do
    Enum.reduce_while(placed, {:ok, %{}}, fn {install, {_kind, path}}, {:ok, decided} ->
      with :ok <- elf(install, path, state.env.cpu),
           :ok <- libs(install, state),
           :ok <- conflicts(install, path, state),
           {:ok, decided} <- decide(install, path, state, decided) do
        {:cont, {:ok, decided}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp conflicts(install, staging, state) do
    ebin = Path.join(staging, "ebin")

    result =
      if install.role == :replacement,
        do: Loader.replace_conflicts(install.app, ebin, state.replace[install.app].modules),
        else: Loader.conflicts(install.app, install.version, ebin)

    case result do
      :ok -> :ok
      {:error, why} -> {:error, reason(why)}
    end
  end

  defp decide(%{role: :replacement, app: app} = install, path, state, decided) do
    fw = state.replace[app]

    with {:ok, beams} <- build_beams(install, path) do
      classes = Replace.classify(fw, beams)

      case Replace.verdict(state.opts[:replace_existing_code], app, classes, fw, beams) do
        :replace ->
          decided(state.memo, app, :replace, classes)
          fw_only = for {mod, :differs} <- classes, not List.keymember?(beams, mod, 0), do: mod
          {:ok, Map.put(decided, app, {:replace, classes, Enum.sort(fw_only)})}

        :keep ->
          decided(state.memo, app, :keep, classes)
          say(state.opts, keep_line(name_vsn(install)))
          {:ok, Map.put(decided, app, :keep)}

        {:error, _} = error ->
          decided(state.memo, app, :refused, classes)
          error
      end
    end
  end

  defp decide(_install, _path, _state, decided), do: {:ok, decided}

  # The build's beams, in its .app's order, each checked against the build.
  defp build_beams(install, path) do
    name = Atom.to_string(install.app)

    with {:ok, bytes} <- verified(install, path, "ebin/#{name}.app"),
         {:ok, props} <- parsed_app(bytes, name) do
      Enum.reduce_while(props[:modules] || [], {:ok, []}, fn mod, {:ok, acc} ->
        case verified(install, path, "ebin/#{mod}.beam") do
          {:ok, bin} -> {:cont, {:ok, acc ++ [{mod, bin}]}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp parsed_app(bytes, name) do
    case Source.parse_app(bytes, name) do
      {:ok, props} -> {:ok, props}
      _ -> {:error, {:fetch, name, "unreadable ebin/#{name}.app"}}
    end
  end

  # A file of the build, read once and checked against its sha256 and size.
  defp verified(install, path, rel) do
    entry = Enum.find(install.build["ebin"] || [], &(&1["path"] == rel))

    with %{"sha256" => sha, "size" => size} <- entry,
         {:ok, bytes} <- File.read(Path.join(path, rel)),
         true <- byte_size(bytes) == size and sha256(bytes) == sha do
      {:ok, bytes}
    else
      _ -> {:error, {:fetch, Atom.to_string(install.app), "sha256 mismatch (#{rel})"}}
    end
  end

  defp elf(install, staging, cpu) do
    Enum.find_value(install.build["priv"] || [], :ok, fn %{"path" => path} ->
      case Elf.check(path, head(Path.join(staging, path)), cpu) do
        :ok -> nil
        {:fail, why} -> {:error, {:elf, why}}
      end
    end)
  end

  # A native build's needed libraries, against the device's own: every
  # native build, the exact release included, before the rename. The needs
  # come from the signed manifest; an exact-release build without `elf`
  # predates them and is not checked (one for another release never gets
  # here: Match misses it). Reads are memoised in the run's table.
  defp libs(install, state) do
    case install.build["build"] do
      %{"native" => true, "elf" => elf} when not is_nil(elf) ->
        needs = if is_map(elf), do: elf["needs"] || %{}, else: :malformed

        case Libs.check(needs, state.lib_roots, memo: state.memo) do
          :ok -> :ok
          {:miss, reason} -> {:error, {:libs, install.app, reason}}
        end

      _ ->
        :ok
    end
  end

  defp head(path) do
    case File.open(path, [:read, :binary, :raw], &IO.binread(&1, 64)) do
      {:ok, bytes} when is_binary(bytes) -> bytes
      _ -> ""
    end
  end

  # A cached hit is already the store's own entry; only a staged (just
  # downloaded) install still needs committing.
  defp commit_all(placed, state) do
    Enum.reduce_while(placed, {:ok, []}, fn
      {install, {:cached, path}}, {:ok, acc} ->
        {:cont, {:ok, acc ++ [{install, path, true}]}}

      {install, {:staged, staging}}, {:ok, acc} ->
        prov = provenance(install, state.batch)

        case Store.commit(
               staging,
               state.config.dir,
               install.app,
               install.version,
               prov,
               state.active
             ) do
          {:ok, path} -> {:cont, {:ok, acc ++ [{install, path, false}]}}
          error -> {:halt, error}
        end
    end)
  end

  # An offline document's sequence is its own counter, never a batch's:
  # the provenance says which vouched for the build.
  defp provenance(install, batch) do
    base = %{
      "files_sha256" => Match.files_hash(install.build),
      "files" => (install.build["ebin"] || []) ++ (install.build["priv"] || []),
      "manifest_sha256" => install.manifest.sha,
      "manifest_path" => install.manifest.path,
      "target" => install.target,
      "role" => Atom.to_string(install.role)
    }

    if batch[:offline],
      do: Map.merge(base, %{"trust" => "offline", "offline_sequence" => batch.sequence}),
      else: Map.merge(base, %{"trust" => "batch", "batch_sequence" => batch.sequence})
  end

  # Each app goes on the rollback list before its activation starts, so a
  # half-done one is torn down with the rest (a deactivate with nothing
  # recorded does nothing). A rolled-back hit is only unloaded: its store
  # entry, verified before this call, is left as it was.
  # A kept replacement is not activated.
  defp activate_all(committed, decided, state) do
    result =
      committed
      |> Enum.reject(fn {install, _path, _cached?} -> decided[install.app] == :keep end)
      |> Enum.reduce_while({:ok, [], []}, fn {install, path, from_cache?}, {:ok, done, out} ->
        done = done ++ [{install.app, path}]

        case guarded(fn -> activate(install, path, from_cache?, decided, state) end) do
          {:ok, item} -> {:cont, {:ok, done, out ++ [item]}}
          {:error, why} -> {:halt, {:error, done, reason(why)}}
        end
      end)

    case result do
      {:ok, _done, installed} ->
        {:ok, installed}

      {:error, done, why} ->
        rolled_back(done, why, state.opts)
        {:error, why}
    end
  end

  # A replace whose own restore failed already tried it: not again.
  defp rolled_back(done, why, opts) do
    done =
      case why do
        {:restore_failed, app, inner} ->
          say(opts, restore_failed_line(app, inner))
          List.keydelete(done, app, 0)

        _ ->
          done
      end

    with {:error, failed} <- Loader.rollback(done) do
      for {app, failure} <- failed do
        inner = with {:restore_failed, _, inner} <- failure, do: inner
        say(opts, restore_failed_line(app, inner))
      end
    end
  end

  defp restore_failed_line(app, why),
    do:
      "precompiled: #{app}: restore failed (#{inspect(why)}); reboot to restore the firmware code"

  defp guarded(fun) do
    fun.()
  rescue
    e -> {:error, {:internal, Exception.message(e)}}
  catch
    kind, why -> {:error, {:internal, Exception.format_banner(kind, why)}}
  end

  defp activate(%{role: :replacement} = install, path, from_cache?, decided, state) do
    files = (install.build["ebin"] || []) ++ (install.build["priv"] || [])
    {:replace, classes, fw_only} = decided[install.app]
    mode = state.opts[:replace_existing_code]

    with {:ok, app_items, all_items} <- app_compile_env(install, path),
         {:ok, done} <-
           Loader.replace(install.app, path,
             files: files,
             firmware: state.replace[install.app],
             mode: mode,
             classes: classes,
             deferred: install.deferred_env ++ app_items,
             config_fun: &CompileEnv.lookup/2,
             matched_env: Rules.recorded_env(install.build) ++ all_items
           ) do
      name_vsn = name_vsn(install)
      for w <- done.warnings, do: say(state.opts, Output.line(name_vsn, "WARN", w))
      say(state.opts, Output.line(name_vsn, "REPLACED", replaced_detail(mode, classes, fw_only)))

      for w <- consequences(done, mode, classes),
          do: say(state.opts, Output.line(name_vsn, "WARN", w))

      {:ok, installed_item(install, path, from_cache?, state)}
    else
      {:error, why} = error ->
        if replace_refused?(why), do: decided(state.memo, install.app, :refused, classes)
        error
    end
  end

  defp activate(install, path, from_cache?, _decided, state) do
    # The priv files too: the loader re-hashes each one (a NIF's .so) just
    # before anything loads.
    files = (install.build["ebin"] || []) ++ (install.build["priv"] || [])

    # matched_env: what a later mix_install/2's config: is compared with,
    # recorded in this VM once the activation succeeded.
    with {:ok, app_items, all_items} <- app_compile_env(install, path),
         {:ok, warnings} <-
           Loader.activate(
             install.app,
             path,
             install.deferred_env ++ app_items,
             &CompileEnv.lookup/2,
             files: files,
             start: state.opts[:start],
             matched_env: Rules.recorded_env(install.build) ++ all_items
           ) do
      for w <- warnings, do: say(state.opts, Output.line(name_vsn(install), "WARN", w))
      detail = if from_cache?, do: "#{path} (cached)", else: path
      say(state.opts, Output.line(name_vsn(install), "OK", detail))
      {:ok, installed_item(install, path, from_cache?, state)}
    end
  end

  defp installed_item(install, path, from_cache?, state) do
    %Precompiled.Installed{
      app: install.app,
      version: install.version,
      target: install.target,
      path: path,
      role: install.role,
      bytes: install.bytes,
      from_cache?: from_cache?,
      loaded?: true,
      batch_sequence: if(state.batch[:offline], do: nil, else: state.batch.sequence)
    }
  end

  # Spec 2.2: a firmware-only module (:yes) is dropped, and named.
  defp replaced_detail(mode, classes, []), do: "#{mode}: #{Replace.summary(classes)}"

  defp replaced_detail(mode, classes, fw_only),
    do:
      "#{replaced_detail(mode, classes, [])}; dropped #{Enum.map_join(fw_only, ", ", &inspect/1)}"

  # Spec 5: what a replace can break that the client cannot detect.
  defp consequences(done, mode, classes) do
    nif =
      if done.nif?,
        do: [
          "NIF: resources opened before the replace now raise ArgumentError; " <>
            "restart their holders (or drop the handles and garbage-collect)"
        ],
        else: []

    changed =
      if mode == :yes or Enum.any?(classes, &match?({_, :shaken}, &1)),
        do: ["code changed: funs of the old code held elsewhere may fail"],
        else: []

    dependents =
      if done.dependents != [],
        do: ["running dependents: #{Enum.join(done.dependents, ", ")}"],
        else: []

    nif ++ changed ++ dependents
  end

  # The compile_env the .app itself records, as the host checks it after
  # the download: read from bytes checked against the build, for the app
  # itself and for apps already loaded (the others were judged from the
  # manifest while planning), and all of it.
  defp app_compile_env(install, path) do
    name = Atom.to_string(install.app)
    rel = "ebin/#{name}.app"
    loaded = for {app, _, _} <- Application.loaded_applications(), do: Atom.to_string(app)

    with {:ok, bytes} <- verified(install, path, rel),
         {:ok, props} <- Source.parse_app(bytes, name) do
      all = Match.compile_env_items(props)
      {:ok, for(%{"app" => a} = i <- all, a == name or a in loaded, do: i), all}
    else
      _ -> {:error, {:fetch, name, "sha256 mismatch (#{rel})"}}
    end
  end

  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  @doc false
  # The loader's reasons, as the reasons the module documentation lists.
  @spec reason(term()) :: term()
  def reason({:app_load_failed, app, why}), do: {:start_failed, app, {:load, why}}
  def reason({:fetch, app, why}) when is_atom(app), do: {:fetch, Atom.to_string(app), why}

  def reason({:code_path, ebin, why}),
    do: {:internal, "code path #{ebin}: #{inspect(why)}"}

  def reason({:bad_option, :files}), do: {:internal, "no file list for the loader"}
  def reason({:replace_failed, app, why}), do: {:replace_failed, app, reason(why)}
  def reason(other), do: other

  ## Uninstall, under the store's lock

  defp locked_uninstall(app, dir, opts, seen) do
    entries = Store.list(dir)
    mine = Enum.filter(entries, &(&1.app == app))

    if mine == [] do
      {:error, {:not_installed, app}}
    else
      with :ok <- dependants(app, entries, dir, opts, seen),
           :ok <- deactivate(app, mine, opts) do
        remove(app, dir, opts)
      end
    end
  end

  # Other installs, loaded here, whose loaded .app (verified bytes, in
  # memory) needs `app`. A restore brings back the same version: none.
  defp dependants(app, entries, dir, opts, seen) do
    restore? = Loader.replacement(app) != nil

    users =
      for e <- entries,
          not restore?,
          e.app != app,
          loaded?(e),
          app in needed_apps(e.app),
          uniq: true,
          do: e.app

    cond do
      users == [] -> :ok
      opts[:cascade] != true -> {:error, {:in_use_by, Enum.sort(users)}}
      true -> cascade(users -- seen, dir, opts, seen ++ users)
    end
  end

  # Every app another loaded app's .app names, as the planner reads it:
  # applications, included and optional applications.
  defp needed_apps(app) do
    for key <- [:applications, :included_applications, :optional_applications],
        dep <- Application.spec(app, key) || [],
        do: dep
  end

  defp cascade(users, dir, opts, seen) do
    Enum.find_value(users, :ok, fn user ->
      case locked_uninstall(user, dir, opts, seen) do
        :ok -> nil
        error -> error
      end
    end)
  end

  # Every cached version is offered to the loader, which acts only on the
  # one it activated in this VM.
  defp deactivate(app, mine, opts) do
    Enum.find_value(mine, :ok, fn e ->
      case Loader.deactivate(app, e.path, opts[:force] == true) do
        :ok ->
          nil

        {:error, {:in_use, _mod, _pids}} = error ->
          say(opts, Output.line("#{app} #{e.version}", "NO", in_use_note(app)))
          error

        {:error, {:restore_failed, _app, why}} = error ->
          say(opts, restore_failed_line(app, why))
          error

        error ->
          error
      end
    end)
  end

  defp in_use_note(app) do
    if List.keymember?(Application.loaded_applications(), app, 0),
      do: "in use by other processes, unchanged; retry with force: true",
      else: "stopped, still in use; retry with force: true"
  end

  defp remove(app, dir, opts) do
    if opts[:remove] == true, do: Store.remove(dir, app), else: :ok
  end

  ## Lines

  defp installed(e) do
    prov = e.provenance

    %Precompiled.Installed{
      app: e.app,
      version: e.version,
      target: prov["target"],
      path: e.path,
      role: role(prov["role"]),
      bytes: e.bytes,
      from_cache?: false,
      loaded?: loaded?(e),
      batch_sequence: if(is_integer(prov["batch_sequence"]), do: prov["batch_sequence"])
    }
  end

  defp role("requested"), do: :requested
  defp role("dependency"), do: :dependency
  defp role("replacement"), do: :replacement
  defp role(_), do: nil

  defp list_line(i) do
    trust = if i.batch_sequence, do: "batch #{i.batch_sequence}", else: "offline"

    Output.line(
      "#{i.app} #{i.version}",
      "OK",
      "#{Output.kb(i.bytes)}, #{trust}, #{list_state(i)}"
    )
  end

  defp list_state(%{loaded?: false}), do: "cached"

  defp list_state(i) do
    case Loader.replacement(i.app) do
      %{mode: mode} -> "replaced (#{mode})"
      nil -> "loaded"
    end
  end

  defp plan_line(%{role: :replacement} = i),
    do:
      Output.line(
        name_vsn(i),
        "PLAN",
        "#{i.target}, #{Output.kb(i.bytes)}, replaces firmware copy"
      )

  defp plan_line(i),
    do: Output.line(name_vsn(i), "PLAN", "#{i.target}, #{Output.kb(i.bytes)}")

  defp name_vsn(i), do: "#{i.app} #{i.version}"

  # The call's options may be anything here: quiet when they, or the
  # :device config, say so.
  defp said({:error, reason} = error, opts) do
    quiet? =
      (is_list(opts) and Keyword.keyword?(opts) and opts[:quiet] == true) or
        Keyword.get(device_config(), :quiet) == true

    case reason do
      {:no_build, pkg, why} when is_binary(pkg) and is_binary(why) ->
        Output.put(Output.line(pkg, "NO", why), quiet?)

      # Already said where it happened, in words.
      {:clock_unsynchronized, _} ->
        :ok

      # The reboot line of a failed restore, too.
      {tag, _, _} when tag in [:too_big, :restore_failed] ->
        :ok

      _ ->
        Output.put("precompiled: " <> inspect(reason), quiet?)
    end

    error
  end

  defp said(result, _opts), do: result

  defp say(opts, line), do: Output.put(line, opts[:quiet] == true)
end
