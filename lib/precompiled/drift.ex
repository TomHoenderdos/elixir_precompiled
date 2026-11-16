# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Drift do
  @moduledoc false
  # Closure drift (the portal's compile-time call edges, spec #108 section
  # 6.3): a build's `edges` (`%{"v" => 1, "reached" => [...], "names" =>
  # [...], "apps" => %{...}}`) names the closure members its package's
  # compile reached, every module name it looked up, and the OTP app of
  # each direct dependency. A member it reached must match the lock exactly,
  # as every member did before. One it never reached may be at another
  # version here only when all of these hold:
  #
  #   a. the package's own requirement on it, when it declares it, accepts
  #      the version here;
  #   b. the member at that version is a hit in this run: a judged, served
  #      build, whose module set is fixed (`hits`, `settle/2`);
  #   c. none of its modules is one of the package's own, one the build
  #      looked up (a module it looked up and did not find included), or a
  #      toolchain module;
  #   d. as a direct dependency, its OTP app is the one the build recorded.
  #
  # Anything unknown is the strict reason: no edges, edges of another
  # version, `reached` or `names` not a list (the portal's "all", "many").

  alias Precompiled.Reason

  @type hits :: %{String.t() => %{version: String.t(), modules: [String.t()]}}

  @doc "The build's edges when they are ones this client can use, else nil."
  @spec edges(term()) :: map() | nil
  def edges(%{"v" => 1, "reached" => reached, "names" => names} = edges)
      when is_list(reached) and is_list(names) do
    if Enum.all?(reached ++ names, &is_binary/1) and is_map(Map.get(edges, "apps", %{})),
      do: edges,
      else: nil
  end

  def edges(_edges), do: nil

  @doc """
  Whether member `name`, built at `built`, may be at `here` (its lock
  entry's version) for the package `build` (a manifest build) with `edges`.
  `strict` is the reason it misses without the rule; `hits` is nil before
  the run's hits are known (then every drift misses with `strict`).
  """
  @spec member(String.t(), String.t(), String.t(), map(), map(), map(), Reason.t()) ::
          :ok | {:miss, Reason.t()}
  def member(name, built, here, build, edges, ctx, strict) do
    hits = Map.get(ctx, :drift)

    cond do
      name in edges["reached"] or not is_map(hits) ->
        {:miss, strict}

      not requirement_ok?(name, here, ctx.lock_entry) ->
        {:miss, strict}

      true ->
        served(name, built, here, hits, build, edges, ctx.lock_entry)
    end
  end

  defp served(name, built, here, hits, build, edges, lock_entry) do
    case Map.get(hits, name) do
      %{version: ^here, modules: modules} ->
        with :ok <- no_clash(name, here, modules, own(build) ++ edges["names"]) do
          same_app(name, edges, lock_entry)
        end

      _ ->
        {:miss,
         Reason.new(
           :closure_drift_unserved,
           [name, built, here],
           "built against #{name} #{built}; #{here} here must be precompiled too"
         )}
    end
  end

  # (a) The package's own requirement on the member, when its lock entry
  # declares it.
  defp requirement_ok?(name, here, {:hex, _, _, _, _, declared, _, _}) when is_list(declared) do
    Enum.all?(declared, fn
      {dep, req, _opts} when is_binary(req) ->
        Atom.to_string(dep) != name or version_match?(here, req)

      _ ->
        true
    end)
  end

  defp requirement_ok?(_name, _here, _entry), do: false

  defp version_match?(version, req) do
    Version.match?(version, req)
  rescue
    _ -> false
  end

  # (c)
  defp no_clash(name, here, modules, taken) do
    taken = MapSet.new(taken)

    case Enum.find(modules, &(MapSet.member?(taken, &1) or toolchain?(&1))) do
      nil ->
        :ok

      module ->
        {:miss,
         Reason.new(
           :closure_drift_clash,
           [name, here, module],
           "#{name} #{here} defines #{module}, which the build looked up"
         )}
    end
  end

  # A module the Elixir or OTP install has.
  defp toolchain?(module) do
    case :code.which(String.to_atom(module)) do
      path when is_list(path) ->
        roots = [:code.root_dir(), :code.lib_dir(:elixir)] |> Enum.map(&to_string/1)
        Enum.any?(roots, &String.starts_with?(to_string(path), &1))

      :preloaded ->
        true

      _ ->
        false
    end
  end

  # (d) A direct dependency's OTP app, the lock's key here.
  defp same_app(name, edges, {:hex, _, _, _, _, declared, _, _}) do
    direct? =
      Enum.any?(List.wrap(declared), fn
        {dep, _, _} when is_atom(dep) -> Atom.to_string(dep) == name
        _ -> false
      end)

    case {direct?, Map.get(edges["apps"] || %{}, name)} do
      {false, _} ->
        :ok

      {true, nil} ->
        :ok

      {true, ^name} ->
        :ok

      {true, _other} ->
        {:miss, Reason.new(:closure_drift_app, [name], "#{name}'s OTP app differs")}
    end
  end

  @doc "The modules a manifest build's files define: its `ebin/*.beam` names."
  @spec modules(map()) :: [String.t()]
  def modules(build) do
    for %{"path" => "ebin/" <> file} <- List.wrap(build["ebin"]),
        Path.extname(file) == ".beam",
        do: Path.basename(file, ".beam")
  end

  defp own(build), do: modules(build)

  @doc """
  The run's drift settlement. `decisions` are `{name, version, outcome}`
  where outcome is `{:hit, build}` or `{:retry, fun}`, fun taking the hits
  so far and returning `{:hit, build}` or anything else. Hits only ever
  grow, so this repeats until no retry turns into a hit; a member's verdict
  is therefore final before any build that drifts on it is taken. Returns
  `%{name => {:hit, build} | other}` for every retried name.
  """
  @spec settle([{String.t(), String.t(), term()}], pos_integer()) :: %{String.t() => term()}
  def settle(decisions, max_rounds \\ 64) do
    hits =
      for {name, version, {:hit, build}} <- decisions,
          into: %{},
          do: {name, %{version: version, modules: modules(build)}}

    retries = for {name, version, {:retry, fun}} <- decisions, do: {name, version, fun}
    round(retries, hits, %{}, max_rounds)
  end

  defp round(_retries, _hits, results, 0), do: results

  defp round(retries, hits, results, left) do
    {new_hits, results} =
      Enum.reduce(retries, {%{}, results}, fn {name, version, fun}, {acc, res} ->
        case fun.(hits) do
          {:hit, build} = hit ->
            {Map.put(acc, name, %{version: version, modules: modules(build)}),
             Map.put(res, name, hit)}

          other ->
            {acc, Map.put(res, name, other)}
        end
      end)

    hit_names = Map.keys(new_hits)
    left_retries = Enum.reject(retries, fn {name, _, _} -> name in hit_names end)

    if new_hits == %{} or left_retries == [],
      do: results,
      else: round(left_retries, Map.merge(hits, new_hits), results, left - 1)
  end
end
