# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.Plan do
  @moduledoc false
  # The closure walk: each requested package, and every absent runtime
  # dependency its chosen build names, pinned to the exact version and
  # checksum of that build's lock. A worklist, bounded by the builds' own
  # deps and by :max_closure; it chooses no versions for dependencies. The
  # installs come out dependencies first, in load order. Anything that
  # cannot be planned fails the whole call. An optional dependency a build
  # skips (Rules) is not walked; the plan names it once per package, unless
  # the call ends up with that app anyway: then it must be the version that
  # package's lock has, and it loads before that package. No Mix, no Hex.

  alias Precompiled.Device.Rules
  alias Precompiled.Reason

  @type request :: {atom(), nil | String.t()}
  @type manifest_fun ::
          (String.t() ->
             {:ok, map(), %{sha: String.t(), path: String.t()}}
             | {:miss, String.t()}
             | {:fail, String.t()})

  @spec build([request()], Rules.ctx(), keyword()) ::
          {:ok, Precompiled.Plan.t()} | {:error, term()}
  def build(requests, ctx, opts) do
    case build_coded(requests, ctx, opts) do
      {:error, {:no_build, name, %Reason{text: text}, _version}} ->
        {:error, {:no_build, name, text}}

      other ->
        other
    end
  end

  @doc false
  # build/3 with a miss as `{:no_build, name, reason, version}`: the
  # Reason a device report sends and the version it names (the pin, the
  # exact request, or the newest version the request allows; nil when no
  # version was there to try).
  @spec build_coded([request()], Rules.ctx(), keyword()) ::
          {:ok, Precompiled.Plan.t()} | {:error, term()}
  def build_coded(requests, ctx, opts) do
    state = %{chosen: %{}, order: [], present: [], warnings: [], skipped: [], needs: %{}}
    queue = Enum.map(requests, fn {app, req} -> {app, req, nil, :requested} end)
    ctx = Map.put(ctx, :requested, Enum.map(requests, &elem(&1, 0)))

    with {:ok, state} <- walk(queue, ctx, opts, state),
         :ok <- skipped_versions(state) do
      installs =
        state.order
        |> Enum.reverse()
        |> skipped_first(locked_skips(state), state.needs)
        |> Enum.map(&state.chosen[&1])

      had = Map.keys(state.chosen) ++ Enum.map(state.present, &elem(&1, 0))

      {:ok,
       %Precompiled.Plan{
         installs: installs,
         present: Enum.reverse(state.present),
         warnings: state.warnings,
         skipped: state.skipped |> Enum.reject(fn {_app, dep} -> dep in had end) |> Enum.uniq(),
         bytes: installs |> Enum.map(& &1.bytes) |> Enum.sum()
       }}
    end
  end

  # An {:emit, app} marker follows an app's needs in the queue, so the app
  # lands in the order only once everything it needs is there.
  defp walk([], _ctx, _opts, state), do: {:ok, state}

  defp walk([{:emit, app} | rest], ctx, opts, state),
    do: walk(rest, ctx, opts, %{state | order: [app | state.order]})

  defp walk([{app, req, pin, role} | rest], ctx, opts, state) do
    case step(app, req, pin, role, ctx, opts, state) do
      {:next, state} -> walk(rest, ctx, opts, state)
      {:queue, items, state} -> walk(items ++ rest, ctx, opts, state)
      {:error, _} = error -> error
    end
  end

  defp step(app, req, pin, role, ctx, opts, state) do
    want = if pin, do: pin.version, else: req
    replace? = role == :requested and app in Map.get(ctx, :replace, [])
    role = if replace?, do: :replacement, else: role

    with :ok <- allowed(app, opts[:allow]),
         :new <- chosen(app, want, pin, role, state),
         :absent <- present(app, want, replace?, ctx) do
      plan_app(app, want, pin, role, ctx, opts, state)
    else
      {:chosen, state} -> {:next, state}
      {:present, vsn} -> {:next, add_present(state, app, vsn)}
      {:error, _} = error -> error
    end
  end

  defp plan_app(app, want, pin, role, ctx, opts, state) do
    name = Atom.to_string(app)

    with {:ok, install, verdict} <- choose(name, app, want, pin, role, ctx, opts[:manifest]),
         :ok <- closure_ok(verdict.needs, Keyword.get(opts, :closure, true)),
         state = record(state, install, verdict),
         :ok <- bound(state, Keyword.get(opts, :max_closure, 25)) do
      needs =
        for n <- verdict.needs,
            do: {n.app, nil, %{version: n.version, checksum: n.checksum}, :dependency}

      {:queue, needs ++ [{:emit, app}], state}
    end
  end

  defp allowed(_app, nil), do: :ok

  defp allowed(app, allow) when is_list(allow),
    do: if(app in allow, do: :ok, else: {:error, {:not_allowed, app}})

  # Already in the plan: the same version is nothing new (a request for an
  # app first planned as a dependency makes it requested); another version,
  # or the same one locked with another checksum, cannot be had at once.
  defp chosen(app, want, pin, role, state) do
    case state.chosen[app] do
      nil ->
        :new

      install ->
        cond do
          not version_ok?(install.version, want) ->
            {:error, {:conflict, app, Enum.sort([install.version, want])}}

          pin && pin.checksum != install.build["build"]["package_checksum"] ->
            no_build(
              Atom.to_string(app),
              Reason.new(:checksum_differs, [], Rules.checksum_differs()),
              install.version
            )

          true ->
            {:chosen, promote(state, app, role)}
        end
    end
  end

  defp promote(state, app, :requested),
    do: put_in(state.chosen[app].role, :requested)

  defp promote(state, app, :replacement),
    do: put_in(state.chosen[app].role, :replacement)

  defp promote(state, _app, :dependency), do: state

  # What this tool loaded in this VM is looked at first: the device was
  # read before taking the store's lock, so a concurrent call may have
  # loaded it since. Anything else present is never replaced, except a
  # requested app the caller selected in ctx.replace: that plans as absent.
  defp present(app, want, replace?, ctx) do
    case {ctx.active[app], ctx.env.present[app]} do
      {vsn, _} when is_binary(vsn) ->
        if version_ok?(vsn, want),
          do: {:present, vsn},
          else: {:error, {:already_present, app, vsn}}

      {nil, nil} ->
        :absent

      {nil, _info} when replace? ->
        :absent

      {nil, info} ->
        {:error, {:already_present, app, info[:vsn]}}
    end
  end

  defp add_present(state, app, vsn) do
    if {app, vsn} in state.present,
      do: state,
      else: %{state | present: [{app, vsn} | state.present]}
  end

  # A pin is passed to the selection as the exact version: a version the
  # manifest does not offer is a refusal, never another version.
  defp choose(name, app, want, pin, role, ctx, manifest_fun) do
    with {:ok, manifest, ref} <- manifest(manifest_fun, name, exact(want)),
         {:ok, vsn, build, verdict} <- select(manifest, name, want, %{ctx | pin: pin}),
         {:ok, bytes} <- bytes(build, name, vsn) do
      {:ok,
       %{
         app: app,
         version: vsn,
         target: build["target"],
         build: build,
         role: role,
         bytes: bytes,
         manifest: ref,
         deferred_env: verdict.deferred_env
       }, verdict}
    end
  end

  defp manifest(fun, name, version) do
    case fun.(name) do
      {:ok, manifest, %{sha: _, path: _} = ref} ->
        {:ok, manifest, ref}

      {kind, why} when kind in [:miss, :fail] and is_binary(why) ->
        no_build(name, manifest_reason(kind, why), version)

      _ ->
        no_build(name, Reason.new(:fetch_failed, [], "manifest unavailable"), version)
    end
  end

  # A name the batch does not list is not in it; anything else is a
  # download or a check that failed (Reason.of_manifest/1).
  defp manifest_reason(:miss, "not in " <> _ = why), do: Reason.new(:not_in_batch, [], why)

  defp manifest_reason(kind, why) do
    {_kind, reason} = Reason.of_manifest({kind, why})
    reason
  end

  # The version a request names exactly: a pin's, or "1.2.3" itself.
  defp exact(want) when is_binary(want) do
    case Version.parse(want) do
      {:ok, _} -> want
      :error -> nil
    end
  end

  defp exact(_want), do: nil

  defp select(manifest, name, want, ctx) do
    case Rules.select_coded(manifest, name, want, ctx) do
      {:ok, _vsn, _build, _verdict} = ok -> ok
      {:miss, why, version} -> no_build(name, why, version || exact(want))
    end
  end

  defp bytes(build, name, version) do
    files = List.wrap(build["ebin"]) ++ List.wrap(build["priv"])
    sizes = for %{"size" => size} <- files, is_integer(size) and size >= 0, do: size

    if length(sizes) == length(files),
      do: {:ok, Enum.sum(sizes)},
      else: no_build(name, Reason.new(:malformed_entry, []), version)
  end

  defp no_build(name, %Reason{} = why, version),
    do: {:error, {:no_build, name, why, version}}

  defp closure_ok([], _closure), do: :ok
  defp closure_ok(_needs, true), do: :ok

  defp closure_ok(needs, false),
    do: {:error, {:needs, Enum.map(needs, &{&1.app, &1.version})}}

  defp record(state, install, verdict) do
    named = Enum.map(verdict.warnings, &"#{install.app} #{install.version}: #{&1}")

    %{
      state
      | chosen: Map.put(state.chosen, install.app, install),
        warnings: state.warnings ++ named,
        skipped: state.skipped ++ Enum.map(verdict.skipped, &{install.app, &1}),
        needs: Map.put(state.needs, install.app, Enum.map(verdict.needs, & &1.app))
    }
  end

  # A skipped optional app that another package of this call installs:
  # the skipping package was built against its lock's version, as a device
  # that has the app must have that exact version.
  defp skipped_versions(state) do
    Enum.find_value(locked_skips(state), :ok, fn {app, dep, locked} ->
      chosen = state.chosen[dep].version

      if chosen != locked,
        do:
          no_build(
            Atom.to_string(app),
            Reason.new(
              :closure_mismatch,
              [Atom.to_string(dep), locked, chosen],
              "built against #{dep} #{locked}, this call installs #{dep} #{chosen}"
            ),
            state.chosen[app].version
          )
    end)
  end

  # {app, dep, locked version} for each skipped dep the call installs and
  # the app's lock has.
  defp locked_skips(state) do
    for {app, dep} <- state.skipped,
        Map.has_key?(state.chosen, dep),
        %{"version" => v} <- [state.chosen[app].build["build"]["deps"][Atom.to_string(dep)]],
        do: {app, dep, v}
  end

  # Moves each such dep, with what it needs that comes after the app, to
  # just before the app, keeping their order; anything else stays put.
  defp skipped_first(order, pairs, needs) do
    Enum.reduce(pairs, order, fn {app, dep, _v}, order ->
      i = Enum.find_index(order, &(&1 == app))
      {before, rest} = Enum.split(order, i)

      if dep in before do
        order
      else
        moving = reach([dep], MapSet.new(), needs, MapSet.new(rest) |> MapSet.delete(app))
        before ++ Enum.filter(rest, &(&1 in moving)) ++ Enum.reject(rest, &(&1 in moving))
      end
    end)
  end

  defp reach([], seen, _needs, _within), do: seen

  defp reach([app | rest], seen, needs, within) do
    if app in seen or app not in within,
      do: reach(rest, seen, needs, within),
      else: reach(Map.get(needs, app, []) ++ rest, MapSet.put(seen, app), needs, within)
  end

  defp bound(state, max) do
    n = map_size(state.chosen)
    if n > max, do: {:error, {:too_many, n, max}}, else: :ok
  end

  defp version_ok?(_vsn, nil), do: true

  defp version_ok?(vsn, want) when is_binary(want) do
    case {Version.parse(want), Version.parse_requirement(want)} do
      {{:ok, _}, _} -> vsn == want
      {:error, {:ok, req}} -> Version.match?(vsn, req)
      _ -> false
    end
  rescue
    Version.InvalidVersionError -> false
  end
end
