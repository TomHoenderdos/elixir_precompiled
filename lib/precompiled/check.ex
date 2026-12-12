# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Check do
  @moduledoc false
  # The shared engine: every candidate becomes a HIT, MISS or FAIL line with
  # a reason; the same list lands in `<build_lib>/.precompiled/report.json`.

  alias Precompiled.{
    CompileEnv,
    Config,
    Env,
    Fetch,
    FileUtil,
    ForeignPriv,
    ForeignPrivFiles,
    HostNative,
    Match,
    Output,
    Reason,
    Status,
    Trust
  }

  alias Precompiled.Trust.SigningKeys

  @type line :: %{
          name: String.t(),
          version: String.t(),
          status: :hit | :miss | :fail,
          detail: String.t(),
          reason: {atom(), [String.t()]}
        }
  @type report :: %{
          hits: non_neg_integer(),
          misses: non_neg_integer(),
          fails: non_neg_integer(),
          bytes: non_neg_integer(),
          seconds: float(),
          lines: [line()]
        }

  # opts are test seams, read only when this library is built in its own
  # test env (seam/2); built as a dependency every run uses the defaults:
  # - `:config_fun`: how a compile_env key is looked up (default
  #   `CompileEnv.lookup/2`);
  # - `:toolchain`: `{elixir, otp}` in place of the running ones: it lets a
  #   test change the toolchain under an unchanged batch;
  # - `:otp_full` and `:compiler`: the full OTP release and the compiler
  #   application's version in place of this VM's (`OtpFloor.running/0`),
  #   which the compiler boundaries read;
  # - `:native_host`: the machine host-native builds are matched against
  #   (`HostNative.host/0`) in place of this one.
  @spec check(map(), Env.t(), keyword()) :: :nothing_to_do | {:ok, report()}
  def check(config, %Env{} = env, opts \\ []) do
    # 0.10.0: each dep's exact module list, kept for the run.
    memo = :ets.new(Precompiled.ProbeInputs, [:set, :public])

    try do
      run_with_memo(Map.put(config, :probe_memo, memo), env, opts)
    after
      :ets.delete(memo)
    end
  end

  defp run_with_memo(config, env, opts) do
    started = System.monotonic_time(:millisecond)
    env = %{env | relocate: relocate_slots(env)}
    {candidates, skipped} = candidates(env.candidates, env.lock, config.except, env.tooling)

    {excepted, installed} = installed(env, config.except)

    if candidates == [] and installed == [] and excepted == [] do
      debug("precompiled: no dependencies to check")
      :nothing_to_do
    else
      # Origins that fail to connect are not asked again this run.
      dead = Fetch.new_dead_origins()

      try do
        config =
          config
          |> with_home(env)
          |> with_deadline()
          |> with_toolchain(opts)
          |> with_native_host(env, opts)
          |> Map.put(:dead_origins, dead)

        run_check(config, env, opts, %{
          started: started,
          candidates: candidates,
          skipped: skipped,
          excepted: excepted,
          installed: installed
        })
      after
        :ets.delete(dead)
      end
    end
  end

  defp run_check(config, env, opts, %{
         started: started,
         candidates: candidates,
         skipped: skipped,
         excepted: excepted,
         installed: installed
       }) do
    # Temp files a killed run left behind; an hour back, so a run sharing
    # this home mid-write keeps its own.
    Fetch.sweep_tmp(config, System.os_time(:second) - 3600)
    debug_skipped(skipped)
    config_fun = config_view(seam(opts, :config_fun, fn -> &CompileEnv.lookup/2 end), env)

    # An excepted install is removed this run, so Mix compiles it: Phase B
    # places nothing into a kino that goes (0.8.0).
    removed = Enum.map(excepted, &Atom.to_string(&1.name))

    lines =
      except_lines(excepted, env) ++
        lines_for(candidates, installed, removed, config, env, config_fun)

    # Installs kept on a refused or missing batch are one warning, not a
    # FAIL line each: an offline warm build is a correct build. The
    # report still lists them.
    {kept, shown} = Enum.split_with(lines, &Map.get(&1, :kept, false))
    {noted, kept} = Enum.split_with(kept, &Map.get(&1, :note, false))
    Enum.each(shown, &print/1)
    print_kept(kept)
    Enum.each(noted, &print_note/1)
    ms = System.monotonic_time(:millisecond) - started
    report = summarize(lines, ms)
    # A warm build whose installs the batch still names has nothing to say.
    if shown != [], do: print_summary(summarize(shown, ms), length(shown))
    print_stripped(Enum.count(lines, &Map.get(&1, :stripped, false)))
    # Nothing to say also means nothing to record: keep the last report.
    if lines != [], do: write_report(env, config, report)
    {:ok, report}
  end

  @doc false
  # Off means compile from source: every build an earlier run installed
  # goes, so Mix compiles it in this same run. Only a dir that carries the
  # provenance file an install writes is removed, checked by lstat right
  # before (Precompiled.Status.remove/2), so a dep Mix built stays.
  # The build lib is walked, no dep is loaded: this runs for every project
  # that has the library and is not opted in. A dir that will not go is
  # one line naming it; Mix then compiles what is left over it.
  @spec remove_installed(Env.t() | Path.t()) :: non_neg_integer()
  def remove_installed(%Env{build_lib: build_lib}), do: remove_installed(build_lib)

  def remove_installed(build_lib) when is_binary(build_lib) do
    %{removed: removed, failed: failed} = Precompiled.Status.sweep(build_lib)

    for {dep, why} <- failed,
        do: Output.warning("precompiled: could not remove the installed #{dep}: #{why}")

    n = length(removed)

    if n > 0 do
      Output.warning(
        "precompiled: disabled; removed #{n} installed #{if n == 1, do: "build", else: "builds"}, " <>
          "Mix compiles #{if n == 1, do: "it", else: "them"} from source"
      )
    end

    n
  end

  def remove_installed(_), do: 0

  @doc false
  # The home must take writes (trust state, cache). One that cannot (none
  # at all, read-only, or a pre-seeded CI cache) moves to _build for this
  # run.
  @spec with_home(map(), Env.t()) :: map()
  def with_home(config, env) do
    case Config.run_home(config.home, env.build_lib) do
      {:ok, _} ->
        config

      {:fallback, fallback} ->
        Output.warning(
          "precompiled: cache dir #{inspect(config.home)} is not writable; using #{fallback}"
        )

        %{config | home: fallback}
    end
  end

  # The Elixir and OTP builds are matched against, and the full OTP release
  # the compiler floor reads (nil when unreadable); the `:toolchain` and
  # `:otp_full` seams stand in for the running ones.
  defp with_toolchain(config, opts) do
    config
    |> Map.put(
      :toolchain,
      seam(opts, :toolchain, fn ->
        {System.version(), to_string(:erlang.system_info(:otp_release))}
      end)
    )
    |> Map.put(:otp_full, seam(opts, :otp_full, &Precompiled.OtpFloor.running_otp/0))
    |> Map.put(:compiler, seam(opts, :compiler, &Precompiled.OtpFloor.running_compiler/0))
  end

  # A test seam's value, else `default`'s. The client re-review's R8: only
  # when this library is built in its own test env (as Relocate's
  # relocation_prefix).
  if Mix.env() == :test do
    defp seam(opts, key, default), do: Keyword.get_lazy(opts, key, default)
  else
    defp seam(_opts, _key, default), do: default.()
  end

  # The machine host-native builds are matched against, read once per run on
  # a host project (no Nerves system, MIX_TARGET host): with the opt-in
  # (`host_native: true`) always, its `opt_in` set, so every build is read;
  # by default (1.0.0) only on a machine of a host-native triple (Linux
  # glibc x86_64 or aarch64), where exact-origin builds are read. With
  # `host_native: false`, or anywhere else, none, and no host-native build is
  # ever read.
  defp with_native_host(config, env, opts) do
    mode = Map.get(config, :host_native)

    host =
      if mode != false and host_project?(env),
        do: seam(opts, :native_host, &HostNative.host/0)

    cond do
      host == nil -> Map.delete(config, :native_host)
      mode == true -> Map.put(config, :native_host, Map.put(host, :opt_in, true))
      is_binary(host.triple) -> Map.put(config, :native_host, Map.put(host, :opt_in, false))
      true -> Map.delete(config, :native_host)
    end
  end

  defp host_project?(env),
    do: env.system in [nil, {"host", ""}] and Map.get(env, :mix_target, "host") in [nil, "host"]

  @doc false
  # The whole run, every request in it, ends at :deadline_at; whatever is
  # still waiting then compiles from source.
  @spec with_deadline(map()) :: map()
  def with_deadline(config) do
    Map.put_new_lazy(config, :deadline_at, fn ->
      System.monotonic_time(:millisecond) + Map.get(config, :deadline_ms, 300_000)
    end)
  end

  # Nothing left that needs the batch (only excepted installs): no fetch.
  defp lines_for([], [], _removed, _config, _env, _config_fun), do: []

  defp lines_for(candidates, installed, removed, config, env, config_fun) do
    case fetch_batch(config) do
      {:ok, batch} ->
        # Files may come from the project's own :content origins; by-sha
        # manifest paths are used only where the signed batch says they exist.
        config =
          config
          |> Map.put(:content, Map.get(config, :content_override) || batch.content)
          |> Map.put(:by_sha, is_list(batch.content))
          |> Map.put(
            :otp_floors,
            Precompiled.OtpFloor.floors(Map.get(batch, :otp_compiler_floors))
          )

        # 0.10.0: what the project holds, for a build's probe items, the
        # installed ones' recheck included.
        env = %{
          env
          | probe:
              probe_view(
                env,
                module_provider(config, batch, env, config_fun),
                release_lookup(config, batch, env)
              )
        }

        {revoked, replaced} = recheck(installed, batch, env)
        todo = candidates ++ replaced
        removed = removed ++ Enum.map(revoked, & &1.name)

        # The systems table is read once per run, and only when a candidate
        # will be matched against it on a Nerves system: a host project
        # never needs it.
        config =
          if todo == [] or not nerves_system?(env.system),
            do: config,
            else: Map.put(config, :systems_table, systems_table(config, batch))

        {lines, outcomes} = install_lines(todo, config, batch, env, config_fun)

        lines = revoked ++ lines ++ foreign_lines(outcomes, removed, config, env, config_fun)
        # Once a day, the cache back under its bound. Only after a run with
        # a verified batch: a refused one changes nothing on disk (R14). A
        # project with nothing to check never gets here, so it never gc's
        # a shared home; the next project that checks something does.
        Precompiled.Cache.maybe_gc(config)
        lines

      {:error, why} ->
        if Trust.crashed?(why),
          do: crashed_lines(candidates, installed, env, why),
          else: refused_lines(candidates, installed, removed, config, env, why)
    end
  end

  # No fresh batch, no verdict: installed builds stay as they are, and
  # their line says so rather than reading as a source compile. An
  # installed writer is kept only as kept_writer/4 decides: kino settled
  # (installed and kept here, or Mix-built and current, and not removed)
  # and its archives on disk.
  #
  # Except across a compiler boundary: the shipped boundaries need no batch,
  # and an installed build on the other side of one from what a compile
  # here runs is removed (installed_floor/3).
  defp refused_lines(candidates, installed, removed, config, env, why) do
    {installed, floored} =
      Enum.reduce(installed, {[], []}, fn dep, {keep, floored} ->
        case installed_floor(dep, config, env) do
          :ok -> {keep ++ [dep], floored}
          {:miss, r} -> {keep, floored ++ [revoke(dep, env, revoke_line(dep, :miss, r))]}
        end
      end)

    removed = removed ++ Enum.map(floored, & &1.name)

    outcomes =
      Map.merge(Map.new(candidates, &{&1.name, :missed}), Map.new(installed, &{&1.name, :kept}))

    state = fn -> target_state(outcomes, removed, env) end

    Enum.map(candidates, &revoke_line(&1, :fail, Reason.of_batch_error(why))) ++
      floored ++
      Enum.map(installed, fn dep ->
        case recorded_foreign(env.build_lib, dep.name) do
          nil ->
            kept_line(dep, why)

          entries ->
            kept_writer(
              %{candidate: dep, entries: entries, line: kept_line(dep, why)},
              state.(),
              config,
              env
            )
        end
      end)
  end

  # 0.8.0: the archives an installed dep (not kino) placed into kino, as
  # its provenance records them; nil for none, :malformed when they are not
  # entries this client would place.
  defp recorded_foreign(build_lib, name) do
    case name != ForeignPriv.target() && provenance_value(build_lib, name, "foreign") do
      v when v in [nil, false, []] -> nil
      entries -> if ForeignPriv.recorded?(entries), do: entries, else: :malformed
    end
  end

  defp target_compiles(), do: Reason.new(:foreign_priv_target_compiles, ["kino"])

  # The batch check crashed: this library failed, the batch was not judged.
  # Every dependency compiles from source, an installed build too, since
  # nothing rechecked it; each line names the crash.
  defp crashed_lines(candidates, installed, env, why) do
    miss = &revoke_line(&1, :miss, Reason.new(:internal, [], why))
    Enum.map(candidates, miss) ++ Enum.map(installed, &revoke(&1, env, miss.(&1)))
  end

  # Installed builds Mix will not compile this run, as candidates (with
  # their lock entry and env), split into those now in `:except` and the
  # rest. A tooling or no longer Hex-locked dep is not this library's to
  # recheck.
  defp installed(env, except) do
    Env.hex_candidates(env.lock, env.installed, env.installed_envs)
    |> Enum.filter(&Match.candidate?(&1.name, env.lock, [], env.tooling))
    |> Enum.split_with(&(&1.name in except))
  end

  # `:except` means compile from source: an install made before the dep was
  # excepted is removed, batch or no batch, so Mix compiles it this run.
  defp except_lines(excepted, env) do
    for dep <- excepted do
      case remove(env.build_lib, Atom.to_string(dep.name)) do
        :ok ->
          revoke_line(dep, :miss, Reason.new(:excepted, [], "excepted: compiled from source"))

        {:error, why} ->
          revoke_line(dep, :fail, Reason.new(:remove_failed, [], why))
      end
    end
  end

  # R16: an installed build is only as good as the batch that still names
  # it and the project it sits in. Named (same manifest sha or another):
  # matched again like any candidate on every run, preferring the
  # installed files, kept only when the selected build is exactly what is
  # on disk and its .app passes today's config, and removed when nothing
  # matches; a changed toolchain, lock, compile_env or target under an
  # unchanged batch is caught that way. An unchanged sha reads the manifest
  # from the cache, so this costs no request. Not named, or no readable
  # provenance: removed, so Mix compiles it from source in this same run.
  defp recheck(installed, batch, env) do
    Enum.reduce(installed, {[], []}, fn dep, {revoked, replaced} ->
      sha = batch.manifests[package(dep)]

      case recheck_one(
             dep,
             sha,
             provenance_field(env.build_lib, dep.name, "manifest_sha256"),
             env
           ) do
        {:replace, dep} -> {revoked, replaced ++ [dep]}
        line -> {revoked ++ [line], replaced}
      end
    end)
  end

  # The recorded files hash only says which build to prefer; whether the
  # disk holds it is read from the disk (`Fetch.installed_as?/3`).
  defp recheck_one(dep, sha, recorded, env) when is_binary(sha) and is_binary(recorded),
    do:
      {:replace,
       Map.merge(dep, %{
         installed_hash: provenance_field(env.build_lib, dep.name, "files_sha256"),
         installed_sha: recorded
       })}

  defp recheck_one(dep, sha, nil, env) when is_binary(sha),
    do:
      revoke(
        dep,
        env,
        revoke_line(
          dep,
          :miss,
          Reason.new(:revoked_provenance, [], "revoked: provenance unreadable")
        )
      )

  defp recheck_one(dep, _sha, _recorded, env),
    do:
      revoke(
        dep,
        env,
        revoke_line(
          dep,
          :miss,
          Reason.new(:revoked_not_in_batch, [], "revoked: no longer in the current batch")
        )
      )

  # Removes the installed build; `outcome` once it is gone, a FAIL line
  # naming the file that would not go otherwise.
  defp revoke(dep, env, outcome) do
    case remove(env.build_lib, Atom.to_string(dep.name)) do
      :ok -> outcome
      {:error, why} -> revoke_line(dep, :fail, Reason.new(:remove_failed, [], why))
    end
  end

  defp kept_line(dep, why),
    do:
      Map.merge(
        revoke_line(dep, :fail, Reason.of_batch_error(why, " (installed build kept)")),
        %{kept: true, why: why}
      )

  defp print_kept([]), do: :ok

  defp print_kept([%{why: why} | _] = kept) do
    n = length(kept)

    Output.warning(
      "precompiled: no fresh batch (#{why}); #{n} installed #{if n == 1, do: "build", else: "builds"} " <>
        "kept, not rechecked"
    )
  end

  # An installed build whose manifest is unchanged but could not be read
  # (not cached, and the network could not deliver it): one line of its
  # own, kept as it is, like an install kept on a missing batch.
  defp print_note(%{why: why} = l),
    do: Output.warning(line(%{l | detail: "#{why}; installed build kept, not rechecked"}, "KEPT"))

  defp revoke_line(dep, status, %Reason{} = r),
    do: %{
      name: Atom.to_string(dep.name),
      version: dep.version,
      status: status,
      detail: r.text,
      reason: {r.code, r.args},
      bytes: 0
    }

  defp provenance_field(build_lib, dep, key) do
    case provenance_value(build_lib, dep, key) do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  defp provenance_value(build_lib, dep, key) do
    with {:ok, bytes} <- File.read(Fetch.provenance_path(build_lib, dep)),
         %{^key => value} <- decode_json(bytes) do
      value
    else
      _ -> nil
    end
  end

  defp decode_json(bytes) do
    :json.decode(bytes)
  rescue
    _ -> nil
  end

  defp remove(build_lib, sname) do
    # 0.8.0: kino's priv holds other deps' Kino.JS archives; their Mix-built
    # owners recompile after it.
    if sname == Atom.to_string(ForeignPriv.target()), do: ForeignPrivFiles.mark_owners(build_lib)

    case File.rm_rf(Path.join(build_lib, sname)) do
      {:ok, _} -> :ok
      {:error, reason, file} -> {:error, "revoke failed: #{file}: #{:file.format_error(reason)}"}
    end
  end

  # Unlinked workers under a supervisor of this run: a worker that dies
  # outright (killed, or a crash one/5 cannot catch) is one line for its
  # dep (crashed/3), never an exit that takes the caller and the build with
  # it. Phase A of a run: the lines, and each candidate's outcome by name
  # (placed, kept, missed, or deferred to Phase B).
  defp install_lines(candidates, config, batch, env, config_fun) do
    {:ok, sup} = Task.Supervisor.start_link()

    try do
      results =
        sup
        |> Task.Supervisor.async_stream_nolink(
          candidates,
          &one(&1, config, batch, env, config_fun),
          max_concurrency: 8,
          timeout: :infinity,
          ordered: true
        )
        |> Enum.zip(candidates)
        |> Enum.map(fn
          {{:ok, {line, outcome}}, dep} -> {dep.name, line, outcome}
          {{:exit, reason}, dep} -> {dep.name, worker_died(dep, reason, env), :missed}
        end)

      {for({_name, line, _outcome} <- results, line != nil, do: line),
       Map.new(results, fn {name, _line, outcome} -> {name, outcome} end)}
    after
      Supervisor.stop(sup)
    end
  end

  # 0.8.0 Phase B (foreign priv builds): once every Phase A install is
  # over, one writer at a time, by name. A writer's archives go into kino's
  # build priv only when kino is settled there, so nothing Mix does later in
  # this run removes them; otherwise it misses and an installed one goes, so
  # Mix compiles it after kino.
  #
  # Writers Phase A kept without a recheck (their manifest out of reach) are
  # decided here too, on kino's state once Phase A is over (kept_writer/4):
  # Phase A may have removed kino since.
  defp foreign_lines(outcomes, removed, config, env, config_fun) do
    work =
      for({_name, {kind, d}} when kind in [:defer, :kept_writer] <- outcomes, do: {kind, d})
      |> Enum.sort_by(fn {_kind, d} -> Atom.to_string(d.candidate.name) end)

    if work == [] do
      []
    else
      state = target_state(outcomes, removed, env)
      claims = claims(for {:defer, d} <- work, do: d)

      work
      |> Enum.map(fn
        {:defer, d} -> foreign_one(d, state, claims, config, env, config_fun)
        {:kept_writer, k} -> kept_writer(k, state, config, env)
      end)
      |> Enum.reject(&is_nil/1)
    end
  end

  # An installed writer kept without a recheck (Phase A's, or a refused
  # batch's): its line stays only while kino is settled and the archives its
  # provenance records are on disk, placed again from the cache when they
  # are not (Mix recompiled kino). Otherwise it goes, as Phase B removes a
  # writer, and Mix compiles it after kino.
  defp kept_writer(%{candidate: c, entries: entries, line: line}, state, config, env) do
    sname = Atom.to_string(c.name)

    result =
      case {state, entries} do
        {_, :malformed} ->
          {:miss, Reason.new(:revoked_provenance, [], "revoked: provenance unreadable")}

        {:settled, entries} ->
          recorded_on_disk(c, entries, config, env)

        {:compiles, _} ->
          {:miss, target_compiles()}

        {:linked, _} ->
          {:miss, Reason.new(:foreign_priv_target_linked, ["kino"])}

        {:missing, _} ->
          {:miss, Reason.new(:foreign_priv_target_missing, ["kino"])}
      end

    case result do
      :kept ->
        line

      other ->
        line_for(%{name: sname, version: c.version, bytes: 0}, drop_writer(other, env, sname))
    end
  rescue
    e -> crashed(c, env, Exception.message(e))
  catch
    kind, reason when kind in [:exit, :throw] -> crashed(c, env, inspect(reason))
  end

  defp recorded_on_disk(c, entries, config, env) do
    if ForeignPrivFiles.on_disk?(env.build_lib, entries) do
      :kept
    else
      with {:ok, staging} <- ForeignPrivFiles.stage(config, c.name, entries, env.build_lib),
           :ok <- ForeignPrivFiles.place(env.build_lib, staging, entries) do
        :kept
      else
        {:fail, why} -> {:fail, Reason.new(:install_failed, [], install_failed(why))}
      end
    end
  end

  # Kino is settled when Phase A placed or kept it, or when it is no
  # candidate, Mix loaded it as compiled and current, and this run removed
  # nothing of it; then its build dir decides (ForeignPrivFiles). Anything
  # else is a kino Mix compiles after this.
  defp target_state(outcomes, removed, env) do
    kino = ForeignPriv.target()

    settled? =
      case Map.fetch(outcomes, kino) do
        {:ok, outcome} ->
          outcome in [:placed, :kept]

        :error ->
          Atom.to_string(kino) not in removed and env.compiled_ok != nil and
            MapSet.member?(env.compiled_ok, kino)
      end

    if settled?, do: ForeignPrivFiles.target_state(env.build_lib), else: :compiles
  end

  # Every `<d>` a deferred writer of this run places, with the writers that
  # place it.
  defp claims(deferred) do
    for %{candidate: c, entry: entry} <- deferred,
        d <-
          entry
          |> ForeignPriv.entries()
          |> Enum.map(&ForeignPriv.fold(ForeignPriv.dir(&1)))
          |> Enum.uniq(),
        reduce: %{} do
      acc -> Map.update(acc, d, [Atom.to_string(c.name)], &[Atom.to_string(c.name) | &1])
    end
  end

  defp foreign_one(%{candidate: c} = d, state, claims, config, env, config_fun) do
    sname = Atom.to_string(c.name)
    base = %{name: sname, version: c.version, bytes: 0}
    entries = ForeignPriv.entries(d.entry)

    result =
      case {state, conflict(entries, sname, claims, env)} do
        {:settled, nil} ->
          place_writer(d, entries, config, env, config_fun)

        {:settled, {dir, claimer}} ->
          {:miss, Reason.new(:foreign_priv_conflict, ["kino", dir, claimer])}

        {:compiles, _} ->
          {:miss, target_compiles()}

        {:linked, _} ->
          {:miss, Reason.new(:foreign_priv_target_linked, ["kino"])}

        {:missing, _} ->
          {:miss, Reason.new(:foreign_priv_target_missing, ["kino"])}
      end

    base |> line_for(result |> drop_writer(env, sname) |> installed_build(d.label))
  rescue
    e -> crashed(c, env, Exception.message(e))
  catch
    kind, reason when kind in [:exit, :throw] -> crashed(c, env, inspect(reason))
  end

  # A writer that neither stayed nor hit goes when this library installed
  # it (Status.remove/2; one Mix built stays as it is), so Mix compiles it,
  # after kino.
  defp drop_writer(result, env, sname) do
    if stays?(result) do
      result
    else
      case Status.remove(env.build_lib, sname) do
        {:error, why} -> {:fail, Reason.new(:remove_failed, [], why)}
        _removed_or_not_installed -> result
      end
    end
  end

  # V5: the directory is also claimed by another writer this run (then both
  # miss), by kino's own modules, or by any other dependency's .app in the
  # build lib. Names are compared case-folded (ForeignPriv.fold/1): on a file
  # system that folds case they are one directory.
  defp conflict(entries, writer, claims, env) do
    owners = ForeignPrivFiles.owned_dirs(env.build_lib, writer)

    entries
    |> Enum.map(&ForeignPriv.dir/1)
    |> Enum.uniq()
    |> Enum.find_value(fn d ->
      folded = ForeignPriv.fold(d)

      claimer =
        Enum.find(Map.get(claims, folded, []) |> Enum.sort(), &(&1 != writer)) ||
          Enum.find_value(owners, fn {app, dirs} ->
            if folded in Enum.map(dirs, &ForeignPriv.fold/1), do: app
          end)

      if claimer, do: {d, claimer}
    end)
  end

  # Kept when the writer's own files are what is on disk (as place/6
  # decides) and so are its archives; its archives alone placed again when
  # only they are not; else staged and placed, then the writer installed.
  defp place_writer(
         %{candidate: c, entry: entry, provenance: p},
         entries,
         config,
         env,
         config_fun
       ) do
    kept_files? =
      Map.get(c, :installed_hash) == p.files_sha256 and is_binary(p.files_sha256) and
        (p.sha == Map.get(c, :installed_sha) or Fetch.installed_as?(env.build_lib, c.name, entry))

    if kept_files? and ForeignPrivFiles.on_disk?(env.build_lib, entries) do
      keep(c, p, env, config_fun)
    else
      with {:ok, staging} <- ForeignPrivFiles.stage(config, c.name, entries, env.build_lib),
           :ok <- ForeignPrivFiles.place(env.build_lib, staging, entries) do
        if kept_files?,
          do: keep(c, p, env, config_fun),
          else:
            c
            |> install(entry, p, config, env, config_fun)
            |> Reason.of_install()
            |> with_archives(entries)
      else
        {:fail, why} ->
          {:fail, Reason.new(:install_failed, [], install_failed(why))}
      end
    end
  end

  defp install_failed("install failed" <> _ = why), do: why
  defp install_failed(why), do: "install failed: " <> why

  # A HIT that placed archives says how many; their bytes count with the
  # writer's own.
  defp with_archives({:hit, stats}, entries),
    do:
      {:hit,
       stats
       |> Map.put(:archives, length(entries))
       |> Map.update(:bytes, 0, &(&1 + Enum.sum(Enum.map(entries, fn e -> e["size"] end))))}

  defp with_archives(other, _entries), do: other

  # Nothing of a dead worker's install may stay behind: no staging dir and
  # no build dir carrying Mix's marker, so Mix compiles the dep.
  defp worker_died(dep, reason, env), do: crashed(dep, env, inspect(reason))

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      _ -> []
    end
  end

  defp debug(msg), do: if(Config.debug?(), do: Output.info(msg))

  defp debug_skipped(skipped) do
    if Config.debug?() do
      Enum.each(skipped, fn {name, why} ->
        Output.info(line(%{name: name, version: "", detail: why}, "skip"))
      end)
    end
  end

  defp print_summary(report, total) do
    Output.info(
      "precompiled: #{report.hits} hit, #{report.misses} miss, #{report.fails} fail of #{total} deps, " <>
        "#{mb(report.bytes)} MB, #{Float.round(report.seconds, 1)} s"
    )
  end

  defp print_stripped(0), do: :ok

  defp print_stripped(n) do
    Output.info(
      "precompiled: #{n} hits carry stripped beams; protocols they define are not " <>
        "consolidated and Dialyzer has no types for them"
    )
  end

  @max_list_bytes 65_536
  @root_ahead {__MODULE__, :root_ahead}
  @max_root_bytes 65_536

  # One conditional batch request on a warm run. The root and the signing
  # key list are fetched only when their check is due (hourly), when no
  # usable list is stored, or when the batch stops verifying under the list
  # in use (a key added or a rotation since the last check); never offline.
  # Root, list and batch together get :metadata_timeout_ms of the run's
  # deadline.
  @doc false
  @spec fetch_batch(map()) :: {:ok, Trust.batch()} | {:error, String.t()}
  def fetch_batch(config) do
    meta =
      Map.update!(
        config,
        :deadline_at,
        &min(
          &1,
          System.monotonic_time(:millisecond) + Map.get(config, :metadata_timeout_ms, 15_000)
        )
      )

    _ = Process.delete(@root_ahead)

    try do
      case root_in_use(meta, Map.get(meta, :offline, false)) do
        {:ok, root, refreshed?} -> meta |> batch_from(root, refreshed?) |> source_down(config)
        error -> clock_named(error)
      end
    after
      _ = Process.delete(@root_ahead)
    end
  end

  defp batch_from(meta, root, refreshed?) do
    offline? = Map.get(meta, :offline, false)
    fetch = &Fetch.get_conditional(meta, &1, &2)
    list_fetch = &Fetch.get_conditional(meta, &1, &2, max_bytes: @max_list_bytes)
    checked? = not offline? and (refreshed? or check_due?(meta, root))
    root = if checked? and not refreshed?, do: refresh_root(meta, root), else: root
    updated = if checked?, do: SigningKeys.update(meta, root, list_fetch), else: :ok

    meta
    |> batch_under_list(root, updated, fetch)
    |> case do
      {:error, "batch signature invalid"} when not checked? and not offline? ->
        root = refresh_root(meta, root)
        updated = SigningKeys.update(meta, root, list_fetch)
        batch_under_list(meta, root, updated, fetch)

      other ->
        other
    end
    |> clock_named()
  end

  @authorized_by_root [
    "root version ",
    "signing key list signature invalid",
    "signing key list version ",
    "batch signature invalid"
  ]

  # A newer root this run refused only because the clock is behind its
  # issued time explains a list or batch that then fails under the older
  # root, or a root left below the home's version: the line names the
  # clock, so a device waits for NTP.
  defp clock_named({:error, why} = error) when is_binary(why) do
    case Process.delete(@root_ahead) do
      issued when is_binary(issued) ->
        if String.starts_with?(why, @authorized_by_root),
          do: {:error, "clock: root issued at #{issued} is in the future"},
          else: error

      _ ->
        error
    end
  end

  defp clock_named(result) do
    _ = Process.delete(@root_ahead)
    result
  end

  # Hourly, or now when no stored list is usable: the root is refreshed with it.
  defp check_due?(meta, root),
    do: Trust.root_check_due?(meta) or match?({:error, _}, SigningKeys.usable_stored(meta, root))

  # When the update failed and nothing usable is stored, the update's own
  # error names the cause, not "none stored".
  defp batch_under_list(meta, root, updated, fetch) do
    case {SigningKeys.usable_stored(meta, root), updated} do
      {{:ok, list}, _} -> Trust.fetch_batch_cached(meta, root, list, fetch)
      {{:error, _}, {:error, _} = update_error} -> update_error
      {{:error, _} = stored_error, :ok} -> stored_error
    end
  end

  # A cached batch stood in for an unreachable source: its manifests and
  # files are not asked of the source again this run.
  defp source_down({:ok, %{source_unreachable: true}} = result, config) do
    Fetch.source_unreachable(config)
    result
  end

  defp source_down(result, _config), do: result

  # The root in use. When it has expired (an offline bundle can adopt an
  # expired root into the same trust state), the TUF way: chain from it to
  # the served root first, and only then judge expiry, so an expired root
  # is never a dead end while the source serves a newer one.
  defp root_in_use(meta, offline?) do
    case Trust.load_root(meta) do
      {:ok, root} ->
        {:ok, root, false}

      # Expired, or below the root version this home adopted (a chain
      # another client wrote that this one cannot fold): walk from the root
      # it can fold, then judge again.
      {:error, _} = error when not offline? ->
        with {:ok, expired} <- Trust.load_root(meta, offline: true, regression: false),
             _ = refresh_root(meta, expired),
             {:ok, root} <- Trust.load_root(meta) do
          {:ok, root, true}
        else
          _ -> error
        end

      error ->
        error
    end
  end

  defp refresh_root(config, root) do
    {:ok, root} =
      Trust.update_root(
        config,
        root,
        &Fetch.get_body(&1, [max_bytes: @max_root_bytes] ++ Fetch.metadata_opts(config)),
        on_ahead: &Process.put(@root_ahead, &1)
      )

    root
  end

  defp one(candidate, config, batch, env, config_fun) do
    %{name: name, version: version} = candidate
    sname = Atom.to_string(name)
    base = %{name: sname, version: version, bytes: 0}
    replacing? = Map.has_key?(candidate, :installed_hash)
    installed_sha = Map.get(candidate, :installed_sha)

    try do
      sha = batch.manifests[package(candidate)]

      # A fresh candidate: Mix compiles it unless it is installed now, so a
      # provenance file left by an earlier install must not vouch for
      # Mix's own build.
      if not replacing?, do: _ = File.rm(Fetch.provenance_path(env.build_lib, name))

      result =
        with sha when is_binary(sha) <-
               sha || {:miss, Reason.new(:not_in_batch, [], "not in batch")},
             {:ok, manifest} <-
               config |> Fetch.manifest(package(candidate), sha) |> Reason.of_manifest(),
             reads = scan_reads(config, env, sname, candidate.lock_entry),
             :ok <- scan_in_time(reads),
             match_ctx = ctx(candidate, env, config, config_fun, reads),
             {:ok, entry, _system_key} <- Match.select_reason(manifest, match_ctx) do
          provenance =
            put_foreign(
              %{
                sha: sha,
                path: Fetch.manifest_dir(),
                sequence: batch.sequence,
                files_sha256: Match.files_hash(entry),
                source: Map.get(config, :source)
              }
              |> Map.merge(otp_provenance(entry, match_ctx)),
              entry
            )

          place_or_defer(
            candidate,
            entry,
            provenance,
            Match.describe(entry, match_ctx),
            {config, env, config_fun}
          )
        end

      case result do
        {:defer, d} ->
          {nil, {:defer, d}}

        result ->
          result =
            result
            |> unreachable(replacing? and sha == installed_sha)
            |> verify_kept(candidate, config, env, config_fun)

          if replacing? and not stays?(result), do: _ = remove(env.build_lib, sname)
          line_and_outcome(result, line_for(base, result), candidate, env)
      end
    rescue
      e -> {crashed(candidate, env, Exception.message(e)), :missed}
    catch
      kind, reason when kind in [:exit, :throw] ->
        {crashed(candidate, env, inspect(reason)), :missed}
    end
  end

  # The release that compiled an install and the compiler boundaries it
  # was matched under (the batch's may have added to the shipped ones),
  # for a run with no batch to recheck it against (installed_floor/3).
  defp otp_provenance(entry, match_ctx),
    do: %{
      otp_compiler: Precompiled.OtpFloor.built(entry),
      otp_floors: Precompiled.OtpFloor.to_json(Match.otp_floors(match_ctx))
    }

  # 0.8.0: a build that places archives into kino waits for Phase B.
  defp place_or_defer(candidate, entry, provenance, label, {config, env, config_fun}) do
    if ForeignPriv.entries(entry) != [],
      do: {:defer, %{candidate: candidate, entry: entry, provenance: provenance, label: label}},
      else:
        candidate
        |> place(entry, provenance, config, env, config_fun)
        |> Reason.of_install()
        |> installed_build(label)
  end

  # 0.8.0: a writer kept without a recheck is decided after Phase A
  # (foreign_lines/5), when kino's own outcome is known.
  defp line_and_outcome({:kept_unchecked, _} = result, line, candidate, env) do
    case recorded_foreign(env.build_lib, candidate.name) do
      nil -> {line, outcome(result)}
      entries -> {nil, {:kept_writer, %{candidate: candidate, entries: entries, line: line}}}
    end
  end

  defp line_and_outcome(result, line, _candidate, _env), do: {line, outcome(result)}

  # What Phase A did with a candidate, for Phase B's kino.
  defp outcome({:hit, _}), do: :placed
  defp outcome(:kept), do: :kept
  defp outcome({:kept_unchecked, _}), do: :kept
  defp outcome(_missed_or_failed), do: :missed

  # The archives an install places into kino, in its provenance.
  defp put_foreign(provenance, entry) do
    case ForeignPriv.entries(entry) do
      [] -> provenance
      entries -> Map.put(provenance, :foreign, entries)
    end
  end

  # A HIT line names the build it installed (Match.describe/2).
  defp installed_build({:hit, stats}, label), do: {:hit, Map.put(stats, :build, label)}
  defp installed_build(result, _label), do: result

  # An unchanged manifest the network could not deliver says nothing
  # against the installed build: kept, with a note. For anything else it is
  # a miss.
  defp unreachable({:unreachable, why}, true), do: {:kept_unchecked, why}
  defp unreachable({:unreachable, why}, false), do: {:miss, why}
  defp unreachable(result, _), do: result

  # A scan the run deadline cut short is like a manifest the network could
  # not deliver: it says nothing about the build either way.
  defp scan_in_time({:unscannable, "run deadline passed" = why}),
    do: {:unreachable, Reason.new(:deadline_passed, [], "source not scannable: " <> why)}

  defp scan_in_time(_reads), do: :ok

  # Kept without a recheck, the installed build is still held to the
  # shipped compiler boundaries (installed_floor/3), and its .app read
  # against today's config, as keep/4 reads it for a rechecked build.
  defp verify_kept({:kept_unchecked, _} = kept, candidate, config, env, config_fun) do
    sname = Atom.to_string(candidate.name)
    app = Path.join([env.build_lib, sname, "ebin", sname <> ".app"])

    with :ok <- installed_floor(candidate, config, env),
         :ok <- verify_app(app, sname, candidate.version, config_fun) do
      kept
    else
      {:miss, %Reason{}} = miss -> miss
      fail -> Reason.of_install(fail)
    end
  end

  defp verify_kept(result, _candidate, _config, _env, _config_fun), do: result

  # An installed build, kept with no batch or manifest to recheck it
  # against, judged by the compiler boundaries alone: the shipped ones and
  # those its install was matched under (its provenance), the release its
  # provenance records as its compiler's (none recorded is unknown)
  # against what a compile here runs.
  defp installed_floor(dep, config, env) do
    {_elixir, otp} = config.toolchain
    running = %{otp: Map.get(config, :otp_full), compiler: Map.get(config, :compiler)}
    built = provenance_field(env.build_lib, dep.name, "otp_compiler")
    floors = Precompiled.OtpFloor.floors(provenance_value(env.build_lib, dep.name, "otp_floors"))
    Precompiled.OtpFloor.check(built, running, otp, floors)
  end

  # A replaced install that neither stayed nor hit is removed: Mix compiles
  # it.
  defp stays?(:kept), do: true
  defp stays?({:hit, _}), do: true
  defp stays?({:kept_unchecked, _}), do: true
  defp stays?(_), do: false

  # A candidate whose check crashed is a bug here, not a verdict on its
  # build: a MISS, with nothing of a half-finished install left behind (no
  # staging dir, no build dir carrying Mix's marker), so Mix compiles it.
  # A build dir that will not go is a FAIL naming the file, as for a
  # revoke: what is left of it may still carry the marker.
  defp crashed(dep, env, why) do
    sname = Atom.to_string(dep.name)
    staged = Fetch.staging_dirs(env.build_lib, dep.name, :own)

    # A kino install that died between carrying other deps' archives into
    # its staging dir and the rename: those go too, so their owners
    # recompile.
    if dep.name == ForeignPriv.target() do
      also = Enum.flat_map(staged, &ls(Path.join(&1, "priv/assets")))
      if also != [], do: ForeignPrivFiles.mark_owners(env.build_lib, also)
    end

    for dir <- staged, do: File.rm_rf(dir)
    line = %{name: sname, version: dep.version, bytes: 0, detail: "candidate crashed: #{why}"}

    case remove(env.build_lib, sname) do
      :ok ->
        Map.merge(line, %{status: :miss, reason: {:internal, []}})

      {:error, removal} ->
        Map.merge(line, %{
          status: :fail,
          detail: "#{line.detail}; #{removal}",
          reason: {:remove_failed, []}
        })
    end
  end

  @doc false
  # The systems table the batch names, or nil: none named, or one that
  # could not be fetched and verified (Fetch.systems/2). Never an error.
  # `config` carries the batch's content origins.
  @spec systems_table(map(), Trust.batch()) :: map() | nil
  def systems_table(config, batch) do
    with sha when is_binary(sha) <- Map.get(batch, :systems),
         {:ok, table} <- Fetch.systems(config, sha) do
      table
    else
      _ -> nil
    end
  end

  @doc false
  # Whether a project's or device's system is a Nerves system, the only kind
  # the systems table describes.
  @spec nerves_system?(term()) :: boolean()
  def nerves_system?({"nerves_system_" <> _, _version}), do: true
  def nerves_system?(_system), do: false

  # Config that could not be read answers no compile-time config key: a
  # fresh reference equals no recorded value (SafeTerm refuses them), and
  # :unreadable leaves every config_order item unknown.
  defp config_view(_config_fun, %{config_unreadable: why}) when is_binary(why),
    do: fn _app, _path -> {:unreadable, make_ref()} end

  defp config_view(config_fun, _env), do: config_fun

  defp user_config_view(%{config_unreadable: why}) when is_binary(why),
    do: fn _app, _key -> :unreadable end

  defp user_config_view(_env), do: &Precompiled.CompileInputs.user_config/2

  defp user_config_all_view(%{config_unreadable: why}) when is_binary(why),
    do: fn _app -> :unknown end

  defp user_config_all_view(_env), do: &Precompiled.CompileInputs.user_config_all/1

  @doc false
  # What Match reads for one candidate. `config.systems_table` is the
  # run's systems table (systems_table/2), nil without one.
  @spec ctx(map(), Env.t(), map(), function(), term()) :: Match.ctx()
  def ctx(candidate, env, config, config_fun, reads) do
    {elixir, otp} = config.toolchain

    method =
      case Map.get(env, :build_methods, %{}) do
        {:unknown, why} -> %{unknown: why}
        methods -> Map.get(methods, candidate.name, %{})
      end

    %{
      name: Atom.to_string(candidate.name),
      version: candidate.version,
      lock_entry: candidate.lock_entry,
      lock: env.lock,
      env_closure: Env.closure(Map.get(env, :present_deps), candidate.name),
      dep_sources: Map.get(env, :dep_sources),
      system: env.system || {"host", ""},
      elixir: elixir,
      otp: otp,
      otp_full: Map.get(config, :otp_full),
      compiler: Map.get(config, :compiler),
      otp_floors: Map.get(config, :otp_floors) || Precompiled.OtpFloor.builtin(),
      dep_env: Map.get(candidate, :dep_env, "prod"),
      config: config_fun,
      getenv: &System.get_env/1,
      compile_order: Map.get(env, :compile_order),
      user_config: user_config_view(env),
      user_config_all: user_config_all_view(env),
      prefer: Map.get(candidate, :installed_hash),
      mix_target: Map.get(env, :mix_target) || "host",
      reads: reads,
      manager: Map.get(method, :manager),
      overrides: Map.get(method, :overrides, []),
      build_method_unknown: Map.get(method, :unknown),
      systems: Map.get(config, :systems_table),
      host_native: host_native(config, env),
      relocate: relocate_slots(env),
      probe: Map.get(env, :probe)
    }
  end

  @doc false
  # 0.10.0: the project as a build's probe items are checked against
  # (Precompiled.ProbeInputs.view/4): every dep Mix loads in this env and
  # target, by app and Hex package name (a lock entry it leaves out, a
  # dev-only dep in prod, never compiles here and is on no code path), or
  # every lock entry when Mix's deps were not read; the deps Mix loads and
  # those of them that are no Hex dep (nil when the deps were not read);
  # and `modules_of`, each dep's exact module list (module_provider/4).
  @spec probe_view(Env.t() | map(), function(), Precompiled.ProbeInputs.index() | nil) ::
          Precompiled.ProbeInputs.view()
  def probe_view(env, modules_of, index \\ nil) do
    lock = Map.get(env, :lock) || %{}
    tree = Map.get(env, :present_deps)

    apps =
      case tree do
        %{} -> Enum.flat_map(tree, fn {app, children} -> [app | children] end)
        _ -> Map.keys(lock)
      end

    names =
      Enum.flat_map(Enum.uniq(apps), fn app ->
        case lock[app] do
          {:hex, package, _, _, _, _, _, _} -> [app, package]
          _ -> [app]
        end
      end)

    deps =
      if is_map(tree), do: apps |> Enum.uniq() |> Enum.map(&Atom.to_string/1) |> Enum.sort()

    non_hex =
      case Map.get(env, :non_hex_deps) do
        list when is_list(list) -> list |> Enum.map(&Atom.to_string/1) |> Enum.sort()
        _ -> nil
      end

    Precompiled.ProbeInputs.view(
      MapSet.new(names, &to_string/1),
      deps,
      non_hex,
      modules_of,
      inert_apps(env),
      index,
      umbrella_apps(env)
    )
  end

  @doc false
  # 0.10.0 (S10 round 5): the batch's module index per release as a
  # declared probe item reads it (Precompiled.ProbeInputs.index/0), each
  # document fetched once per run (Fetch.release_doc/2), or nil when the
  # batch names none. Only a hex.pm lock entry is a release of it, and a
  # release is read only at the outer checksum the index read it at: a
  # lock of a tarball replaced since (`mix hex.publish --replace`) is a
  # release the index has not read (review F2).
  @spec release_lookup(map(), map(), Env.t() | map()) :: Precompiled.ProbeInputs.index() | nil
  def release_lookup(config, batch, env) do
    case Map.get(batch, :release_index) do
      %{shards: shards, modules: modules} ->
        memo = Map.get(config, :probe_memo)
        lock = Map.get(env, :lock) || %{}
        doc = &memoised(memo, {:release_doc, &1}, fn -> Fetch.release_doc(config, &1) end)

        %{
          read?: fn app ->
            with {pkg, v, outer} <- hexpm_release(lock, app),
                 sha when is_binary(sha) <- Map.get(shards, release_shard(pkg)) || :unknown,
                 {:ok, %{"read" => read}} <- doc.(sha) || :unknown do
              [v, outer] in Map.get(read, pkg, [])
            else
              nil -> false
              _ -> :unknown
            end
          end,
          defines?: fn module, app ->
            with {pkg, v, _outer} <- hexpm_release(lock, app),
                 sha when is_binary(sha) <- Map.get(modules, module),
                 {:ok, %{"definers" => definers}} <- doc.(sha) do
              v in Map.get(definers, pkg, [])
            else
              _ -> :unknown
            end
          end
        }

      _ ->
        nil
    end
  end

  defp hexpm_release(lock, app) do
    with {:ok, atom} <- existing_atom(app),
         {:hex, pkg, v, _, _, _, "hexpm", outer}
         when is_atom(pkg) and is_binary(v) and is_binary(outer) <- lock[atom] do
      {Atom.to_string(pkg), v, outer}
    else
      _ -> nil
    end
  end

  @doc false
  # The portal's shard of a package (Portal.Catalog.ReleaseIndex.shard/1).
  @spec release_shard(String.t()) :: String.t()
  def release_shard(pkg),
    do: :crypto.hash(:sha256, pkg) |> binary_part(0, 1) |> Base.encode16(case: :lower)

  defp inert_apps(env) do
    case Map.get(env, :inert_deps) do
      %{} = inert -> inert |> Map.keys() |> Enum.map(&Atom.to_string/1) |> Enum.sort()
      _ -> []
    end
  end

  defp umbrella_apps(env) do
    case Map.get(env, :umbrella_apps) do
      apps when is_list(apps) -> apps |> Enum.map(&Atom.to_string/1) |> Enum.sort()
      _ -> []
    end
  end

  @doc false
  # 0.10.0: a dep's exact module list, `{:ok, set}` or `:unknown`: the one of
  # its served build that matches this project, by every rule a candidate's
  # build is matched by (Match.select_reason/2), its own probe items
  # included. Where a build matches, this project's own compile of the dep
  # is that build, so its modules are the build's ebin and the modules its
  # compile defined in memory (Precompiled.ProbeInputs.module_set/1). A dep
  # that is not a Hex entry of the lock, not in the batch, whose manifest
  # does not verify, with no matching build or a build without the list is
  # `:unknown`.
  #
  # A dep build's own probe items (fix round 2, proposal C) are checked
  # against this same project view, so a list may rest on other deps'
  # lists. A dep asked for again while its own list is being decided (a
  # cycle), or deeper than @probe_depth, is `:unknown`: its items miss, and
  # no answer built on such a cut is kept. Inert deps (Env.inert_deps,
  # proposal B) are the beams on disk in their ebin dirs.
  #
  # Kept for the run (`config.probe_memo`), and across runs
  # (Precompiled.ProbeCache, keyed by the lock and everything a match reads)
  # only when no cut was made and no build of the dep's release has a probe
  # item: such a match also reads this VM's code path and loaded modules,
  # which the key does not hold.
  @probe_depth 8

  @spec module_provider(map(), Trust.batch(), Env.t(), function()) :: function()
  def module_provider(config, batch, env, config_fun) do
    run = %{
      config: config,
      batch: batch,
      env: env,
      config_fun: config_fun,
      memo: Map.get(config, :probe_memo),
      key: Precompiled.ProbeCache.key(env, config, batch)
    }

    provider(run, [])
  end

  defp provider(run, path), do: fn app -> modules_of(run, path, app) end

  defp modules_of(run, path, app) do
    cond do
      dirs = inert_dirs(run.env, app) ->
        memoised(run.memo, {:inert, app}, fn -> {:ok, beams_in(dirs)} end)

      app in path or length(path) >= @probe_depth ->
        cut()

      true ->
        listed_modules(run, path, app)
    end
  end

  defp listed_modules(run, path, app) do
    case lookup(run.memo, {:modules, app}) do
      {:ok, known} ->
        known

      :none ->
        cached =
          memoised(run.memo, :probe_cache, fn ->
            Precompiled.ProbeCache.load(run.config, run.key)
          end)

        case Map.fetch(cached, app) do
          {:ok, known} ->
            remember(run.memo, {:modules, app}, known)

          :error ->
            cuts = cuts()
            {modules, probe_free?} = dep_modules(app, run, [app | path])

            if cuts() == cuts do
              if probe_free?, do: Precompiled.ProbeCache.store(run.config, run.key, app, modules)
              remember(run.memo, {:modules, app}, modules)
            else
              modules
            end
        end
    end
  end

  # The cuts made so far in this process: an answer whose computation made
  # one is used once and never kept.
  defp cuts(), do: Process.get({__MODULE__, :probe_cuts}, 0)

  defp cut() do
    Process.put({__MODULE__, :probe_cuts}, cuts() + 1)
    :unknown
  end

  defp lookup(nil, _key), do: :none

  defp lookup(table, key) do
    case :ets.lookup(table, key) do
      [{^key, value}] -> {:ok, value}
      [] -> :none
    end
  rescue
    ArgumentError -> :none
  end

  defp remember(nil, _key, value), do: value

  defp remember(table, key, value) do
    :ets.insert(table, {key, value})
    value
  rescue
    ArgumentError -> value
  end

  defp memoised(table, key, fun) do
    case lookup(table, key) do
      {:ok, value} -> value
      :none -> remember(table, key, fun.())
    end
  end

  defp inert_dirs(env, app) do
    with %{} = inert <- Map.get(env, :inert_deps),
         {:ok, atom} <- existing_atom(app),
         dirs when is_list(dirs) <- Map.get(inert, atom) do
      dirs
    else
      _ -> nil
    end
  end

  # The module names of the beams in `dirs` now, not following links.
  @doc false
  @spec beams_in([Path.t()]) :: MapSet.t(String.t())
  def beams_in(dirs) do
    for dir <- dirs,
        {:ok, files} <- [File.ls(dir)],
        file <- files,
        Path.extname(file) == ".beam",
        into: MapSet.new(),
        do: Path.basename(file, ".beam")
  end

  # `{modules, probe_free?}`: probe_free? when no build of the dep's
  # release in its manifest has a probe item.
  defp dep_modules(app, run, path) do
    %{config: config, env: env} = run

    with {:ok, atom} <- existing_atom(app),
         {:hex, _, _, _, _, _, _, _} = entry <- env.lock[atom],
         [candidate] <- Env.hex_candidates(env.lock, [atom], Map.get(env, :dep_envs) || %{}),
         sha when is_binary(sha) <- run.batch.manifests[package(candidate)] do
      case Fetch.manifest(config, package(candidate), sha) do
        {:ok, manifest} -> matched_modules(app, entry, candidate, manifest, run, path)
        # Re-review R5: a manifest this run could not fetch is no answer
        # for the next run.
        _ -> {:unknown, false}
      end
    else
      _ -> {:unknown, true}
    end
  rescue
    _ -> {:unknown, false}
  end

  defp matched_modules(app, entry, candidate, manifest, run, path) do
    %{config: config, env: env} = run
    probe_free? = not probe_items?(get_in(manifest, ["versions", candidate.version]))
    reads = scan_reads(config, env, app, entry)

    with :ok <- scan_in_time(reads),
         ctx =
           candidate
           |> ctx(env, config, run.config_fun, reads)
           |> Map.put(
             :probe,
             probe_view(env, provider(run, path), release_lookup(config, run.batch, env))
           ),
         {:ok, build, _target} <- Match.select_reason(manifest, ctx) do
      {Precompiled.ProbeInputs.module_set(build), probe_free?}
    else
      _ -> {:unknown, probe_free?}
    end
  end

  defp probe_items?(%{} = term),
    do: Map.get(term, "kind") == "probe" or Enum.any?(Map.values(term), &probe_items?/1)

  defp probe_items?(list) when is_list(list), do: Enum.any?(list, &probe_items?/1)
  defp probe_items?(_term), do: false

  defp existing_atom(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> :error
  end

  # 0.9.0: this project's slots for a relocated build (Precompiled.Relocate):
  # `{:ok, slots}` or `{:error, code, args}` from user_slots/2, its deps path
  # and build path, on a host project only; nil on a device or a Nerves
  # target, and then no relocated build matches. Taken once per run (check/3
  # puts it in the env).
  defp relocate_slots(%{relocate: taken}) when taken != :unset, do: taken

  defp relocate_slots(%{deps_path: deps, build_lib: lib} = env)
       when is_binary(deps) and is_binary(lib) do
    if host_project?(env), do: Precompiled.Relocate.user_slots(deps, Path.dirname(lib))
  end

  defp relocate_slots(_env), do: nil

  # The slots a relocated install rewrites to, or nil.
  defp relocate_to(env) do
    case relocate_slots(env) do
      {:ok, slots} -> slots
      _ -> nil
    end
  end

  # The host-native builds' view of this machine, with the deps dir their
  # origins' checksum files are read from; nil unless with_native_host/3
  # set one.
  defp host_native(config, env) do
    case Map.get(config, :native_host) do
      %{} = host -> if host_project?(env), do: Map.put(host, :deps_path, env.deps_path)
      _ -> nil
    end
  end

  # What the dep's own sources read at compile time (SourceScan), from the
  # sources deps.get fetched; scanned only when a manifest is in hand, once
  # per package checksum, within the run deadline. No sources on disk: nil,
  # no rule. That fails open safely: Mix compiles a dep only from
  # deps/<dep>, so a project without it has not fetched its deps and its
  # build stops at Mix's own "dependency is not available" before
  # anything installed here is compiled into it.
  defp scan_reads(config, env, sname, {:hex, _, _, _, _, _, _, outer}) do
    dir = Path.join(env.deps_path, sname)

    if File.dir?(dir),
      do:
        Precompiled.SourceScan.cached(
          config.home,
          dir,
          outer,
          Map.get(config, :deadline_at)
        )
  end

  defp scan_reads(_config, _env, _sname, _lock_entry), do: nil

  # The selected build may be the one installed: then only its provenance
  # moves, once the disk is checked to hold exactly its files and its .app
  # is checked against today's config. Anything else installs as usual.
  # Under an unchanged manifest the disk is not re-hashed (the build was
  # checked when it was placed); the rules and the .app still are.
  defp place(%{installed_hash: hash} = candidate, entry, provenance, config, env, config_fun)
       when is_binary(hash) do
    same_manifest? = provenance.sha == Map.get(candidate, :installed_sha)

    # The hash equality only picks the build to compare against: whether
    # the disk holds it is installed_as?'s call, or, under an unchanged
    # manifest, the check made when it was placed. verify_app (in keep/4)
    # runs either way.
    # 0.9.0: a relocated build is this project's install only while it was
    # rewritten to the project's paths: a moved project installs it again.
    slots = relocate_to(env)

    if provenance.files_sha256 == hash and
         Fetch.relocated_for?(env.build_lib, candidate.name, entry, slots) and
         (same_manifest? or
            Fetch.installed_as?(env.build_lib, candidate.name, entry, relocate: slots)),
       do: keep(candidate, provenance, env, config_fun),
       else: install(candidate, entry, provenance, config, env, config_fun)
  end

  defp place(candidate, entry, provenance, config, env, config_fun),
    do: install(candidate, entry, provenance, config, env, config_fun)

  defp keep(candidate, provenance, env, config_fun) do
    sname = Atom.to_string(candidate.name)
    app = Path.join([env.build_lib, sname, "ebin", sname <> ".app"])

    with :ok <- verify_app(app, sname, candidate.version, config_fun),
         :ok <- Fetch.write_provenance_file(env.build_lib, candidate.name, provenance) do
      :kept
    else
      {:error, reason} -> {:fail, "provenance write failed: #{inspect(reason)}"}
      fail -> fail
    end
  end

  defp install(candidate, entry, provenance, config, env, config_fun) do
    sname = Atom.to_string(candidate.name)

    verify = fn app ->
      with :ok <- verify_app(app, sname, candidate.version, config_fun),
           do: verify_natives(entry, app, config)
    end

    with {:ok, stats} <-
           Fetch.install(config, candidate.name, entry, candidate.lock_entry, env.build_lib,
             deps_path: env.deps_path,
             provenance: provenance,
             verify_app: verify,
             relocate: relocate_to(env)
           ) do
      {:hit, Map.put(stats, :stripped, stripped?(Path.join(env.build_lib, sname), sname))}
    end
  end

  # The Hex package a candidate's lock entry names: what the portal builds
  # and the batch names manifests by. It is not always the app, the lock
  # key Mix installs, compiles and loads it as: `{:eini, hex: :eini_beam}`
  # locks `eini: {:hex, :eini_beam, ...}`, and `eini` is another package.
  # Only the manifest is looked up by it; everything on disk (deps/,
  # _build, the .app) and the build's dependency closure, which the
  # portal records by lock key too, stay by app.
  defp package(%{lock_entry: {:hex, pkg, _, _, _, _, _, _}}) when is_atom(pkg),
    do: Atom.to_string(pkg)

  defp package(%{name: name}), do: Atom.to_string(name)

  @doc false
  # Release-stripped beams (no debug_info chunk) still load and run, but
  # Mix cannot consolidate the protocols they define. Judged by the first
  # module the .app lists. The beam is read here and handed to beam_lib as
  # bytes: given a file name, beam_lib turns it into an atom on some error
  # paths, which raises for a name over 255 characters.
  @spec stripped?(Path.t(), String.t()) :: boolean()
  def stripped?(dir, name) do
    with {:ok, [{:application, _, props}]} <-
           :file.consult(String.to_charlist(Path.join([dir, "ebin", name <> ".app"]))),
         [first | _] <- Keyword.get(props, :modules, []),
         {:ok, bytes} <- File.read(Path.join([dir, "ebin", "#{first}.beam"])) do
      not match?({:ok, {_, [{:debug_info, _}]}}, :beam_lib.chunks(bytes, [:debug_info]))
    else
      _ -> false
    end
  rescue
    # Catches everything: a beam it cannot read is taken as not stripped,
    # never a failed build.
    _ -> false
  catch
    _, _ -> false
  end

  defp line_for(_base, :kept), do: nil

  defp line_for(base, {:kept_unchecked, %Reason{} = r}),
    do:
      Map.merge(base, %{
        status: :fail,
        detail: r.text <> " (installed build kept)",
        reason: {r.code, r.args},
        kept: true,
        note: true,
        why: r.text
      })

  defp line_for(base, {:hit, %{bytes: bytes, files: files, cached: cached} = stats}) do
    %{base | bytes: bytes}
    |> Map.merge(%{
      stripped: stats.stripped,
      status: :hit,
      reason: {:hit, []},
      detail:
        "#{mb(bytes)} MB#{if cached == files, do: ", cached", else: ""}" <>
          build_suffix(stats[:build]) <> archives_suffix(stats[:archives])
    })
  end

  defp line_for(base, {status, %Reason{} = r}) when status in [:miss, :fail],
    do: Map.merge(base, %{status: status, detail: miss_detail(r), reason: {r.code, r.args}})

  # `one/5` already turns `{:unreachable, _}` into a miss (or a kept build)
  # through `unreachable/2`; kept here so a stage that skips it is still a
  # line, never a FunctionClauseError.
  defp line_for(base, {:unreachable, %Reason{} = r}),
    do: Map.merge(base, %{status: :miss, detail: r.text, reason: {r.code, r.args}})

  # A plain text outcome no stage coded: still a line, as an internal error.
  defp line_for(base, {status, why}) when status in [:miss, :fail] and is_binary(why),
    do: Map.merge(base, %{status: status, detail: why, reason: {:internal, []}})

  # The line's text, then the build that came closest. Only the detail
  # carries it: a report sends the code's template, never the detail.
  defp miss_detail(%Reason{text: text, closest: closest}) when is_binary(closest),
    do: text <> "; closest build " <> closest

  defp miss_detail(%Reason{text: text}), do: text

  defp build_suffix(label) when is_binary(label), do: "; build " <> label
  defp build_suffix(_label), do: ""

  defp archives_suffix(n) when is_integer(n),
    do: "; #{n} archive#{if n == 1, do: "", else: "s"} into kino"

  defp archives_suffix(_n), do: ""

  # A host-native build's staged files, from their bytes (the staging dir
  # holds `ebin/<app>.app`): every ELF file a library of this machine that
  # one of the build's origins names. Any other build: nothing more.
  defp verify_natives(%{"target" => "host_native"} = entry, app_path, config),
    do:
      HostNative.staged_natives(
        app_path |> Path.dirname() |> Path.dirname(),
        entry,
        Map.get(config, :native_host)
      )

  defp verify_natives(_entry, _app_path, _config), do: :ok

  # Rule 7, second half: the manifest said the compile_env matches; the
  # downloaded .app is the authority. A manifest that lies still cannot
  # plant a mismatched build.
  defp verify_app(app_path, name, version, config_fun) do
    with :ok <- app_identity(app_path, name, version) do
      case Match.compile_env_from_app(app_path) do
        nil -> {:fail, "staged .app unreadable"}
        items -> Match.compile_env_reason(items, config_fun) |> as_fail()
      end
    end
  end

  # The .app must be the locked package's: same application, same version.
  defp app_identity(app_path, name, version) do
    case :file.consult(String.to_charlist(app_path)) do
      {:ok, [{:application, app, props}]} when is_atom(app) and is_list(props) ->
        vsn = if is_list(props[:vsn]), do: to_string(props[:vsn]), else: "nil"

        if Atom.to_string(app) == name and vsn == version,
          do: :ok,
          else: {:fail, "downloaded .app names #{app} #{vsn}"}

      _ ->
        {:fail, "staged .app unreadable"}
    end
  end

  defp as_fail(:ok), do: :ok

  defp as_fail({:miss, %Reason{} = r}), do: {:fail, %{r | text: "downloaded .app: " <> r.text}}
  defp as_fail({:miss, why}) when is_binary(why), do: {:fail, "downloaded .app: " <> why}

  defp candidates(deps, lock, except, tooling) do
    {c, s} = Enum.reduce(deps, {[], []}, &sort_candidate(&1, &2, lock, except, tooling))
    {Enum.reverse(c), Enum.reverse(s)}
  end

  defp sort_candidate(dep, {c, s}, lock, except, tooling) do
    cond do
      Match.candidate?(dep.name, lock, except, tooling) ->
        {[dep | c], s}

      dep.name in except ->
        {c, [{dep.name, "excepted"} | s]}

      Match.tooling?(Atom.to_string(dep.name)) or dep.name in (tooling || []) or
          dep.name in Match.nerves_children(lock) ->
        {c, [{dep.name, "tooling"} | s]}

      true ->
        {c, [{dep.name, "not a hex dep"} | s]}
    end
  end

  defp print(%{status: :hit} = l), do: Output.success(line(l, "HIT "))
  defp print(%{status: :miss} = l), do: Output.warning(line(l, "MISS"))
  defp print(%{status: :fail} = l), do: Output.error(line(l, "FAIL"))

  defp line(%{name: n, version: v, detail: d}, tag),
    do: "precompiled: #{n} #{v}#{pad(n, v)}  #{tag}  #{d}"

  defp pad(n, v), do: String.duplicate(" ", max(0, 34 - String.length("precompiled: #{n} #{v}")))
  defp mb(bytes), do: Float.round(bytes / 1_048_576, 1)

  defp summarize(lines, ms) do
    count = fn s -> Enum.count(lines, &(&1.status == s)) end

    %{
      hits: count.(:hit),
      misses: count.(:miss),
      fails: count.(:fail),
      bytes: Enum.sum(Enum.map(lines, & &1.bytes)),
      seconds: ms / 1000,
      lines: Enum.map(lines, &Map.drop(&1, [:bytes, :stripped, :kept, :why, :note]))
    }
  end

  # The report is a convenience artifact, not the run's result: an
  # unwritable _build degrades to a warning rather than failing the step.
  defp write_report(env, config, report) do
    dir = Path.join(env.build_lib, ".precompiled")

    json = %{
      "format" => 1,
      "built_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "context" => context(env, config),
      "hits" => report.hits,
      "misses" => report.misses,
      "fails" => report.fails,
      "bytes" => report.bytes,
      "seconds" => report.seconds,
      "lines" =>
        Enum.map(report.lines, fn l ->
          {code, args} = Map.get(l, :reason, {:internal, []})

          %{
            "name" => l.name,
            "version" => l.version,
            "status" => Atom.to_string(l.status),
            "detail" => l.detail,
            "reason_code" => Atom.to_string(code),
            "reason_args" => args
          }
        end)
    }

    case FileUtil.write_atomic(Path.join(dir, "report.json"), :json.encode(json)) do
      :ok ->
        :ok

      {:error, reason} ->
        Output.warning("precompiled: could not write report.json: #{inspect(reason)}")
        :ok
    end
  end

  # What a miss report needs to know about the build that wrote this report:
  # the toolchain it matched against and the target and Nerves system.
  defp context(env, config) do
    {elixir, otp} = Map.get(config, :toolchain)
    # `:json` encodes `nil` as the string "nil"; a host has JSON null.
    {system, system_version} = env.system || {:null, :null}

    %{
      "elixir" => elixir,
      "otp" => otp,
      "target" => env.mix_target || "host",
      "system" => system,
      "system_version" => system_version
    }
  end
end
