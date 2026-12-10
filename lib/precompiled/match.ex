# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Match do
  @moduledoc false
  # The key: when a precompiled build may stand in for a local compile. Pure
  # functions over the project's lock, the manifest entry and the toolchain,
  # so every rule is testable without a network or a build.

  alias Precompiled.{ForeignPriv, HostNative, OtpFloor, Reason}

  @typep reason :: Reason.t()

  @tooling_prefixes ["nerves_system_", "nerves_toolchain_"]
  # precompiled itself: the client must never install a portal build
  # of itself.
  @tooling_names ["nerves", "nerves_system_br", "nerves_bootstrap", "precompiled"]

  @type ctx :: %{
          optional(:manager) => String.t() | nil,
          optional(:overrides) => [atom()],
          optional(:build_method_unknown) => String.t() | nil,
          # The batch's systems table (Fetch.systems/2), nil without one.
          optional(:systems) => map() | nil,
          # The environment a compile here sees (System.get_env/1 when absent).
          optional(:getenv) => (String.t() -> String.t() | nil),
          # The same, for the machine's settings every compile sees: the
          # global rebar3 config, ERL_COMPILER_OPTIONS, ERL_*FLAGS, .erlang.
          optional(:machine_env) => (String.t() -> String.t() | nil),
          # The options this VM's Elixir compiles with (tests); default
          # Precompiled.ErlCompilerEnv.elixir_cached/0.
          optional(:elixir_compiler_options) => (-> term()),
          optional(:compile_order) => Precompiled.Env.compile_order() | nil,
          # The package's transitive deps as Mix loads them in the current
          # env (Env.closure/2), nil when unknown: then no build matches.
          optional(:env_closure) => [atom()] | nil,
          # Where Mix loads each dep from (Env.dep_sources/0), nil or absent
          # when unknown: then no build that names a dependency matches.
          optional(:dep_sources) => Precompiled.Env.dep_sources() | nil,
          optional(:user_config) => (String.t(), String.t() -> term()),
          # The project's whole config of an app (CompileInputs.user_config_all/1).
          optional(:user_config_all) => (String.t() -> term()),
          # With the host_native opt-in on a host project, this machine
          # (Precompiled.HostNative.host/0) and its deps dir; nil or absent
          # otherwise, and no host-native build is read.
          optional(:host_native) => map() | nil,
          # 0.10.0: what this project holds, for a build's probe items
          # (Precompiled.ProbeInputs.view/3); nil when unknown, and then
          # every probe item misses.
          optional(:probe) => map() | nil,
          # The full OTP release a compile here runs (OtpFloor.running/0),
          # nil when unreadable; Check always sets it. Absent (tests), the
          # major in `otp` stands in, below every compiler floor.
          optional(:otp_full) => String.t() | nil,
          # The compiler floors (OtpFloor.floors/1 of the batch's); absent
          # or nil, the shipped ones.
          optional(:otp_floors) => %{String.t() => String.t()} | nil,
          name: String.t(),
          version: String.t(),
          lock_entry: tuple(),
          lock: map(),
          system: {String.t(), String.t()},
          elixir: String.t(),
          otp: String.t(),
          dep_env: String.t(),
          config: (String.t(), [String.t()] -> {:ok, term()} | :error),
          prefer: String.t() | nil
        }

  @spec candidate?(atom(), map(), [atom()], [atom()] | nil) :: boolean()
  def candidate?(dep, lock, except, tooling \\ nil) do
    name = Atom.to_string(dep)

    with true <- Map.has_key?(lock, dep),
         true <- hex?(lock[dep]),
         false <- dep in except,
         false <- tooling?(name),
         false <- dep in (tooling || []),
         false <- dep in nerves_children(lock) do
      true
    else
      _ -> false
    end
  end

  @spec tooling?(String.t()) :: boolean()
  def tooling?(name),
    do: name in @tooling_names or Enum.any?(@tooling_prefixes, &String.starts_with?(name, &1))

  @doc "Lock-closure children of `nerves`; nerves_bootstrap recompiles them whenever it compiles nerves."
  @spec nerves_children(map()) :: [atom()]
  def nerves_children(lock) do
    closure([:nerves], lock, MapSet.new()) |> MapSet.delete(:nerves) |> MapSet.to_list()
  end

  defp closure([], _lock, seen), do: seen

  defp closure([app | rest], lock, seen) do
    if MapSet.member?(seen, app) do
      closure(rest, lock, seen)
    else
      closure(children(lock[app], lock) ++ rest, lock, MapSet.put(seen, app))
    end
  end

  defp children({:hex, _, _, _, _, deps, _, _}, lock),
    do: for({d, _, _} <- deps, Map.has_key?(lock, d), do: d)

  defp children(_, _), do: []

  defp hex?({:hex, _, _, _, _, _, _, outer}) when is_binary(outer), do: true
  defp hex?(_), do: false

  @spec select(map(), ctx()) :: {:ok, map(), String.t()} | {:miss, String.t()}
  def select(manifest, ctx), do: manifest |> select_reason(ctx) |> Reason.textual()

  @doc """
  `select/2` with the reason of a miss as a reason struct: the code
  and arguments a miss report sends, beside the text the line prints.
  """
  @spec select_reason(map(), ctx()) :: {:ok, map(), String.t()} | {:miss, reason()}
  def select_reason(manifest, ctx) do
    mode = Precompiled.ErlCompilerEnv.options(machine_env(ctx), elixir_compiler_options(ctx))
    entries = version_entries(manifest, ctx.version)

    Enum.reduce_while(
      [:host_native, :foreign, :relocated],
      select_regular(entries, mode, ctx),
      fn
        _kind, {:ok, _, _} = hit ->
          {:halt, hit}

        kind, {:miss, prior} = miss ->
          case tier(entries, kind, mode, ctx) do
            [] -> {:cont, miss}
            builds -> {:cont, judge(builds, kind, ctx, prior)}
          end
      end
    )
  end

  @doc false
  # A version's builds (format 3: one list per version, every kind), [] for
  # a version the manifest does not hold. The device's rules read it too.
  @spec version_entries(map(), String.t()) :: list()
  def version_entries(%{"versions" => versions}, version) when is_map(versions) do
    case versions do
      %{^version => %{"builds" => builds}} when is_list(builds) -> builds
      _ -> []
    end
  end

  def version_entries(_manifest, _version), do: []

  @doc false
  # An entry's kind, from its own fields alone. Each marker counts once:
  #
  #   - host-native: `target` is "host_native"
  #   - foreign: a non-empty `foreign_priv` list (a writer's archives in
  #     kino's priv), or a string `build.foreign_priv_target` (kino's own)
  #   - relocated: a `relocation` object
  #
  # None is a regular entry; two or more, or a marker of another type (a
  # `relocation` that is no object, a `foreign_priv` that is neither null,
  # [] nor a non-empty list, a `foreign_priv_target` that is no string),
  # a `closure_only` that is no boolean, or a `build` that is no object,
  # make it malformed: never selected. So does `target` "host": the name a
  # host project's system has, which no build is made for and which the
  # regular target rule would match on a host (a host-native build names
  # "host_native"). A `target` that is no string is regular, and the
  # target rule makes it a miss. A tier's rules check the
  # other kinds' fields again (ForeignPriv.none_reason/1, unrelocated/1,
  # the target rules), so an entry passes only the rules of its own kind.
  @spec kind(term()) :: :regular | :host_native | :foreign | :relocated | :malformed
  def kind(%{"build" => %{} = b} = entry) do
    with true <- entry["target"] != "host",
         true <- closure_only_ok?(entry),
         {:ok, foreign?} <- foreign_marker(entry, b),
         {:ok, relocated?} <- relocation_marker(entry) do
      markers =
        for {kind, true} <- [
              host_native: entry["target"] == "host_native",
              foreign: foreign?,
              relocated: relocated?
            ],
            do: kind

      case markers do
        [] -> :regular
        [kind] -> kind
        _ -> :malformed
      end
    else
      _ -> :malformed
    end
  end

  def kind(_entry), do: :malformed

  defp closure_only_ok?(entry) do
    case Map.fetch(entry, "closure_only") do
      :error -> true
      {:ok, flag} -> is_boolean(flag)
    end
  end

  defp foreign_marker(entry, b) do
    entries =
      case Map.get(entry, "foreign_priv") do
        empty when empty in [nil, []] -> {:ok, false}
        [_ | _] -> {:ok, true}
        _ -> :error
      end

    target =
      case Map.fetch(b, "foreign_priv_target") do
        :error -> {:ok, false}
        {:ok, t} when is_binary(t) -> {:ok, true}
        {:ok, _} -> :error
      end

    with {:ok, e} <- entries, {:ok, t} <- target, do: {:ok, e or t}
  end

  defp relocation_marker(entry) do
    case Map.fetch(entry, "relocation") do
      :error -> {:ok, false}
      {:ok, %{}} -> {:ok, true}
      {:ok, _} -> :error
    end
  end

  # The entries of one kind a project may take, in list order (a stable
  # filter), read in this order, each only when every earlier one missed:
  #
  #   - regular: with ERL_COMPILER_OPTIONS exactly `[deterministic]`
  #     (`mode` :deterministic) only siblings, the builds compiled with
  #     that option (`build.erl_compiler_options`, deterministic_ok/2
  #     judges its value), and otherwise only builds without it;
  #   - host-native (#85): builds made for a Linux glibc triple, read on a
  #     host project that is no Nerves target (ctx.host_native, set by
  #     Check unless the project set host_native: false), never on a
  #     device. 1.0.0: without the opt-in (host_native: true) only
  #     exact-origin builds (exact: true), whose files are the bytes the
  #     project's own compile would extract; with it, all. In either mode:
  #     its rules judge a sibling as any other build;
  #   - foreign (0.8.0): a writer whose compile packs Kino.JS assets into
  #     kino's priv, and kino's own builds, siblings by mode as regular;
  #   - relocated (0.9.0): builds whose beams hold their builder's paths;
  #     never in deterministic mode (a relocated build has no sibling).
  #
  # A closure-only build (`closure_only`: world builds, made with optional
  # deps added at every depth of the package's closure; pinned builds;
  # firmware builds without optional deps) is safe only under
  # closure_ok/4's full equality with the env's closure, so it is read only
  # when `env_closure` is a list. With it nil (no tree read) every build
  # misses on the closure rule (closure_unknown); a closure-only build is
  # not even read then, so a version of those alone keeps its not-built
  # reason. The device layer never reads one (Precompiled.Device.Rules).
  defp tier(entries, kind, mode, ctx),
    do:
      Enum.filter(
        entries,
        &(kind(&1) == kind and mode_ok?(&1, kind, mode) and closure_gate?(&1, ctx) and
            gate?(&1, kind, ctx))
      )

  defp mode_ok?(_entry, :host_native, _mode), do: true

  defp mode_ok?(entry, :relocated, mode),
    do: mode != :deterministic and not sibling?(entry)

  defp mode_ok?(entry, _kind, mode), do: sibling?(entry) == (mode == :deterministic)

  @doc false
  # A deterministic sibling: built with ERL_COMPILER_OPTIONS
  # (`build.erl_compiler_options` present and not null), whose value
  # deterministic_ok/2 judges. The device's rules read none.
  @spec sibling?(term()) :: boolean()
  def sibling?(%{"build" => %{} = b}), do: b["erl_compiler_options"] != nil
  def sibling?(_entry), do: false

  defp closure_gate?(entry, ctx),
    do: entry["closure_only"] != true or is_list(Map.get(ctx, :env_closure))

  defp gate?(entry, :host_native, %{host_native: %{} = host, system: {"host", ""}}),
    do: Map.get(host, :opt_in) == true or HostNative.exact?(entry["build"])

  defp gate?(_entry, :host_native, _ctx), do: false
  defp gate?(_entry, _kind, _ctx), do: true

  # The regular builds: a passing one, picked by pick/2; none to judge is
  # not_built/3; when none passes, the build that came furthest explains it.
  defp select_regular(entries, mode, ctx) do
    {system, system_version} = ctx.system

    case tier(entries, :regular, mode, ctx) do
      [] ->
        {:miss, not_built(entries, ctx, mode)}

      builds ->
        results = Enum.map(builds, &{&1, check(&1, ctx, rules_of(:regular))})

        case Enum.filter(results, &match?({_, {:ok, _}}, &1)) do
          [] -> {:miss, furthest_reason(results, system, system_version, ctx)}
          ok -> pick(ok, ctx)
        end
    end
  end

  # No build to judge: in deterministic mode, of a version built without
  # the option, the reason says what is missing.
  defp not_built(entries, ctx, :deterministic) do
    if tier(entries, :regular, :none, ctx) == [],
      do: not_built(entries, ctx, :none),
      else:
        Reason.new(
          :deterministic_not_built,
          [ctx.version],
          "no ERL_COMPILER_OPTIONS=deterministic build of #{ctx.version} yet"
        )
  end

  defp not_built(_entries, ctx, _mode),
    do: Reason.new(:not_built_version, [ctx.version], "not built for #{ctx.version}")

  # A later tier's builds: a passing one, picked as a regular one is. When
  # none passes, the miss so far stands unless it only said that no build
  # was made for this system or version: then the build of this tier that
  # came furthest explains it.
  defp judge(builds, kind, ctx, prior) do
    results = Enum.map(builds, &{&1, check(&1, ctx, rules_of(kind))})

    case Enum.filter(results, &match?({_, {:ok, _}}, &1)) do
      [] ->
        if prior.code in [:not_built_target, :not_built_version],
          do: {:miss, closest(results, ctx)},
          else: {:miss, prior}

      ok ->
        pick(ok, ctx)
    end
  end

  # Of the passing builds, those made for the release closest to the
  # project's (nearest_release/2), then the best ranked (rank/2).
  defp pick(ok, ctx) do
    {_system, system_version} = ctx.system

    {build, _} =
      ok |> nearest_release(system_version) |> Enum.min_by(fn {b, _} -> rank(b, ctx) end)

    {:ok, build, build["target"]}
  end

  defp rules_of(:regular), do: &regular_rules/2
  defp rules_of(:host_native), do: fn b, c -> host_native_rules(b, c, c.host_native) end
  defp rules_of(:foreign), do: &foreign_rules/2
  defp rules_of(:relocated), do: &relocated_rules/2

  # The build of `results` (all misses) that passed the most rules, the
  # first listed of a tie, named in the reason's `closest`.
  defp closest(results, ctx) do
    best = results |> Enum.map(fn {_, {:miss, _, n}} -> n end) |> Enum.max()
    {build, {:miss, reason, _}} = Enum.find(results, fn {_, {:miss, _, n}} -> n == best end)
    %{reason | closest: describe(build, ctx)}
  end

  # Every regular rule, no foreign entries, then the relocation's own
  # (Precompiled.Relocate.reason/2).
  defp relocated_rules(build, ctx),
    do:
      rules(build, ctx) ++
        [
          fn -> ForeignPriv.none_reason(build) end,
          fn ->
            case Precompiled.Relocate.reason(build, ctx) do
              nil -> :ok
              reason -> {:miss, reason}
            end
          end
        ]

  # Every regular rule, then, for a build with entries, the rule it was
  # judged by and V1-V4 (Precompiled.ForeignPriv). A build without entries
  # is a foreign build only as kino's own (kept out of every other tier so
  # no client before 0.8.0 installed kino): ForeignPriv.own_reason/2.
  defp foreign_rules(build, ctx) do
    if ForeignPriv.none?(build),
      do:
        rules(build, ctx) ++
          [fn -> ForeignPriv.own_reason(build, ctx.name) end, fn -> unrelocated(build) end],
      else:
        rules(build, ctx) ++
          [
            fn -> ForeignPriv.writer_reason(ctx.name) end,
            fn -> ForeignPriv.rule_reason(build) end,
            fn -> ForeignPriv.entries_reason(build) end,
            fn -> unrelocated(build) end
          ]
  end

  # The passing builds made for the release closest to the project's: the
  # exact release (and pure_elixir and host_native builds, which have
  # none), else the highest release below it, else the lowest above it,
  # else one whose release does not parse, in manifest order. Builds for
  # another release pass only through cross_release/4, so without one this
  # keeps them all. `ok` is a list of `{build, result}` pairs; the device's
  # rules use it too.
  @doc false
  @spec nearest_release([{map(), term()}, ...], term()) :: [{map(), term()}, ...]
  def nearest_release(ok, project) do
    keyed = ok |> Enum.with_index() |> Enum.map(fn {r, i} -> {release_key(r, project, i), r} end)
    {best, _} = Enum.min_by(keyed, &elem(&1, 0), &key_le?/2)
    for {key, r} <- keyed, key_eq?(key, best), do: r
  end

  # A host-native build has no release of a system (it is made for a
  # triple), as a pure_elixir build: every one is kept, and rank/2 decides.
  defp release_key({%{"target" => t}, _}, _project, _i) when t in ["pure_elixir", "host_native"],
    do: {0, nil}

  defp release_key({build, _}, project, i) do
    built = (build["build"] || %{})["system_version"]

    with false <- built == project,
         {:ok, b} <- parse_version(built),
         {:ok, p} <- parse_version(project) do
      if Version.compare(b, p) == :lt, do: {1, b}, else: {2, b}
    else
      true -> {0, nil}
      _ -> {3, i}
    end
  end

  defp key_le?({g, a}, {g, b}) when g in [1, 2] do
    order = Version.compare(a, b)
    if g == 1, do: order != :lt, else: order != :gt
  end

  defp key_le?(a, b), do: a <= b

  defp key_eq?({g, a}, {g, b}) when g in [1, 2], do: Version.compare(a, b) == :eq
  defp key_eq?(a, b), do: a == b

  @doc """
  The identity of a build's bytes: sha256 over its files' path, sha256 and
  mode, in path order. Two manifest entries with the same hash install the
  same files. nil for an entry with a malformed file list, or a path with a
  NUL or newline, which could pass one file off as another's line.

  A build's `foreign_priv` entries (0.8.0), when it has any, are hashed
  after its own files, apart from them; an entry without any hashes as it
  did before. So is a relocated build's `relocation` record (0.9.0).
  """
  @spec files_hash(map()) :: String.t() | nil
  def files_hash(entry) do
    lines =
      ((entry["ebin"] || []) ++ (entry["priv"] || []))
      |> Enum.map(&file_line/1)
      |> Enum.sort()

    # 0.8.0: the archives a build places into kino's priv. An entry without
    # any hashes as it always did, so no install is redone for it.
    foreign = entry |> ForeignPriv.entries() |> Enum.map(&file_line/1) |> Enum.sort()
    data = if foreign == [], do: lines, else: [lines, "foreign_priv\n", foreign]
    # 0.9.0: a relocated entry's record is part of what it installs.
    data =
      if is_map(entry["relocation"]),
        do: [data, "relocation\n", relocation_line(entry)],
        else: data

    Base.encode16(:crypto.hash(:sha256, data), case: :lower)
  rescue
    _ -> nil
  end

  # The record as a term in the external format, deterministic for equal
  # records whatever the JSON key order.
  defp relocation_line(entry),
    do: :erlang.term_to_binary(entry["relocation"], [:deterministic])

  defp file_line(%{"path" => p, "sha256" => s, "mode" => m})
       when is_binary(p) and is_binary(s) and is_integer(m) do
    if String.contains?(p, [<<0>>, "\n"]) or String.contains?(s, [<<0>>, "\n"]),
      do: raise(ArgumentError, "unsafe file entry")

    IO.iodata_to_binary([p, 0, s, 0, Integer.to_string(m), ?\n])
  end

  # Smaller is better: the build already installed (when it still passes),
  # then exact Elixir patch, the closest older patch, pure_elixir before a
  # system build, and the newest run (run ids sort newest-first by
  # inverting the string). The installed build is only preferred among
  # builds that pass every rule; it is never a reason to pass.
  defp rank(build, ctx) do
    {_, _, built_patch} = parse3(build["build"]["elixir"])
    {_, _, run_patch} = parse3(ctx.elixir)
    pure = if build["target"] == "pure_elixir", do: 0, else: 1
    prefer = Map.get(ctx, :prefer)
    installed = if is_binary(prefer) and files_hash(build) == prefer, do: 0, else: 1
    {installed, run_patch - built_patch, pure, inverted(build["build"]["run_id"])}
  end

  # Negated bytes plus a trailing 1 make a larger id compare smaller,
  # including an id that extends another ("ab" < "abc" gives abc first).
  # A missing run id ranks after every real one.
  @doc false
  @spec inverted(term()) :: [integer()]
  def inverted(id) when is_binary(id), do: for(<<c <- id>>, do: -c) ++ [1]
  def inverted(_), do: [2]

  # When every build missed on its target and none is pure_elixir or for
  # this system, the version simply was not built here: the reason names
  # the project's system and release and, for a Nerves project, the
  # systems the version was built for (built_elsewhere/2). Otherwise the
  # build that passed the most rules explains the miss best (of a tie, the
  # one made on the release closest to the project's, as nearest_release/2
  # picks a hit; then the first listed), and a build for another system
  # never explains it. That build
  # is named in the reason's `closest` (describe/2).
  defp furthest_reason(results, system, system_version, ctx) do
    case Enum.reject(results, &foreign?(&1, system)) do
      [] when system == "host" ->
        not_built_for(system, system_version)

      [] ->
        system
        |> not_built_for(system_version)
        |> built_elsewhere(Enum.map(results, fn {build, _} -> build["target"] end))

      own ->
        best = own |> Enum.map(fn {_, {:miss, _, n}} -> n end) |> Enum.max()

        {build, {:miss, reason, _}} =
          own
          |> Enum.filter(fn {_, {:miss, _, n}} -> n == best end)
          |> nearest_release(system_version)
          |> hd()

        %{reason | closest: describe(build, ctx)}
    end
  end

  @doc """
  Names a build for a HIT or MISS line: the first 12 characters of its
  files hash (`files_hash/1`), then, where known, its variant, its
  toolchain, its system and release, and how its closure differs from the
  one Mix compiles the package with here, as in
  `"3f2a9c01b7de: without, Elixir 1.18.4/OTP 27, closure -decimal"`.

  The variant is a world build's own (`world_phx`), else `with` or
  `without` the package's optional deps, for a package that declares any.
  In the closure, `+name` is a dep the build was made with that Mix leaves
  out here, `-name` one Mix compiles it with that the build lacks.

  Only manifest values and dependency names are printed, each reduced to
  the characters a reason argument may hold (letters, digits and
  `_ . + : -`; anything else prints as `?`); nothing from the environment
  is read. Never raises.
  """
  @spec describe(map(), map()) :: String.t()
  def describe(entry, ctx) do
    b = if is_map(entry["build"]), do: entry["build"], else: %{}

    parts =
      [
        variant_label(b, ctx),
        toolchain_label(b),
        target_label(entry["target"], b),
        closure_label(b["deps"], ctx)
      ]
      |> Enum.reject(&is_nil/1)

    id = short_hash(entry)
    if parts == [], do: id, else: id <> ": " <> Enum.join(parts, ", ")
  rescue
    _ -> "?"
  catch
    _, _ -> "?"
  end

  defp short_hash(entry) do
    case files_hash(entry) do
      hash when is_binary(hash) -> binary_part(hash, 0, 12)
      nil -> "?"
    end
  end

  defp label(v) when is_binary(v), do: v |> List.wrap() |> Reason.clean_args() |> hd()
  defp label(_v), do: "?"

  defp variant_label(%{"variant" => v}, _ctx) when not is_nil(v), do: label(v)

  defp variant_label(%{"deps" => deps}, ctx) when is_map(deps) do
    case optional_deps(Map.get(ctx, :lock_entry)) do
      [] ->
        nil

      optional ->
        if Enum.any?(optional, &Map.has_key?(deps, &1)), do: "with", else: "without"
    end
  end

  defp variant_label(_b, _ctx), do: nil

  defp optional_deps({:hex, _, _, _, _, declared, _, _}) when is_list(declared) do
    for {name, _req, opts} <- declared,
        is_list(opts),
        opts[:optional] == true,
        do: Atom.to_string(name)
  end

  defp optional_deps(_lock_entry), do: []

  defp toolchain_label(%{"elixir" => e, "otp" => o}) when not is_nil(e) and not is_nil(o),
    do: "Elixir #{label(e)}/OTP #{label(o)}"

  defp toolchain_label(_b), do: nil

  defp target_label("pure_elixir", _b), do: nil

  defp target_label("host_native", %{"triple" => t}) when is_binary(t),
    do: "host_native #{label(t)}"

  defp target_label(t, b) when is_binary(t) do
    case b["system_version"] do
      nil -> label(t)
      v -> "#{label(t)} #{label(v)}"
    end
  end

  defp target_label(_t, _b), do: nil

  # The two sides closure_ok/4 compares: the build's deps and the env's
  # closure. Where no tree was read the closure is unknown, so no
  # difference is named (the lock cannot stand in for it, closure_ok/4).
  defp closure_label(deps, %{env_closure: closure}) when is_map(deps) and is_list(closure) do
    built = deps |> Map.keys() |> MapSet.new()
    wanted = MapSet.new(closure, &Atom.to_string/1)

    case signed(MapSet.difference(built, wanted), "+") ++
           signed(MapSet.difference(wanted, built), "-") do
      [] -> nil
      names -> "closure " <> Enum.join(names, " ")
    end
  end

  defp closure_label(_deps, _ctx), do: nil

  @max_closure_names 3

  defp signed(set, sign) do
    {shown, rest} = set |> Enum.sort() |> Enum.split(@max_closure_names)
    names = Enum.map(shown, &(sign <> label(&1)))
    if rest == [], do: names, else: names ++ ["#{sign}#{length(rest)} more"]
  end

  defp foreign?({%{"target" => t}, {:miss, _, 0}}, system),
    do: t not in ["pure_elixir", system]

  defp foreign?(_, _), do: false

  defp check(build, ctx, rules_of) do
    build
    |> rules_of.(ctx)
    |> Enum.reduce_while({:ok, 0}, fn rule, {:ok, n} ->
      case rule.() do
        :ok -> {:cont, {:ok, n + 1}}
        {:miss, reason} -> {:halt, {:miss, reason, n}}
      end
    end)
  catch
    # Catches everything: a rule that fails on an odd manifest entry makes
    # that build a miss, so the dependency compiles from source instead.
    _, _ -> {:miss, Reason.new(:malformed_entry, [], "malformed entry"), 0}
  end

  defp rules(build, ctx) do
    b = build["build"] || %{}
    [fn -> target_reason(build["target"], b, ctx.system, ctx) end | build_rules(build, b, ctx)]
  end

  # A regular build must carry no foreign entries: Phase A installs it
  # without placing any archive (0.8.0). kind/1 already sends a build with
  # entries to the foreign tier; this keeps the rule for any other way in.
  defp regular_rules(build, ctx),
    do:
      rules(build, ctx) ++
        [fn -> ForeignPriv.none_reason(build) end, fn -> unrelocated(build) end]

  # 0.9.0: a relocation record belongs to a relocated build only, judged
  # in its own tier, where Precompiled.Relocate.reason/2 checks it; in any
  # other tier the build is malformed, and never installed as a byte copy
  # or rewritten without those checks.
  defp unrelocated(%{"relocation" => _}), do: malformed()
  defp unrelocated(_build), do: :ok

  # A host-native build passes the rules of any host build, with the
  # triple in place of the target, and then its own: its compile inputs
  # recorded (nil passes compile_inputs_ok/3 for a build from before 0.6.0,
  # but a host-native build's library is picked by env the tool reads, the
  # TARGET_* overrides and a force-build variable, which the list holds and
  # no source scan of the package sees), the OTP release no
  # newer than this one, the NIF version no newer than this VM's, every
  # needed library and symbol version here, and every downloaded library's
  # archive pinned by the package's checksum file.
  #
  # 1.0.0, an exact-origin build: its record first (HostNative.exact_reason/1),
  # its NIF version equal to this VM's, and its system_info items (the raw
  # system_architecture and NIF version the downloader read) equal to this
  # host's, byte for byte, with every other rule as above.
  defp host_native_rules(build, ctx, host) do
    b = build["build"] || %{}
    ctx = Map.put(ctx, :system_info, HostNative.system_info(host))

    nif =
      if HostNative.exact?(b),
        do: [
          fn -> HostNative.exact_reason(b) end,
          fn -> HostNative.nif_exact_reason(b["nif_version"], host.nif_version) end
        ],
        else: []

    [fn -> HostNative.triple_reason(build["target"], b, host) end] ++
      nif ++
      build_rules(build, b, ctx) ++
      [
        fn -> present_reason(b, "compile_inputs") end,
        fn -> otp_full_reason(b["otp_full"], host.otp_full, ctx) end,
        fn -> HostNative.nif_reason(b["nif_version"], host.nif_version) end,
        fn -> HostNative.needs_reason(b, host) end,
        fn -> HostNative.origins_reason(b["origins"], host.deps_path, ctx.name) end,
        fn -> ForeignPriv.none_reason(build) end,
        fn -> unrelocated(build) end
      ]
  end

  defp malformed(), do: {:miss, Reason.new(:malformed_entry, [], "malformed entry")}

  # otp_minor/3 against this machine's own release, said as such.
  defp otp_full_reason(built, running, ctx) when is_binary(built) do
    case otp_minor(built, running, otp_floors(ctx)) do
      {:miss, %Reason{code: :toolchain_otp_minor} = r} ->
        {:miss, %{r | text: "built on OTP #{built}, running #{running || "?"}"}}

      other ->
        other
    end
  end

  defp otp_full_reason(_built, _running, _ctx), do: malformed()

  # Every rule but the target's, which decides what a build was made for.
  defp build_rules(build, b, ctx) do
    {:hex, _, _, _, _, _, _, outer} = ctx.lock_entry

    [
      fn -> build_method_ok(b, ctx) end,
      fn -> rebar3_global_ok(b, ctx) end,
      fn -> Precompiled.ErlCompilerEnv.check(machine_env(ctx), elixir_compiler_options(ctx)) end,
      fn -> deterministic_ok(b, ctx) end,
      fn -> compile_inputs_ok(build["target"], b, ctx) end,
      fn -> toolchain_reason(b) end,
      fn -> elixir_reason(b["elixir"], ctx.elixir) end,
      fn ->
        with :ok <- otp_reason(b["otp"], ctx.otp), do: compiler_reason(build, ctx)
      end,
      fn -> dep_env_reason(b["dep_env"], ctx.dep_env) end,
      fn -> present_reason(b, "package_checksum") end,
      fn ->
        if b["package_checksum"] == outer,
          do: :ok,
          else:
            {:miss, Reason.new(:checksum_differs, [], "package checksum differs from mix.lock")}
      end,
      fn -> present_reason(b, "deps") end,
      fn -> deps_ok(b["deps"], ctx.lock) end,
      fn -> closure_ok(ctx.lock_entry, b["deps"], ctx.lock, Map.get(ctx, :env_closure)) end,
      fn -> sources_ok(ctx, b["deps"]) end,
      fn -> present_reason(b, "compile_env") end,
      fn -> compile_env_reason(b["compile_env"], ctx.config) end,
      fn ->
        Precompiled.CompileInputs.host(
          b["compile_inputs"],
          Map.get(ctx, :getenv, &System.get_env/1),
          Map.merge(
            %{
              compile_order: Map.get(ctx, :compile_order),
              user_config: Map.get(ctx, :user_config, &Precompiled.CompileInputs.user_config/2)
            },
            Map.take(ctx, [
              :rebar3_arch,
              :endian,
              :os_type,
              :mix_target,
              :user_config_all,
              :system_info
            ])
            |> Map.put(
              :probe,
              &Precompiled.ProbeInputs.check(&1, b["deps"], ctx.name, Map.get(ctx, :probe))
            )
          )
        )
      end
    ]
  end

  # Rule 3's second half, the compiler floor (Precompiled.OtpFloor): the
  # release that compiled the build against the one a compile here runs.
  defp compiler_reason(build, ctx),
    do:
      OtpFloor.check(
        OtpFloor.built(build),
        Map.get(ctx, :otp_full, ctx.otp),
        ctx.otp,
        otp_floors(ctx)
      )

  @doc false
  # The compiler floors a ctx carries (`otp_floors`), else the shipped
  # ones. The device's rules read them too.
  @spec otp_floors(map()) :: %{String.t() => String.t()}
  def otp_floors(ctx), do: Map.get(ctx, :otp_floors) || OtpFloor.builtin()

  # Rules 1 to 5 are shared with the device layer (Precompiled.Device.Rules), so both print the same text.
  @doc false
  @spec target_ok(String.t(), term(), {String.t(), term()}) :: :ok | {:miss, String.t()}
  def target_ok(t, built, system), do: t |> target_reason(built, system) |> Reason.textual()

  # On the host a build for another release of the same system may still
  # stand in: one with no native code unless its sources read the system at
  # compile time, and a portable native one whose toolchain, OTP and needed
  # libraries the project's release (in the batch's systems table) provides.
  # Anything else is judged exactly as before: the exact release only. The
  # device's rules call this too, with the same systems table.
  @doc false
  @spec target_reason(term(), map(), term(), map()) :: :ok | {:miss, reason()}
  def target_reason(t, b, {t, project} = system, ctx) when t != "pure_elixir" do
    if b["system_version"] == project,
      do: :ok,
      else: cross_release(t, b, system, ctx)
  end

  def target_reason(t, b, system, _ctx), do: target_reason(t, b["system_version"], system)

  defp cross_release(t, b, {t, project}, ctx) do
    cond do
      b["native"] == false ->
        # No scan result (reads nil) is accepted, as compile_inputs_ok/3 does.
        if match?(%{system: true}, Map.get(ctx, :reads)),
          do: {:miss, Reason.new(:system_bound_compile, [])},
          else: :ok

      b["native"] == true and b["portable"] == true and is_map(ctx[:systems]) ->
        abi_match(t, b, project, ctx.systems, otp_floors(ctx))

      true ->
        target_reason(t, b["system_version"], {t, project})
    end
  end

  # A release the portal knows only from Hex (its toolchain requirement's
  # series, no OTP or library table yet) is not known well enough to judge,
  # whatever its series: unknown, before the series and OTP are compared.
  defp abi_match(t, b, project, systems, floors) do
    case get_in(systems, [t, project]) do
      %{"otp" => otp, "libs" => libs} = proj when not is_nil(otp) and not is_nil(libs) ->
        with :ok <- same_series(t, b, project, proj),
             :ok <- otp_minor(b["otp_full"], proj["otp"], floors) do
          libs(b, proj, t, project)
        end

      _ ->
        {:miss, Reason.new(:system_unknown, [t, project])}
    end
  end

  defp same_series(t, b, project, proj) do
    {built_pkg, built_series} = toolchain_series(b["toolchain"])
    proj_pkg = get_in(proj, ["toolchain", "package"])
    proj_series = get_in(proj, ["toolchain", "series"])

    if is_binary(built_pkg) and built_pkg == proj_pkg and is_binary(built_series) and
         built_series == proj_series,
       do: :ok,
       else:
         {:miss,
          Reason.new(:system_version_abi, [
            t,
            b["system_version"],
            built_series || "?",
            project,
            proj_series || "?"
          ])}
  end

  defp toolchain_series(%{"package" => pkg, "version" => v}) when is_binary(v),
    do: {pkg, Precompiled.Elf.series_from_version(v)}

  defp toolchain_series(%{"package" => pkg}), do: {pkg, nil}
  defp toolchain_series(_), do: {nil, nil}

  # The OTP the build was made on must be the release's major, at or below
  # its version: newer OTP releases load older code, not the reverse. OTP
  # maintenance releases have four parts (27.3.4.1), so versions compare as
  # integer lists padded with zeros to the same length. Not across a
  # compiler floor (Precompiled.OtpFloor): a build made before the floor
  # of its major misses on a release at or after it.
  defp otp_minor(built, running, floors) do
    with {:ok, [bmaj | _] = b} <- otp_parts(built),
         {:ok, [rmaj | _] = r} <- otp_parts(running),
         true <- bmaj == rmaj,
         {b, r} = pad(b, r),
         true <- b <= r do
      OtpFloor.check(built, running, bmaj, floors)
    else
      _ -> {:miss, Reason.new(:toolchain_otp_minor, [built || "?", running || "?"])}
    end
  end

  defp otp_parts(v) when is_binary(v) do
    parts = String.split(v, ".")

    if Enum.all?(parts, &(&1 =~ ~r/\A\d+\z/)),
      do: {:ok, Enum.map(parts, &String.to_integer/1)},
      else: :error
  end

  defp otp_parts(_), do: :error

  defp pad(a, b) do
    n = max(length(a), length(b))
    {a ++ List.duplicate(0, n - length(a)), b ++ List.duplicate(0, n - length(b))}
  end

  # A release without a library table is not known well enough to judge.
  # A native build with no ELF facts says nothing about the libraries it
  # needs, so it cannot be judged against another release either: a miss,
  # as for any other field a build predates. An empty `needs` is a fact (it
  # needs nothing) and passes.
  defp libs(b, proj, t, project) do
    case {proj, b["elf"]} do
      {%{"libs" => libs}, %{} = elf} when is_map(libs) -> needs_met(elf["needs"] || %{}, libs)
      {%{"libs" => libs}, _} when is_map(libs) -> {:miss, Reason.new(:build_predates, ["elf"])}
      _ -> {:miss, Reason.new(:system_unknown, [t, project])}
    end
  end

  defp needs_met(needs, libs) do
    Enum.reduce_while(needs, :ok, fn {soname, versions}, :ok ->
      case Map.fetch(libs, soname) do
        :error ->
          {:halt, {:miss, Reason.new(:needed_lib_missing, [soname])}}

        {:ok, defined} ->
          case Precompiled.Elf.satisfied?(versions, defined) do
            :ok -> {:cont, :ok}
            {:missing, v} -> {:halt, {:miss, Reason.new(:symbol_version_missing, [soname, v])}}
          end
      end
    end)
  end

  defp target_reason("pure_elixir", _, _), do: :ok
  defp target_reason(t, built, {t, project}) when built == project, do: :ok

  defp target_reason(t, built, {t, project}),
    do:
      {:miss,
       Reason.new(
         :not_built_target,
         [t, project],
         "built for #{t} #{built}, project has #{project}"
       )}

  # A build for another system names the project's system (or the
  # device's), never the build's: a line naming the build's reads as the
  # system the client detected.
  defp target_reason(_t, _, {system, project}), do: {:miss, not_built_for(system, project)}

  defp target_reason(_t, _, _),
    do:
      {:miss,
       Reason.new(
         :not_built_target,
         [],
         "this system is unknown; only pure_elixir builds match it"
       )}

  @doc false
  # The miss of a build for another system than `system` at release
  # `project`, which a host project has as "host" and "".
  @spec not_built_for(term(), term()) :: Reason.t()
  def not_built_for(system, project),
    do:
      Reason.new(
        :not_built_target,
        [system, project],
        String.trim_trailing("not built for #{system} #{project}")
      )

  @max_target_names 5

  @doc false
  # `reason` with the systems a version was built for appended, for a miss
  # where none of its builds is for the project's or the device's own
  # system: sorted, the first five, then how many more. Each name is
  # reduced as a reason argument is (label/1). Only the text changes; the
  # code and arguments a report sends stay as they are.
  @spec built_elsewhere(Reason.t(), [term()]) :: Reason.t()
  def built_elsewhere(%Reason{} = reason, targets) do
    names = Enum.sort(for t when is_binary(t) <- targets, uniq: true, do: label(t))

    if names == [],
      do: reason,
      else: %{reason | text: "#{reason.text} (builds exist for: #{name_list(names)})"}
  end

  defp name_list(names) do
    {shown, rest} = Enum.split(names, @max_target_names)
    list = Enum.join(shown, ", ")
    if rest == [], do: list, else: "#{list} and #{length(rest)} more"
  end

  # Rule 9: the build must have been made the way Mix builds the dep here.
  # A declaration with :manager, :compile or :system_env builds it another
  # way than the portal did, so nothing matches it. A build that records
  # its manager must name the one Mix resolved here; one that records none
  # predates the field and is judged by the other rules alone.
  # When Mix could not load the deps, how they are built here is unknown
  # and nothing matches.
  defp build_method_ok(build, ctx) do
    case {Map.get(ctx, :build_method_unknown), Map.get(ctx, :overrides, [])} do
      {why, _} when is_binary(why) ->
        {:miss,
         Reason.new(:build_method_unknown, [], "build method unknown (deps did not load: #{why})")}

      {_, [opt | _]} ->
        {:miss,
         Reason.new(
           :build_method_override,
           [Atom.to_string(opt)],
           "project sets #{inspect(opt)} for this dependency"
         )}

      {_, []} ->
        manager_ok(build["manager"], Map.get(ctx, :manager))
    end
  end

  # Rebar3 merges the user's global config into a rebar3-managed dep's
  # compile (Precompiled.Rebar3Config); a config that can change its beams
  # makes the dep miss, whichever manager the build or the project names.
  defp rebar3_global_ok(build, ctx) do
    if "rebar3" in [build["manager"], Map.get(ctx, :manager)],
      do: Precompiled.Rebar3Config.check(machine_env(ctx)),
      else: :ok
  end

  # A build compiled with ERL_COMPILER_OPTIONS=deterministic
  # (`build.erl_compiler_options`) differs from a compile without it
  # (`module_info(:compile)` has no `options` or `source`, and an Erlang
  # module's `?FILE` is the source's base name), so it serves exactly the
  # projects that set exactly that option, and they take nothing else.
  # ErlCompilerEnv.check/2 has refused every other value before this.
  defp deterministic_ok(b, ctx) do
    mode = Precompiled.ErlCompilerEnv.options(machine_env(ctx), elixir_compiler_options(ctx))

    case {mode, b["erl_compiler_options"]} do
      {:deterministic, ["deterministic"]} ->
        :ok

      {:deterministic, _} ->
        erl_options_miss("ERL_COMPILER_OPTIONS is deterministic, this build was made without it")

      {_, nil} ->
        :ok

      {_, _} ->
        erl_options_miss("built with ERL_COMPILER_OPTIONS=deterministic, this project is not")
    end
  end

  defp erl_options_miss(text),
    do: {:miss, Reason.new(:erl_compiler_options, ["ERL_COMPILER_OPTIONS"], text)}

  # The environment the machine's own settings are read from (HOME, the
  # ERL_* variables): what a compile here sees. Kept apart from :getenv,
  # which compile_inputs compares, so each can be given on its own.
  defp machine_env(ctx), do: Map.get(ctx, :machine_env, &System.get_env/1)

  # What this VM's Elixir compiles modules with (ErlCompilerEnv.elixir_cached/0).
  defp elixir_compiler_options(ctx),
    do: Map.get(ctx, :elixir_compiler_options, &Precompiled.ErlCompilerEnv.elixir_cached/0)

  defp manager_ok(nil, _running), do: :ok
  defp manager_ok(built, built) when is_binary(built), do: :ok

  defp manager_ok(built, nil) when is_binary(built),
    do:
      {:miss,
       Reason.new(
         :build_method_mismatch,
         [built, "unknown"],
         "built with #{built}, project's manager for it is unknown"
       )}

  defp manager_ok(built, running) when is_binary(built),
    do:
      {:miss,
       Reason.new(
         :build_method_mismatch,
         [built, running],
         "built with #{built}, project builds with #{running}"
       )}

  defp manager_ok(_built, _running),
    do: {:miss, Reason.new(:malformed_entry, [], "malformed entry")}

  # What the build key does not record (G6): a dep whose own sources read
  # an env var at module level could have been compiled with any value of
  # it; one that reads Mix.target() must have been built for this project's
  # target name: the one the build records, else its system's conventional
  # name (nerves_system_rpi4 -> rpi4; pure_elixir builds are made on host).
  # Sources that could not be scanned could read anything. A build that
  # carries compile_inputs recorded its env reads itself: the env scan does
  # not apply to it (the compile_inputs rule does).
  defp compile_inputs_ok(target, build, ctx) do
    inputs = build["compile_inputs"]

    case Map.get(ctx, :reads) do
      {:unscannable, why} ->
        {:miss, Reason.new(:rule8_unscannable, [], "source not scannable: #{why}")}

      %{env: [var | _]} when not is_list(inputs) ->
        {:miss,
         Reason.new(:rule8_env, [], "reads #{var} at compile time, which no build records")}

      %{target: true} ->
        target_name_ok(target, build, Map.get(ctx, :mix_target, "host"))

      _ ->
        :ok
    end
  end

  defp target_name_ok(target, build, running) do
    built =
      case build["mix_target"] do
        t when is_binary(t) -> t
        _ -> conventional_target(target)
      end

    if built == running,
      do: :ok,
      else:
        {:miss,
         Reason.new(
           :rule8_target,
           [built, running],
           "reads Mix.target() at compile time; built for target #{built}, project targets #{running}"
         )}
  end

  defp conventional_target("pure_elixir"), do: "host"
  defp conventional_target("host_native"), do: "host"
  defp conventional_target("nerves_system_" <> name), do: name
  defp conventional_target(other), do: to_string(other)

  @doc false
  @spec toolchain_present(map()) :: :ok | {:miss, String.t()}
  def toolchain_present(build), do: build |> toolchain_reason() |> Reason.textual()

  @doc false
  @spec toolchain_reason(term()) :: :ok | {:miss, reason()}
  def toolchain_reason(%{"elixir" => e, "otp" => o}) when is_binary(e) and is_binary(o), do: :ok

  def toolchain_reason(_),
    do: {:miss, Reason.new(:build_predates, ["toolchain"], "build predates toolchain")}

  # Elixir's promise is backward within a minor: code compiled on x.y.N runs
  # on x.y.M for M >= N. Hex builds its own archive on x.y.0 for the same
  # reason; the portal builds on the oldest patch its audience runs.
  # Compared as versions, not patch integers, so a pre-release runtime
  # (1.21.0-rc.0) is older than the final build (1.21.0) and refused, while
  # a pre-release build is still served to the final release.
  @doc false
  @spec elixir_ok(term(), term()) :: :ok | {:miss, String.t()}
  def elixir_ok(built, running), do: built |> elixir_reason(running) |> Reason.textual()

  @doc false
  @spec elixir_reason(term(), term()) :: :ok | {:miss, reason()}
  def elixir_reason(built, running) do
    with {:ok, b} <- parse_version(built),
         {:ok, r} <- parse_version(running),
         true <- b.major > 0 and {b.major, b.minor} == {r.major, r.minor},
         true <- Version.compare(r, b) != :lt do
      :ok
    else
      _ ->
        {:miss,
         Reason.new(
           :toolchain_elixir,
           [built, running],
           "built with Elixir #{built}, running #{running}"
         )}
    end
  end

  defp parse_version(v) when is_binary(v), do: Version.parse(v)
  defp parse_version(_), do: :error

  # OTP's forward guarantee covers bytecode, not what compile time inlines:
  # Record.extract from OTP headers bakes in layouts that change between
  # majors (public_key.hrl between 27 and 28), so majors must match.
  @doc false
  @spec otp_ok(term(), term()) :: :ok | {:miss, String.t()}
  def otp_ok(built, running), do: built |> otp_reason(running) |> Reason.textual()

  @doc false
  @spec otp_reason(term(), term()) :: :ok | {:miss, reason()}
  def otp_reason(built, running) when built == running, do: :ok

  def otp_reason(built, running),
    do:
      {:miss,
       Reason.new(:toolchain_otp, [built, running], "built on OTP #{built}, running #{running}")}

  # A build made before dep_env was recorded has nothing to compare, so the
  # comparison would otherwise read `#{nil}` as an empty env.
  @doc false
  @spec dep_env_ok(term(), term()) :: :ok | {:miss, String.t()}
  def dep_env_ok(built, running), do: built |> dep_env_reason(running) |> Reason.textual()

  @doc false
  @spec dep_env_reason(term(), term()) :: :ok | {:miss, reason()}
  def dep_env_reason(nil, _running),
    do: {:miss, Reason.new(:build_predates, ["dep_env"], "build predates dep_env")}

  def dep_env_reason(built, built), do: :ok

  def dep_env_reason(built, running),
    do:
      {:miss,
       Reason.new(
         :dep_env_differs,
         [built, running],
         "built with env #{built}, dependency compiles as #{running}"
       )}

  # {0, 0, 0} for a value that does not parse; only rank/2 uses it, on
  # builds elixir_ok/2 already accepted.
  @doc false
  @spec parse3(term()) :: {integer(), integer(), integer()}
  def parse3(v) when is_binary(v) do
    case Version.parse(v) do
      {:ok, %Version{major: maj, minor: min, patch: patch}} -> {maj, min, patch}
      :error -> {0, 0, 0}
    end
  end

  def parse3(_), do: {0, 0, 0}

  @field_names %{
    "package_checksum" => "package_checksum",
    "deps" => "deps lock",
    "compile_env" => "compile_env",
    "compile_inputs" => "compile inputs"
  }

  @doc false
  @spec present(map(), String.t()) :: :ok | {:miss, String.t()}
  def present(build, key), do: build |> present_reason(key) |> Reason.textual()

  @doc false
  @spec present_reason(map(), String.t()) :: :ok | {:miss, reason()}
  def present_reason(build, key) do
    case Map.fetch(build, key) do
      {:ok, v} when not is_nil(v) -> :ok
      _ -> {:miss, Reason.new(:build_predates, [key], "build predates #{@field_names[key]}")}
    end
  end

  defp deps_ok(deps, lock) do
    Enum.reduce_while(deps, :ok, fn {name, %{"version" => v, "checksum" => c}}, :ok ->
      atom_name =
        try do
          String.to_existing_atom(name)
        rescue
          ArgumentError ->
            nil
        end

      case lock[atom_name] do
        {:hex, _, ^v, _, _, _, _, ^c} ->
          {:cont, :ok}

        {:hex, _, ^v, _, _, _, _, _} ->
          {:halt,
           {:miss,
            Reason.new(
              :closure_checksum,
              [name, v],
              "built against #{name} #{v} with another checksum"
            )}}

        {:hex, _, lv, _, _, _, _, _} ->
          {:halt,
           {:miss,
            Reason.new(
              :closure_mismatch,
              [name, v, lv],
              "built against #{name} #{v}, lock has #{lv}"
            )}}

        _ ->
          {:halt,
           {:miss,
            Reason.new(:closure_absent, [name, v], "built against #{name} #{v}, not in lock")}}
      end
    end)
  end

  # The build's closure must be the one Mix compiles the package with
  # here: an optional dep changes compile-time branches
  # (`Code.ensure_loaded?/1`), so a build made with or without it is not
  # the build Mix would make. Versions and checksums of the deps built
  # were already checked by `deps_ok/2`, against the lock.
  #
  # On a build machine `env_closure` is the package's transitive deps as
  # Mix loads them in this env (Env.closure/2), and the build's `deps`, its
  # whole closure, must name exactly those. The lock, shared by every env,
  # cannot say this: it has a project's `only: :test` dep in dev too, at
  # any depth, and lacks a path dep Mix loads all the same. A dep in the
  # env's closure the build lacks misses, one in the build Mix leaves out
  # misses.
  #
  # Under Mix.install the tree is the one Mix loads in the install project
  # (Install.resolve/4), so the same holds. Where no tree was read
  # `env_closure` is nil, and the lock cannot stand in for it (it cannot see
  # the deps above), so every build misses (1.0.0; before, the lock decided
  # at depth 1). A closure-only build is not even read then (tier/4), so a
  # version of those alone stays not built. The device layer does not use
  # this rule (Precompiled.Device.Rules).
  defp closure_ok(_lock_entry, built, lock, env_closure) when is_list(env_closure) do
    built = built |> Map.keys() |> MapSet.new()
    wanted = MapSet.new(env_closure, &Atom.to_string/1)

    case {Enum.sort(MapSet.difference(built, wanted)),
          Enum.sort(MapSet.difference(wanted, built))} do
      {[name | _], _} ->
        {:miss,
         Reason.new(
           :closure_env_absent,
           [name],
           "built with #{name}, which Mix leaves out of it in this env"
         )}

      {[], [name | _]} ->
        {:miss, without(name, lock[String.to_existing_atom(name)])}

      {[], []} ->
        :ok
    end
  end

  defp closure_ok(_lock_entry, _built, _lock, nil),
    do: {:miss, Reason.new(:closure_unknown, [])}

  # 0.9.1 (the client review's B1): every dependency the rules above
  # compared by its lock entry must be one Mix loads here from Hex with that
  # same entry: the package itself, each dep the build was made against,
  # and each dep of the env's closure. A dep changed to `path:` or `git:`
  # with `override: true` keeps its old Hex entry in mix.lock (`mix
  # deps.get` leaves it), so a build made against the Hex release passed
  # every rule that reads the lock, while Mix compiles the package against
  # the fork. Under Mix.install/2 a lockfile: merge brings the same stale
  # entry. `dep_sources` comes from the deps Mix loads (Env.dep_sources/0);
  # without it no build that names a dependency matches. The device layer
  # does not use this rule: a device has no Mix and no path deps
  # (Precompiled.Device.Rules).
  defp sources_ok(ctx, built) do
    sources = Map.get(ctx, :dep_sources)
    closure = Enum.map(Map.get(ctx, :env_closure) || [], &Atom.to_string/1)
    deps = (Map.keys(built) ++ closure) |> Enum.uniq() |> Enum.sort()

    [{ctx.name, ctx.lock_entry} | Enum.map(deps, &{&1, ctx.lock[existing_atom(&1)]})]
    |> Enum.reduce_while(:ok, fn {name, entry}, :ok ->
      case source_reason(name, entry, sources) do
        :ok -> {:cont, :ok}
        miss -> {:halt, miss}
      end
    end)
  end

  # The entry compared must be the one Mix loaded the dep with: the same
  # package, version and outer checksum. The rules above leave only Hex
  # entries here; anything else misses all the same.
  defp source_reason(name, {:hex, pkg, v, _, _, _, _, outer}, sources) do
    case if(is_map(sources), do: Map.get(sources, existing_atom(name))) do
      {:hex, ^pkg, ^v, _, _, _, _, ^outer} -> :ok
      loaded -> {:miss, source_miss(name, v, loaded)}
    end
  end

  defp source_reason(name, entry, _sources),
    do: {:miss, source_miss(name, locked_version(entry), nil)}

  defp source_miss(name, v, loaded) do
    reason = Reason.new(:closure_source, [name, v])

    if loaded in [:path, :git],
      do: %{reason | text: "#{reason.text} (a #{loaded} dependency)"},
      else: reason
  end

  defp existing_atom(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  defp without(name, nil),
    do:
      Reason.new(
        :closure_without,
        [name, "non_hex"],
        "built without #{name}, which is not a Hex dependency here"
      )

  defp without(name, entry),
    do:
      Reason.new(
        :closure_without,
        [name, locked_arg(entry)],
        "built without #{name}, lock has #{locked_version(entry)}"
      )

  defp locked_version({:hex, _, v, _, _, _, _, _}), do: v
  defp locked_version(_), do: "a non-Hex source"

  defp locked_arg({:hex, _, v, _, _, _, _, _}), do: v
  defp locked_arg(_), do: "non_hex"

  @spec compile_env_from_app(Path.t()) :: [map()] | nil
  def compile_env_from_app(app_path) do
    case :file.consult(String.to_charlist(app_path)) do
      {:ok, [{:application, _app, props}]} -> compile_env_items(props)
      _ -> nil
    end
  end

  @doc false
  # The compile_env items of a parsed .app's properties, in manifest form.
  @spec compile_env_items(keyword()) :: [map()]
  def compile_env_items(props) do
    for {app, path, value} <- Keyword.get(props, :compile_env, []) do
      %{
        "app" => Atom.to_string(app),
        "path" => Enum.map(List.wrap(path), &to_string/1),
        "value" => Base.url_encode64(:erlang.term_to_binary(value), padding: false)
      }
    end
  end

  @spec compile_env_ok([map()], (String.t(), [String.t()] -> {:ok, term()} | :error)) ::
          :ok | {:miss, String.t()}
  def compile_env_ok(items, config), do: items |> compile_env_reason(config) |> Reason.textual()

  @doc false
  @spec compile_env_reason([map()], (String.t(), [String.t()] -> {:ok, term()} | :error)) ::
          :ok | {:miss, reason()}
  def compile_env_reason(items, config) do
    if is_list(items) and Enum.all?(items, &well_formed_item?/1),
      do: compare_compile_env(items, config),
      else: {:miss, Reason.new(:malformed_entry, [], "malformed entry")}
  end

  # An item missing a field would otherwise be skipped, never compared.
  defp well_formed_item?(%{"app" => app, "path" => path, "value" => value})
       when is_binary(app) and is_list(path) and is_binary(value),
       do: Base.url_decode64(value, padding: false) != :error

  defp well_formed_item?(_), do: false

  defp compare_compile_env(items, config) do
    mismatches =
      for %{"app" => app, "path" => path, "value" => value} <- items,
          not recorded_equals?(value, config.(app, path)),
          do: {app, "#{app} [:#{Enum.join(path, ", :")}]"}

    if mismatches == [],
      do: :ok,
      else:
        {:miss,
         Reason.new(
           :compile_env_differs,
           mismatches |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
           "compile_env differs: " <> Enum.map_join(mismatches, ", ", &elem(&1, 1))
         )}
  end

  # The recorded value comes from a build of a third-party package, which
  # can put any term in its app env; the manifest signature only says the
  # portal served it. A value SafeTerm refuses (compressed, over the cap,
  # holding a fun, pid, port or reference, or naming an atom this VM has
  # never seen) differs from the project's: no config here can hold it.
  #
  # 64 KiB of decoded ETF, after base64. The portal refuses the same. The
  # recorded values seen so far are at most 124 base64 characters (p99 104,
  # over 6,094 values), so the cap leaves over 500 times the largest.
  @max_recorded_bytes 65_536

  defp recorded_equals?(value, current) do
    with {:ok, bin} <- Base.url_decode64(value, padding: false),
         {:ok, term} <- Precompiled.SafeTerm.decode(bin, @max_recorded_bytes) do
      # Exact: `1` and `1.0` are `==` but compile to other code.
      term === current
    else
      _ -> false
    end
  end
end
