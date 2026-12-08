# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Format3EquivalenceTest do
  # Temporary (format 3, slice C2). Today's selection, captured: for a
  # broad table of format-2 manifests as the portal writes them (every list
  # L1-L16, alone, in pairs and in seeded mixes) and a grid of contexts,
  # the selection under test must give what the verbatim copy of the
  # format-2 code gives (Precompiled.MatchV2, Precompiled.Device.RulesV2):
  # the same build, or the same miss reason, field for field. On the host
  # and on a device.
  #
  # `current/1` is the document the code under test reads: the format-2
  # manifest itself before format 3, ManifestV3.from_v2/1 after it.
  #
  # Slice C4 (no lock-only closure fallback) changes the expectation of the
  # host cases whose env closure is nil, and of no other: there the oracle
  # is MatchV2C4, MatchV2's source with exactly that one clause replaced by
  # the client's (`closure_unknown`), compiled in setup_all. Every such case
  # where the two oracles differ is counted by its transition, and no host
  # case with a nil closure may hit.
  #
  # Delete with the support modules it names once the format-3 client has
  # been replayed against a converted production batch.
  use ExUnit.Case, async: true

  alias Precompiled.Device.{Rules, RulesV2}
  alias Precompiled.{DeviceFixture, Manifest, ManifestV2, ManifestV3, Match, MatchV2, Relocate}

  @moduletag :tmp_dir

  defp current(m), do: ManifestV3.from_v2(m)

  @kino {:hex, :kino, "0.19.1", "i", [:mix], [], "hexpm", "KOUTER"}
  @writer {:hex, :kino_vega_lite, "0.1.13", "i", [:mix],
           [{:kino, "~> 0.19", [hex: :kino, repo: "hexpm", optional: false]}], "hexpm", "WOUTER"}
  @h "uxwh53kfq2wszgf23hqwgkuiza"
  @libz Path.expand("../fixtures/elf/libz_aarch64.so.1", __DIR__)
  @archive_sha String.duplicate("ab", 32)
  @slots %{"deps" => "/home/u/app/deps", "build" => "/home/u/app/_build/dev"}

  # The sixteen format-2 lists: number, path in the version object, and
  # the entry class the portal writes there.
  @lists [
    {1, ["builds"], :regular},
    {2, ["builds_with_inputs"], :regular},
    {3, ["builds_closure"], :regular},
    {4, ["builds_host_native"], :host_native},
    {5, ["deterministic", "builds"], :sibling},
    {6, ["deterministic", "builds_with_inputs"], :sibling},
    {7, ["deterministic", "builds_closure"], :sibling},
    {8, ["deterministic", "foreign_priv", "builds"], :foreign_sibling},
    {9, ["deterministic", "foreign_priv", "builds_with_inputs"], :foreign_sibling},
    {10, ["deterministic", "foreign_priv", "builds_closure"], :foreign_sibling},
    {11, ["foreign_priv", "builds"], :foreign},
    {12, ["foreign_priv", "builds_with_inputs"], :foreign},
    {13, ["foreign_priv", "builds_closure"], :foreign},
    {14, ["relocated", "builds"], :relocated},
    {15, ["relocated", "builds_with_inputs"], :relocated},
    {16, ["relocated", "builds_closure"], :relocated}
  ]

  @regular [
    :pe,
    :pe_r2,
    :pe_old,
    :pe_new,
    :pe_ck,
    :pe_fpnil,
    :pe_fpempty,
    :pe_world,
    :sys222,
    :sys220,
    :sys220n,
    :sys224n,
    :bbb
  ]
  @foreign [:w_pe, :w_rule, :w_sys224n, :own, :own_sys220n]
  @relocated [:rel, :rel_ck, :rel_sys222]
  @host_native [:hn, :hn_r2, :hn_x86, :hn_exact]

  defp variants(:regular), do: @regular
  defp variants(:sibling), do: @regular
  defp variants(:foreign), do: @foreign
  defp variants(:foreign_sibling), do: @foreign
  defp variants(:relocated), do: @relocated
  defp variants(:host_native), do: @host_native

  defp world(:writer),
    do: %{
      name: "kino_vega_lite",
      version: "0.1.13",
      older: "0.1.12",
      lock_entry: @writer,
      lock: %{kino: @kino, kino_vega_lite: @writer},
      outer: "WOUTER",
      deps: %{"kino" => %{"version" => "0.19.1", "checksum" => "KOUTER"}},
      closure: [:kino],
      module: "Kino.VegaLite"
    }

  defp world(:kino),
    do: %{
      name: "kino",
      version: "0.19.1",
      older: "0.19.0",
      lock_entry: @kino,
      lock: %{kino: @kino},
      outer: "KOUTER",
      deps: %{},
      closure: [],
      module: "Kino"
    }

  ## Entries

  defp base(w),
    do: %{
      "elixir" => "1.20.3",
      "otp" => "29",
      "otp_full" => "29.0",
      "nif_version" => "2.17",
      "dep_env" => "prod",
      "system_version" => nil,
      "run_id" => "r1",
      "image_digest" => "d",
      "deps" => w.deps,
      "compile_env" => [],
      "package_checksum" => w.outer,
      "mix_target" => "host"
    }

  # {target, build fields, entry fields} of a variant.
  defp shape(:pe, _w), do: {"pure_elixir", %{}, %{}}
  defp shape(:pe_r2, _w), do: {"pure_elixir", %{"run_id" => "r2"}, %{}}
  defp shape(:pe_old, _w), do: {"pure_elixir", %{"elixir" => "1.20.1"}, %{}}
  defp shape(:pe_new, _w), do: {"pure_elixir", %{"elixir" => "1.20.9"}, %{}}
  defp shape(:pe_ck, _w), do: {"pure_elixir", %{"package_checksum" => "NO"}, %{}}
  defp shape(:pe_fpnil, _w), do: {"pure_elixir", %{"run_id" => "r0"}, %{"foreign_priv" => nil}}
  defp shape(:pe_fpempty, _w), do: {"pure_elixir", %{"run_id" => "r3"}, %{"foreign_priv" => []}}

  defp shape(:pe_world, w) do
    jason = %{"version" => "1.4.4", "checksum" => "JOUTER"}
    {"pure_elixir", %{"variant" => "world_x", "deps" => Map.put(w.deps, "jason", jason)}, %{}}
  end

  defp shape(:sys222, _w), do: {"nerves_system_rpi4", %{"system_version" => "2.2.2"}, %{}}
  defp shape(:sys220, _w), do: {"nerves_system_rpi4", %{"system_version" => "2.2.0"}, %{}}

  defp shape(:sys220n, _w),
    do: {"nerves_system_rpi4", %{"system_version" => "2.2.0", "native" => false}, %{}}

  defp shape(:sys224n, _w),
    do:
      {"nerves_system_rpi4", %{"system_version" => "2.2.4", "native" => false, "run_id" => "r2"},
       %{}}

  defp shape(:bbb, _w), do: {"nerves_system_bbb", %{"system_version" => "1.0.0"}, %{}}

  defp shape(:w_pe, w),
    do: {"pure_elixir", %{"foreign_priv_rule" => "kino_js_v1"}, %{"foreign_priv" => [fentry(w)]}}

  defp shape(:w_rule, w),
    do: {"pure_elixir", %{"foreign_priv_rule" => "other"}, %{"foreign_priv" => [fentry(w)]}}

  defp shape(:w_sys224n, w),
    do:
      {"nerves_system_rpi4",
       %{"system_version" => "2.2.4", "native" => false, "foreign_priv_rule" => "kino_js_v1"},
       %{"foreign_priv" => [fentry(w)]}}

  defp shape(:own, _w), do: {"pure_elixir", %{"foreign_priv_target" => "kino"}, %{}}

  defp shape(:own_sys220n, _w),
    do:
      {"nerves_system_rpi4",
       %{"system_version" => "2.2.0", "native" => false, "foreign_priv_target" => "kino"}, %{}}

  defp shape(:rel, w), do: {"pure_elixir", %{}, %{"relocation" => record(w)}}

  defp shape(:rel_ck, w),
    do: {"pure_elixir", %{"package_checksum" => "NO"}, %{"relocation" => record(w)}}

  defp shape(:rel_sys222, w),
    do: {"nerves_system_rpi4", %{"system_version" => "2.2.2"}, %{"relocation" => record(w)}}

  defp shape(:hn, w), do: {"host_native", host_native_build(w, %{}), hn_files()}

  defp shape(:hn_r2, w),
    do: {"host_native", host_native_build(w, %{"run_id" => "r2"}), hn_files()}

  defp shape(:hn_x86, w),
    do: {"host_native", host_native_build(w, %{"triple" => "x86_64-linux-gnu"}), hn_files()}

  defp shape(:hn_exact, w),
    do: {"host_native", host_native_build(w, %{"exact" => true}), hn_files()}

  defp host_native_build(w, over),
    do:
      Map.merge(
        %{
          "triple" => "aarch64-linux-gnu",
          "libc" => "glibc",
          "compile_inputs" => [],
          "native" => true,
          "elf" => %{"needs" => %{"libz.so.1" => ["ZLIB_1.2.9"]}},
          "origins" => [
            %{
              "path" => "priv/native/libx.so",
              "checksum_file" => "checksum.exs",
              "archive" => archive(w),
              "archive_sha256" => @archive_sha
            }
          ]
        },
        over
      )

  defp hn_files(),
    do: %{
      "priv" => [
        %{
          "path" => "priv/native/libx.so",
          "sha256" => String.duplicate("b", 64),
          "size" => 1,
          "mode" => 33_261
        }
      ]
    }

  defp archive(w), do: "lib#{w.name}-v1.0.0-nif-2.16-aarch64-unknown-linux-gnu.so.tar.gz"

  defp fentry(w),
    do: %{
      "app" => "kino",
      "path" => "priv/assets/#{String.replace(w.module, ".", "_")}/#{@h}.tar.gz",
      "sha256" => String.duplicate("a", 64),
      "size" => 10,
      "mode" => 33_188
    }

  defp record(w) do
    1
    |> Relocate.pinned_record()
    |> Map.put("files", [
      %{
        "path" => "ebin/Elixir.#{w.module}.beam",
        "occurrences" => [
          %{
            "chunk" => "LitT",
            "index" => 0,
            "term" => [],
            "kind" => "binary",
            "parts" => ["", "deps", "/x/c_include"]
          }
        ]
      }
    ])
  end

  # An entry of `variant` as the portal writes it into list `n`: siblings
  # (L5-L10) carry the option; every entry's beam has its own sha, so its
  # files hash names it.
  defp entry(w, n, variant) do
    {target, build_over, entry_over} = shape(variant, w)
    build = Map.merge(base(w), build_over)

    build =
      if n in 5..10, do: Map.put(build, "erl_compiler_options", ["deterministic"]), else: build

    beam = %{
      "path" => "ebin/Elixir.#{w.module}.beam",
      "sha256" => sha("#{w.name}-#{n}-#{variant}"),
      "size" => 1,
      "mode" => 33_188
    }

    app = %{
      "path" => "ebin/#{w.name}.app",
      "sha256" => String.duplicate("c", 64),
      "size" => 1,
      "mode" => 33_188
    }

    Map.merge(
      %{"target" => target, "ebin" => [beam, app], "priv" => [], "build" => build},
      entry_over
    )
  end

  defp sha(s), do: Base.encode16(:crypto.hash(:sha256, s), case: :lower)

  ## Manifests

  # A format-2 document from `[{n, variant}]`, every object with its
  # `builds` list, as the portal renders it; `older` adds a version below
  # with one plain build.
  defp manifest(w, picks, older?) do
    version =
      Enum.reduce(picks, %{"builds" => []}, fn {n, variant}, acc ->
        {^n, path, _class} = List.keyfind(@lists, n, 0)
        put_entry(acc, path, entry(w, n, variant))
      end)

    versions = %{w.version => version}

    versions =
      if older?,
        do: Map.put(versions, w.older, %{"builds" => [entry(w, 1, :pe_r2)]}),
        else: versions

    %{"format" => 2, "versions" => versions, "updated_at" => nil}
  end

  defp put_entry(map, [key], e), do: Map.update(map, key, [e], &(&1 ++ [e]))

  defp put_entry(map, [key | rest], e),
    do: Map.put(map, key, put_entry(Map.get(map, key, %{"builds" => []}), rest, e))

  defp table(w) do
    singles =
      for {n, _path, class} <- @lists, variant <- variants(class), do: {[{n, variant}], false}

    state = :rand.seed_s(:exsss, {7, 11, 13})

    {pairs, state} =
      for {i, _, ci} <- @lists, {j, _, cj} <- @lists, i < j, reduce: {[], state} do
        {acc, s} ->
          {a, s} = pick(variants(ci), s)
          {b, s} = pick(variants(cj), s)
          {older, s} = :rand.uniform_s(2, s)
          {[{[{i, a}, {j, b}], older == 1} | acc], s}
      end

    {mixes, _state} =
      Enum.reduce(1..160, {[], state}, fn _, {acc, s} ->
        {picks, s} =
          Enum.reduce(@lists, {[], s}, fn {n, _, class}, {picks, s} ->
            {roll, s} = :rand.uniform_s(100, s)

            if roll <= 35 do
              {count, s} = :rand.uniform_s(3, s)

              Enum.reduce(1..count, {picks, s}, fn _, {picks, s} ->
                {v, s} = pick(variants(class), s)
                {picks ++ [{n, v}], s}
              end)
            else
              {picks, s}
            end
          end)

        {older, s} = :rand.uniform_s(2, s)
        {[{picks, older == 1} | acc], s}
      end)

    Enum.map(singles ++ Enum.reverse(pairs) ++ Enum.reverse(mixes), fn {picks, older?} ->
      {picks, manifest(w, picks, older?)}
    end)
  end

  defp pick(list, s) do
    {i, s} = :rand.uniform_s(length(list), s)
    {Enum.at(list, i - 1), s}
  end

  # Every map entry of a format-2 manifest's version, in list order.
  defp all_entries(m, version) do
    v = m["versions"][version]

    Enum.flat_map(@lists, fn {_n, path, _} ->
      case get_in(v, path) do
        l when is_list(l) -> l
        _ -> []
      end
    end)
  end

  ## Host

  defp host_ctxs(w, c) do
    for system <- [
          {"host", ""},
          {"nerves_system_rpi4", "2.2.2"},
          {"nerves_system_rpi4", "2.1.0"},
          {"nerves_system_rpi4", "2.3.0"},
          {"nerves_system_rpi4", "2.2.1"}
        ],
        mode <- [nil, "deterministic"],
        closure <- [nil, w.closure],
        host_native <- [nil, :opt_in, :exact_only],
        prefer <- [nil, :first, :last] do
      {system, mode, closure, host_native, prefer, c}
    end
  end

  defp host_ctx(w, m, {system, mode, closure, host_native, prefer, c}) do
    env = %{"HOME" => c.tmp_dir, "ERL_COMPILER_OPTIONS" => mode}

    hn =
      case host_native do
        nil ->
          nil

        opt ->
          %{
            triple: "aarch64-linux-gnu",
            system_architecture: "aarch64-unknown-linux-gnu",
            otp_full: "29.0.1",
            nif_version: "2.17",
            lib_roots: [c.lib],
            deps_path: c.deps,
            opt_in: opt == :opt_in
          }
      end

    entries = all_entries(m, w.version)

    prefer =
      case {prefer, entries} do
        {_, []} -> nil
        {nil, _} -> nil
        {:first, [e | _]} -> Match.files_hash(e)
        {:last, _} -> Match.files_hash(List.last(entries))
      end

    Precompiled.Fixture.from_hex(%{
      name: w.name,
      version: w.version,
      lock_entry: w.lock_entry,
      lock: w.lock,
      system: system,
      elixir: "1.20.3",
      otp: "29",
      dep_env: "prod",
      config: fn _app, _path -> :error end,
      prefer: prefer,
      manager: "mix",
      machine_env: &Map.get(env, &1),
      elixir_compiler_options: fn -> :undefined end,
      getenv: fn _ -> nil end,
      env_closure: closure,
      host_native: hn,
      relocate: {:ok, @slots}
    })
  end

  defp host_outcome({:ok, build, target}),
    do: {:ok, Match.files_hash(build), Map.delete(build, "closure_only"), target}

  defp host_outcome(miss), do: miss

  defp run_host(kind, c) do
    w = world(kind)
    ctxs = host_ctxs(w, c)

    Enum.reduce(table(w), %{cases: 0, hits: %{}, codes: %{}, preferred: 0, c4: %{}}, fn {picks, m},
                                                                                        stats ->
      {:ok, old_doc} = ManifestV2.normalize(m)
      assert {:ok, new_doc} = Manifest.normalize(current(m)), inspect(picks)

      Enum.reduce(ctxs, stats, fn grid, stats ->
        ctx = host_ctx(w, m, grid)
        v2 = old_doc |> MatchV2.select_reason(ctx) |> host_outcome()
        c4 = old_doc |> c4_oracle().select_reason(ctx) |> host_outcome()
        got = new_doc |> Match.select_reason(ctx) |> host_outcome()
        want = if ctx.env_closure == nil, do: c4, else: v2

        assert got == want,
               "host #{w.name} #{inspect(picks)} #{inspect(Tuple.delete_at(grid, 5))}\n" <>
                 "format 2: #{inspect(want)}\nunder test: #{inspect(got)}"

        # C4 changes nothing where the closure is known, and leaves no hit
        # where it is not.
        if ctx.env_closure != nil, do: assert(c4 == v2)
        if ctx.env_closure == nil, do: refute(match?({:ok, _, _, _}, got))

        stats
        |> Map.update!(:cases, &(&1 + 1))
        |> count(want, ctx.prefer, m, w)
        |> c4_change(v2, c4)
      end)
    end)
  end

  defp count(stats, {:ok, hash, _build, _target}, prefer, m, w) do
    n = list_of(m, w, hash)
    stats = update_in(stats, [:hits, n], &((&1 || 0) + 1))
    if hash == prefer, do: Map.update!(stats, :preferred, &(&1 + 1)), else: stats
  end

  defp count(stats, {:miss, reason}, _prefer, _m, _w),
    do: update_in(stats, [:codes, reason.code], &((&1 || 0) + 1))

  # Where C4 moved the expectation: {format-2 outcome, C4 outcome}, by code
  # (`:hit` for a hit), and whether only the miss's closest build changed.
  defp c4_change(stats, same, same), do: stats

  defp c4_change(stats, v2, c4),
    do: update_in(stats, [:c4, {outcome_code(v2), outcome_code(c4)}], &((&1 || 0) + 1))

  defp outcome_code({:ok, _, _, _}), do: :hit
  defp outcome_code({:miss, reason}), do: reason.code

  # MatchV2 with slice C4 applied: its lock-only clause of closure_ok/4
  # replaced by the client's, and nothing else.
  @v2_nil_clause """
    defp closure_ok({:hex, _, _, _, _, declared, _, _}, built, lock, nil) do
      Enum.reduce_while(declared, :ok, fn {name, _req, _opts}, :ok ->
        entry = lock[name]

        if entry == nil or Map.has_key?(built, Atom.to_string(name)),
          do: {:cont, :ok},
          else: {:halt, {:miss, without(Atom.to_string(name), entry)}}
      end)
    end
  """
  @c4_nil_clause """
    defp closure_ok(_lock_entry, _built, _lock, nil),
      do: {:miss, Reason.new(:closure_unknown, [])}
  """

  # Compiled in setup_all, so named at run time.
  defp c4_oracle(), do: Module.concat(Precompiled, MatchV2C4)

  setup_all do
    unless Code.ensure_loaded?(c4_oracle()) do
      source = File.read!(Path.expand("../support/match_v2.ex", __DIR__))
      [_, _] = String.split(source, @v2_nil_clause)
      [_, _] = String.split(source, "defmodule Precompiled.MatchV2 do")

      source
      |> String.replace(@v2_nil_clause, @c4_nil_clause)
      |> String.replace("defmodule Precompiled.MatchV2 do", "defmodule Precompiled.MatchV2C4 do")
      |> Code.compile_string()
    end

    :ok
  end

  # The list a hit build came from, by its files hash.
  defp list_of(m, w, hash) do
    Enum.find_value(@lists, fn {n, path, _} ->
      list = get_in(m, ["versions", w.version | path]) || []
      if Enum.any?(list, &(Match.files_hash(&1) == hash)), do: n
    end)
  end

  setup %{tmp_dir: dir} do
    lib = Path.join(dir, "lib")
    File.mkdir_p!(lib)
    File.cp!(@libz, Path.join(lib, "libz.so.1"))
    deps = Path.join(dir, "deps")

    for kind <- [:writer, :kino] do
      w = world(kind)
      File.mkdir_p!(Path.join(deps, w.name))

      File.write!(
        Path.join([deps, w.name, "checksum.exs"]),
        ~s|%{"#{archive(w)}" => "sha256:#{@archive_sha}"}|
      )
    end

    %{lib: lib, deps: deps}
  end

  describe "host: the same build, or the same miss reason" do
    test "a writer package (kino_vega_lite)", c do
      stats = run_host(:writer, c)
      report("host writer", stats)
      assert stats.preferred > 0

      # The table reaches every list's hit and the reasons each tier gives.
      for n <- [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16] do
        assert Map.get(stats.hits, n, 0) > 0, "no hit from list #{n}"
      end

      for code <- [
            :not_built_version,
            :not_built_target,
            :deterministic_not_built,
            :checksum_differs,
            :erl_compiler_options,
            :triple_differs,
            :foreign_priv_rule_unknown,
            :toolchain_elixir
          ] do
        assert Map.get(stats.codes, code, 0) > 0, "no #{code} miss"
      end
    end

    test "kino itself", c do
      stats = run_host(:kino, c)
      report("host kino", stats)

      for n <- [1, 2, 3, 4, 5, 8, 11, 12, 13, 14] do
        assert Map.get(stats.hits, n, 0) > 0, "no hit from list #{n}"
      end

      assert Map.get(stats.codes, :malformed_entry, 0) > 0
    end
  end

  ## Device

  defp device_ctxs(w) do
    for system <- [
          {"nerves_system_rpi4", "2.2.2"},
          {"nerves_system_rpi4", "2.1.0"},
          {"nerves_system_rpi4", "2.3.0"},
          {"nerves_system_bbb", "1.0.0"},
          nil
        ],
        installed <- [nil, :first, :last],
        req <- [nil, w.version] do
      {system, installed, req}
    end
  end

  defp device_ctx(w, m, {system, installed, _req}) do
    entries = all_entries(m, w.version)

    hash =
      case {installed, entries} do
        {_, []} -> nil
        {nil, _} -> nil
        {:first, [e | _]} -> Match.files_hash(e)
        {:last, _} -> Match.files_hash(List.last(entries))
      end

    DeviceFixture.ctx(
      env: DeviceFixture.env(system: system),
      installed: if(hash, do: %{String.to_atom(w.name) => hash}, else: %{})
    )
  end

  defp device_outcome({:ok, v, build, verdict}),
    do: {:ok, v, Match.files_hash(build), Map.delete(build, "closure_only"), verdict}

  defp device_outcome(miss), do: miss

  defp run_device(kind) do
    w = world(kind)
    ctxs = device_ctxs(w)

    Enum.reduce(table(w), %{cases: 0, hits: 0, codes: %{}}, fn {picks, m}, stats ->
      {:ok, old_doc} = ManifestV2.normalize(m)
      assert {:ok, new_doc} = Manifest.normalize(current(m)), inspect(picks)

      Enum.reduce(ctxs, stats, fn {_, _, req} = grid, stats ->
        ctx = device_ctx(w, m, grid)
        want = old_doc |> RulesV2.select_coded(w.name, req, ctx) |> device_outcome()
        got = new_doc |> Rules.select_coded(w.name, req, ctx) |> device_outcome()

        assert got == want,
               "device #{w.name} #{inspect(picks)} #{inspect(grid)}\n" <>
                 "format 2: #{inspect(want)}\nunder test: #{inspect(got)}"

        stats = Map.update!(stats, :cases, &(&1 + 1))

        case want do
          {:ok, _, _, _, _} -> Map.update!(stats, :hits, &(&1 + 1))
          {:miss, r, _} -> update_in(stats, [:codes, r.code], &((&1 || 0) + 1))
        end
      end)
    end)
  end

  describe "device: the same build, or the same miss reason" do
    test "a writer package (kino_vega_lite)" do
      stats = run_device(:writer)
      report("device writer", stats)
      assert stats.hits > 0
      assert Map.get(stats.codes, :foreign_priv_device, 0) > 0
      assert Map.get(stats.codes, :not_built_version, 0) > 0
    end

    test "kino itself" do
      stats = run_device(:kino)
      report("device kino", stats)
      assert stats.hits > 0
    end
  end

  describe "the converter" do
    test "one list per version, in the order of the design, closure lists marked" do
      w = world(:writer)
      picks = for {n, _, class} <- @lists, do: {n, hd(variants(class))}
      m = manifest(w, picks, true)
      v3 = ManifestV3.from_v2(m)

      assert v3["format"] == 3
      assert Map.keys(v3["versions"][w.version]) == ["builds"]
      builds = v3["versions"][w.version]["builds"]
      order = [1, 2, 3, 4, 11, 12, 13, 14, 15, 16, 5, 6, 7, 8, 9, 10]

      assert Enum.map(builds, &Map.delete(&1, "closure_only")) ==
               Enum.map(order, &entry(w, &1, hd(variants(class_of(&1)))))

      assert for(b <- builds, b["closure_only"] == true, do: list_of(m, w, Match.files_hash(b))) ==
               [3, 13, 16, 7, 10]

      assert v3["versions"][w.older]["builds"] == m["versions"][w.older]["builds"]
    end
  end

  # FORMAT3_STATS=1 prints what the table reached.
  defp report(label, stats) do
    if System.get_env("FORMAT3_STATS"),
      do: IO.puts("\nformat 3 equivalence, #{label}: #{inspect(stats)}")
  end

  test "the converter refuses what it does not know, so no list is lost" do
    v = fn version -> %{"format" => 2, "versions" => %{"1.0.0" => version}} end

    for bad <- [
          %{"format" => 3, "versions" => %{}},
          %{"versions" => %{}},
          v.(%{"builds" => [], "builds_other" => []}),
          v.(%{"builds" => [], "foreign_priv" => %{"builds" => [], "x" => []}}),
          v.(%{"builds" => [], "deterministic" => %{"builds" => [], "relocated" => %{}}}),
          v.(%{"builds" => [], "relocated" => []}),
          v.(%{"builds" => "x"}),
          v.(%{"builds" => [], "builds_closure" => [%{"closure_only" => true}]}),
          v.([])
        ] do
      assert_raise ArgumentError, fn -> ManifestV3.from_v2(bad) end
    end
  end

  defp class_of(n), do: n |> then(&List.keyfind(@lists, &1, 0)) |> elem(2)
end
