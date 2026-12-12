# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Trust.TieredRootTest do
  use ExUnit.Case, async: true
  alias Precompiled.{TestKeys, Trust}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    [ra, rb, rc] = for _ <- 1..3, do: TestKeys.new(:ed25519)
    i = TestKeys.new(:p256)
    %{ra: ra, rb: rb, rc: rc, i: i, dir: dir}
  end

  defp ship(ctx, env) do
    path = Path.join(ctx.dir, "root-#{System.unique_integer([:positive])}.json")
    File.write!(path, TestKeys.encode(env))

    config = %{
      home: Path.join(ctx.dir, "home"),
      source: "https://portal.test/api/precompiled",
      root_path: path
    }

    File.mkdir_p!(config.home)
    config
  end

  defp v3(ctx),
    do: %{
      version: 3,
      root: [ctx.ra, ctx.rb, ctx.rc],
      root_threshold: 2,
      intermediate: [ctx.i],
      min: 1
    }

  defp served(map), do: fn _url -> {:ok, TestKeys.encode(map)} end

  # A root envelope over an arbitrary root map, signed over the root prefix.
  defp signed(root, signers),
    do: TestKeys.envelope(TestKeys.encode(root), "precompiled-root\n", signers)

  defp adopted(ctx, next) do
    config = ship(ctx, TestKeys.root_envelope(v3(ctx), [ctx.ra, ctx.rb]))
    {:ok, v3root} = Trust.load_root(config)
    Trust.update_root(config, v3root, served(next))
  end

  test "a v3 signed by two of three root keys over the root prefix is a shipped anchor", ctx do
    assert {:ok, %{"version" => 3}} =
             Trust.load_root(ship(ctx, TestKeys.root_envelope(v3(ctx), [ctx.ra, ctx.rb])))
  end

  test "one prefixed signature of three is below the threshold", ctx do
    assert {:error, _} = Trust.load_root(ship(ctx, TestKeys.root_envelope(v3(ctx), [ctx.ra])))
  end

  test "the dual-flavour v3: legacy entries never count, prefixed ones do, a keyid once", ctx do
    payload = TestKeys.encode(TestKeys.root(v3(ctx)))
    pre = TestKeys.envelope(payload, "precompiled-root\n", [ctx.ra, ctx.rb])
    legacy = TestKeys.envelope(payload, "", [ctx.ra, ctx.rb])
    dual = %{pre | "signatures" => pre["signatures"] ++ legacy["signatures"]}
    assert {:ok, %{"version" => 3}} = Trust.load_root(ship(ctx, dual))

    only_legacy = %{pre | "signatures" => legacy["signatures"]}
    assert {:error, _} = Trust.load_root(ship(ctx, only_legacy))

    one_each = %{pre | "signatures" => [hd(pre["signatures"]), hd(legacy["signatures"])]}
    assert {:error, _} = Trust.load_root(ship(ctx, one_each))
  end

  test "v3 -> v4 -> v5 walks over prefixed signatures; an unprefixed v4 is refused", ctx do
    config = ship(ctx, TestKeys.root_envelope(v3(ctx), [ctx.ra, ctx.rb]))
    {:ok, v3root} = Trust.load_root(config)
    spec4 = %{v3(ctx) | version: 4}
    good4 = TestKeys.root_envelope(spec4, [ctx.ra, ctx.rc])
    bad4 = TestKeys.envelope(TestKeys.encode(TestKeys.root(spec4)), "", [ctx.ra, ctx.rb, ctx.rc])

    assert {:ok, %{"version" => 3}} = Trust.update_root(config, v3root, served(bad4))
    assert {:ok, %{"version" => 4}} = Trust.update_root(config, v3root, served(good4))

    good5 = TestKeys.root_envelope(%{v3(ctx) | version: 5}, [ctx.rb, ctx.rc])
    {:ok, v4root} = Trust.load_root(config)
    assert {:ok, %{"version" => 5}} = Trust.update_root(config, v4root, served(good5))
    assert Trust.min_signing_keys_version(config) == 1
  end

  test "min_signing_keys_version is the maximum over the adopted roots", ctx do
    config = ship(ctx, TestKeys.root_envelope(v3(ctx), [ctx.ra, ctx.rb]))
    {:ok, v3root} = Trust.load_root(config)
    v4 = TestKeys.root_envelope(%{v3(ctx) | version: 4, min: 1_000}, [ctx.ra, ctx.rb])
    {:ok, v4root} = Trust.update_root(config, v3root, served(v4))
    assert Trust.min_signing_keys_version(config) == 1_000

    v5 = TestKeys.root_envelope(%{v3(ctx) | version: 5, min: 7}, [ctx.ra, ctx.rb])
    {:ok, %{"version" => 5}} = Trust.update_root(config, v4root, served(v5))
    assert Trust.min_signing_keys_version(config) == 1_000
  end

  test "a root without min_signing_keys_version has a floor of 0", ctx do
    config = ship(ctx, TestKeys.root_envelope(%{v3(ctx) | min: nil}, [ctx.ra, ctx.rb]))
    assert {:ok, _} = Trust.load_root(config)
    assert Trust.min_signing_keys_version(config) == 0
  end

  test "a legacy-shaped root after a tiered one is refused, even signed over the prefix", ctx do
    legacy =
      %{v3(ctx) | version: 4, intermediate: nil}
      |> Map.put(:extra_roles, %{"batch" => %{"keyids" => [ctx.ra.keyid], "threshold" => 1}})

    assert {:ok, %{"version" => 3}} =
             adopted(ctx, TestKeys.root_envelope(legacy, [ctx.ra, ctx.rb, ctx.rc]))
  end

  test "a shapeless root after a tiered one is refused: both roles, or neither", ctx do
    both =
      %{v3(ctx) | version: 4}
      |> Map.put(:extra_roles, %{"batch" => %{"keyids" => [ctx.ra.keyid], "threshold" => 1}})

    neither = %{v3(ctx) | version: 4, intermediate: nil}

    for spec <- [both, neither] do
      assert {:ok, %{"version" => 3}} =
               adopted(ctx, TestKeys.root_envelope(spec, [ctx.ra, ctx.rb, ctx.rc]))
    end
  end

  test "a shipped root of the legacy shape or no shape never loads", ctx do
    batch = %{"batch" => %{"keyids" => [ctx.ra.keyid], "threshold" => 1}}
    legacy = %{v3(ctx) | intermediate: nil} |> Map.put(:extra_roles, batch)
    both = Map.put(v3(ctx), :extra_roles, batch)

    for spec <- [legacy, both, %{v3(ctx) | intermediate: nil}] do
      env = TestKeys.root_envelope(spec, [ctx.ra, ctx.rb, ctx.rc])
      assert {:error, "root document at " <> _} = Trust.load_root(ship(ctx, env))
    end
  end

  test "a root with more than 32 keys is refused; 32 load", ctx do
    extra = fn n ->
      for _ <- 1..n, k = TestKeys.new(:ed25519), into: %{}, do: {k.keyid, k.entry}
    end

    # v3 lists four keys of its own.
    ok = Map.put(v3(ctx), :extra_keys, extra.(28))
    assert {:ok, _} = Trust.load_root(ship(ctx, TestKeys.root_envelope(ok, [ctx.ra, ctx.rb])))

    over = Map.put(v3(ctx), :extra_keys, extra.(29))

    assert {:error, _} =
             Trust.load_root(ship(ctx, TestKeys.root_envelope(over, [ctx.ra, ctx.rb])))

    assert {:ok, %{"version" => 3}} =
             adopted(ctx, TestKeys.root_envelope(%{over | version: 4}, [ctx.ra, ctx.rb]))
  end

  test "a root envelope over 65,536 bytes is refused", ctx do
    big = TestKeys.root(v3(ctx)) |> Map.put("note", String.duplicate("x", 65_536))
    assert {:error, _} = Trust.load_root(ship(ctx, signed(big, [ctx.ra, ctx.rb])))

    big4 =
      TestKeys.root(%{v3(ctx) | version: 4}) |> Map.put("note", String.duplicate("x", 65_536))

    assert {:ok, %{"version" => 3}} = adopted(ctx, signed(big4, [ctx.ra, ctx.rb]))
  end

  test "a min_signing_keys_version that is not a non-negative integer refuses the root", ctx do
    for bad <- [-1, 1.5, "1", nil, [1], %{}] do
      root = TestKeys.root(v3(ctx)) |> Map.put("min_signing_keys_version", bad)

      assert {:error, _} = Trust.load_root(ship(ctx, signed(root, [ctx.ra, ctx.rb]))),
             inspect(bad)

      root4 =
        TestKeys.root(%{v3(ctx) | version: 4}) |> Map.put("min_signing_keys_version", bad)

      assert {:ok, %{"version" => 3}} = adopted(ctx, signed(root4, [ctx.ra, ctx.rb]))
    end
  end

  test "a role whose keyids are not a list of strings is no role", ctx do
    root = TestKeys.root(v3(ctx))

    for ids <- [[ctx.ra.keyid, 7], [ctx.ra.keyid | ctx.rb.keyid], ctx.ra.keyid, nil, %{}] do
      hostile = put_in(root, ["roles", "root", "keyids"], ids)
      assert Trust.root_keys(hostile, "root") == {%{}, nil}, inspect(ids)
    end

    assert {keys, 2} = Trust.root_keys(root, "root")
    assert map_size(keys) == 3
  end

  test "a P-256 key in the root role counts like an Ed25519 one", ctx do
    p = TestKeys.new(:p256)
    spec = %{version: 3, root: [ctx.ra, p], root_threshold: 2, intermediate: [ctx.i]}
    assert {:ok, _} = Trust.load_root(ship(ctx, TestKeys.root_envelope(spec, [ctx.ra, p])))
  end

  test "a root signed over another kind's prefix is refused", ctx do
    payload = TestKeys.encode(TestKeys.root(v3(ctx)))

    for prefix <- ["precompiled-batch\n", "precompiled-signing-keys\n", "precompiled-offline\n"] do
      env = TestKeys.envelope(payload, prefix, [ctx.ra, ctx.rb, ctx.rc])
      assert {:error, _} = Trust.load_root(ship(ctx, env))
    end
  end
end
