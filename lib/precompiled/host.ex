# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Host do
  @moduledoc """
  Install signed, verified precompiled dependency builds instead of
  compiling them.

  On by default, against the official API. In a Mix project the
  `mix precompiled.deps` task, reached through the project's
  `deps.loadpaths` alias, installs them before Mix compiles the
  dependencies; `install/2` wraps `Mix.install/2`. Every candidate
  dependency prints HIT, MISS or FAIL with a reason, and the same list lands in
  `_build/<target>_<env>/lib/.precompiled/report.json`.
  """

  alias Precompiled.{Check, Config, Env, Fetch, Install, MixShim, Output, Report}

  # What a run did: counts of hits, misses and failures, the bytes
  # installed, the time taken and one printed line per candidate.
  @typedoc false
  @type report :: %{
          hits: non_neg_integer(),
          misses: non_neg_integer(),
          fails: non_neg_integer(),
          bytes: non_neg_integer(),
          seconds: float(),
          lines: [term()]
        }

  @typedoc """
  What `report/1` did. `{:sent, id, false}` is a new report and its id (what
  retracting it needs); `{:sent, nil, true}` is one the source had already
  received. The rest: dumped, cancelled, no report to send, an invalid `contact:`,
  an error, no install project in this runtime, or reporting turned off.
  """
  @type report_outcome ::
          {:sent, String.t() | nil, boolean()}
          | :dumped
          | :cancelled
          | :no_report
          | :invalid
          | {:error, String.t() | :internal}
          | :no_install
          | :off

  # A process told to stop (supervisor shutdown, a linked :normal or
  # {:shutdown, _} exit) must stop, not turn into a source compile.
  defguardp stop?(reason)
            when reason in [:normal, :shutdown] or
                   (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :shutdown)

  # Test seams, taken only when this library is built in its own test env
  # (as Relocate's relocation_prefix): `:env`, the project to check in
  # place of the Mix project's (never memoised); `:config_fun` and
  # `:native_host`, Check's. Built as a dependency, run/1 takes no option.
  if Mix.env() == :test do
    @seams [:env, :config_fun, :native_host]
  else
    @seams []
  end

  @doc false
  # The build-time step `mix precompiled.deps` runs: check every dependency
  # Mix is about to compile and install the matching builds. `:disabled`
  # when turned off. Never raises for what happens in the run; an unknown
  # option raises ArgumentError.
  @spec run(keyword()) :: :disabled | :nothing_to_do | {:ok, report()}
  def run(opts \\ []) do
    case Enum.find(Keyword.keys(opts), &(&1 not in @seams)) do
      nil -> safe_run(opts)
      key -> raise ArgumentError, "precompiled: #{inspect(key)} is not an option of Host.run/1"
    end
  end

  defp safe_run(opts) do
    do_run(opts)
  rescue
    e -> internal_error(Exception.message(e))
  catch
    :exit, reason when stop?(reason) -> exit(reason)
    kind, reason -> internal_error(Exception.format_banner(kind, reason))
  end

  defp do_run(opts) do
    config = Config.load()

    cond do
      skipped_task?(opts, Mix.Tasks.Precompiled.Deps.top_level_task()) ->
        :disabled

      config == nil ->
        off(opts)

      true ->
        once(opts, fn ->
          Check.check(
            config,
            Keyword.get_lazy(opts, :env, &Env.MixProject.load/0),
            Keyword.take(opts, [:config_fun, :native_host])
          )
        end)
    end
  end

  # Off means compile from source: builds an earlier run installed are
  # removed, so Mix compiles them in this same run. Only when a project is
  # there to look at; a script without one has nothing installed.
  # The build lib is walked as it is; no dep is loaded.
  defp off(opts) do
    cond do
      Keyword.has_key?(opts, :env) -> _ = Check.remove_installed(Keyword.fetch!(opts, :env))
      Mix.Project.get() != nil -> _ = Check.remove_installed(build_lib())
      true -> :ok
    end

    :disabled
  end

  defp build_lib(), do: Path.join(Mix.Project.build_path(), "lib")

  @doc false
  # A Mix-project run (no :env: the task) under a top-level task that never
  # compiles deps or only inspects or undoes installs (precompiled.*) does
  # nothing, as the task itself already decides for its own call.
  @spec skipped_task?(keyword(), String.t()) :: boolean()
  def skipped_task?(opts, task),
    do: not Keyword.has_key?(opts, :env) and Mix.Tasks.Precompiled.Deps.skip?(task)

  # The alias can run this more than once in one VM (`mix precompiled.deps`
  # reenables itself for every deps.loadpaths); the second call returns the
  # first one's result without a request, but only while the build lib
  # still looks as the first run left it: `mix do clean --deps + compile`
  # deletes _build between the two, and the second call must install again.
  defp once(opts, fun) do
    if Keyword.has_key?(opts, :env) do
      fun.()
    else
      key = {__MODULE__, :ran, Mix.Project.build_path()}

      case :persistent_term.get(key, :none) do
        {result, proof} -> if proof(result) == proof, do: result, else: remember(key, fun)
        :none -> remember(key, fun)
      end
    end
  end

  defp proof(result), do: memo_proof(result, build_lib())

  defp remember(key, fun) do
    result = fun.()
    :persistent_term.put(key, {result, proof(result)})
    result
  end

  @doc false
  # What a memoised result depends on: the deps' build dirs (by name) and,
  # for every dep the run installed, its provenance file and its app file.
  @spec memo_proof(term(), Path.t()) :: {[String.t()] | :none, [boolean()]}
  def memo_proof(result, build_lib) do
    hits =
      case result do
        {:ok, %{lines: lines}} ->
          for %{status: :hit, name: name} <- lines do
            File.regular?(Fetch.provenance_path(build_lib, name)) and
              File.regular?(Path.join([build_lib, to_string(name), "ebin", "#{name}.app"]))
          end

        _ ->
          []
      end

    dirs =
      case File.ls(build_lib) do
        {:ok, names} -> Enum.sort(names)
        {:error, _} -> :none
      end

    {dirs, hits}
  end

  # The build must go on: whatever went wrong here, Mix compiles the deps.
  defp internal_error(why) do
    Precompiled.Output.warning("precompiled: internal error, compiling from source (#{why})")

    :disabled
  end

  @doc """
  `Mix.install/2` with precompiled builds: resolves `deps`, installs every
  matching build into the install project, then calls `Mix.install/2`,
  which compiles only the rest. Starts Mix first, as `Mix.install/2` does,
  so it works in a fresh runtime such as Livebook's.

  Takes `Mix.install/2`'s options plus `:except` and `:home` (see the
  Configuration guide). The source is the official API unless the
  config names another; `:source`, `:root` and `:content` are config only
  and raise `ArgumentError` here (see the Trust guide). With `PRECOMPILED=0` it is a
  plain `Mix.install/2`.

  Needs Mix on the device (`:mix` in `extra_applications`), a writable
  `MIX_INSTALL_DIR`, and Hex.
  """
  @spec install([term()], keyword()) :: :ok
  def install(deps, opts \\ []) when is_list(deps) and is_list(opts) do
    Install.ensure_mix!(MixShim.real_mix?())
    Mix.start()
    Config.config_only!(opts)
    {ours, mix_opts} = Keyword.split(opts, [:except, :home])
    Install.run(deps, mix_opts, Config.load(ours))
  end

  @doc """
  `mix precompiled.report` for `Mix.install/2` and Livebook: sends the report
  of the most recent `install/2` in this runtime's install project, after
  showing it and asking. Every install in that project overwrites the same
  report, so after two installs the second one's is sent.

  It works only after `Mix.install/2` (through `install/2`) has run in this
  runtime: the install project is known only then. After a restart, run the
  notebook's `install/2` cell again first; otherwise it returns
  `:no_install` and sends nothing.

  Options: `yes: true` skips the question, `contact:` adds a handle for
  follow-up questions (at most 100 characters), `dump: true` prints the exact
  JSON and `dump: path` writes it, sending nothing. Without `yes: true` only
  `y` or `yes` sends; anything else, and a stdin that is not interactive,
  counts as no.

  Livebook has no stdin, so there `Precompiled.Host.report()` shows the
  summary and cancels, and `Precompiled.Host.report(yes: true)` sends. A new report prints its id, the one thing needed to retract
  it; a report already received prints no id. Never raises for a reporting
  problem; returns what happened.

  Without Elixir's Mix, as on a device, also one with the `Mix` of
  `Precompiled.MixShim`, it returns `:no_install` and names
  `Precompiled.report/1`, which reports a device's last install.
  """
  @spec report(keyword()) :: report_outcome()
  def report(opts \\ []) when is_list(opts) do
    cond do
      not MixShim.real_mix?() ->
        Output.info(
          "precompiled: no Mix in this runtime; on a device, Precompiled.report/1 " <>
            "reports the last install"
        )

        :no_install

      Mix.installed?() ->
        report_installed(Config.load(), opts)

      true ->
        Output.info(
          "precompiled: no Mix.install/2 in this runtime; run Precompiled.Host.install/2 first"
        )

        :no_install
    end
  end

  defp report_installed(nil, _opts) do
    Output.info("precompiled: off; nothing to report")
    :off
  end

  defp report_installed(config, opts) do
    dir = Mix.install_project_dir()
    env = Atom.to_string(Mix.env())

    Report.run(
      %{
        build_lib: Path.join([dir, "_build", env, "lib"]),
        lock: Mix.Dep.Lock.read(Path.join(dir, "mix.lock")),
        config: config,
        project_dir: dir,
        env: env,
        target: "host",
        app: if(Mix.Project.get() != nil, do: Mix.Project.config()[:app])
      },
      yes: Keyword.get(opts, :yes, false),
      contact: Keyword.get(opts, :contact),
      dump: report_dump(Keyword.get(opts, :dump))
    )
  end

  defp report_dump(true), do: :stdout
  defp report_dump(path) when is_binary(path), do: path
  defp report_dump(_), do: nil
end
