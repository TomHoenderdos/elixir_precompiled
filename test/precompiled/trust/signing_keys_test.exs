# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Trust.SigningKeysTest do
  use ExUnit.Case, async: true
  alias Precompiled.{TestKeys, Trust}
  alias Precompiled.Trust.SigningKeys

  @now ~U[2027-01-10 12:00:00Z]
  @invalid {:error, "signing key list signature invalid"}

  setup do
    r = TestKeys.new(:ed25519)
    i = TestKeys.new(:p256)
    s1 = TestKeys.new(:p256)
    s2 = TestKeys.new(:p256)

    %{
      r: r,
      i: i,
      s1: s1,
      s2: s2,
      root: TestKeys.root(%{version: 3, root: [r], intermediate: [i]})
    }
  end

  defp spec(ctx, over \\ %{}) do
    Map.merge(
      %{
        version: 5,
        issued: DateTime.add(@now, -3600),
        expires: DateTime.add(@now, 29 * 86_400),
        keys: [{ctx.s1, "active"}]
      },
      over
    )
  end

  defp body(ctx, over \\ %{}, signers \\ nil),
    do: TestKeys.list_envelope(spec(ctx, over), signers || [ctx.i])

  defp signed(payload, ctx),
    do: TestKeys.encode(TestKeys.envelope(payload, "precompiled-signing-keys\n", [ctx.i]))

  test "a list the intermediate key signed verifies; its active keys are usable", ctx do
    assert {:ok, list} = SigningKeys.verify(body(ctx), ctx.root, 0, @now)
    assert list.version == 5
    assert Map.keys(SigningKeys.usable_signing_keys(list, ctx.root)) == [ctx.s1.keyid]
  end

  test "not signed by the root's intermediate keys: signature invalid", ctx do
    for signers <- [[ctx.s1], [ctx.r], []] do
      assert SigningKeys.verify(body(ctx, %{}, signers), ctx.root, 0, @now) == @invalid
    end
  end

  test "a list signed over the batch prefix is refused", ctx do
    payload = TestKeys.list_payload(spec(ctx))
    env = TestKeys.encode(TestKeys.envelope(payload, "precompiled-batch\n", [ctx.i]))
    assert SigningKeys.verify(env, ctx.root, 0, @now) == @invalid
  end

  test "17 signatures, over 65,536 bytes, 33 keys, a malformed known key: signature invalid",
       ctx do
    payload = TestKeys.list_payload(spec(ctx))
    env = TestKeys.envelope(payload, "precompiled-signing-keys\n", [ctx.i])

    many = %{
      env
      | "signatures" =>
          env["signatures"] ++ for(n <- 1..16, do: %{"keyid" => "x#{n}", "sig" => "AA"})
    }

    keys33 = for _ <- 1..33, do: {TestKeys.new(:p256), "active"}
    bad = %{ctx.s1 | entry: %{ctx.s1.entry | "public" => TestKeys.b64(<<1, 2, 3>>)}}

    for b <- [
          TestKeys.encode(many),
          body(ctx, %{extra: %{"pad" => String.duplicate("a", 66_000)}}),
          body(ctx, %{keys: keys33}),
          body(ctx, %{keys: [{bad, "active"}]})
        ] do
      assert SigningKeys.verify(b, ctx.root, 0, @now) == @invalid
    end

    keys32 = for _ <- 1..32, do: {TestKeys.new(:p256), "active"}
    assert {:ok, list} = SigningKeys.verify(body(ctx, %{keys: keys32}), ctx.root, 0, @now)
    assert map_size(SigningKeys.usable_signing_keys(list, ctx.root)) == 32
  end

  test "a version below the roots' min_signing_keys_version", ctx do
    assert SigningKeys.verify(body(ctx), ctx.root, 6, @now) ==
             {:error, "signing key list version 5 is older than 6"}

    assert {:ok, _} = SigningKeys.verify(body(ctx), ctx.root, 5, @now)
  end

  test "the signature is checked before the version and the dates", ctx do
    old = %{issued: ~U[2020-01-01 00:00:00Z], expires: ~U[2020-01-31 00:00:00Z]}
    assert SigningKeys.verify(body(ctx, old, [ctx.s1]), ctx.root, 6, @now) == @invalid
  end

  test "the date rules, and which of them a clock explains", ctx do
    ahead = DateTime.add(@now, 301)

    cases = [
      {%{issued: ahead, expires: DateTime.add(ahead, 86_400)},
       "clock: signing key list issued at "},
      {%{issued: DateTime.add(@now, -2 * 86_400), expires: @now}, "signing key list expired at "},
      {%{expires: DateTime.add(@now, 35 * 86_400 + 1)},
       "signing key list expires too far ahead ("},
      {%{issued: DateTime.add(@now, -86_400), expires: DateTime.add(@now, 34 * 86_400 + 1)},
       "signing key list expires too far ahead ("}
    ]

    for {over, prefix} <- cases do
      assert {:error, why} = SigningKeys.verify(body(ctx, over), ctx.root, 0, @now)
      assert String.starts_with?(why, prefix), why
      assert Trust.clock_refusal?(why)
    end

    exactly = %{issued: @now, expires: DateTime.add(@now, 35 * 86_400)}
    assert {:ok, _} = SigningKeys.verify(body(ctx, exactly), ctx.root, 0, @now)

    assert {:ok, _} =
             SigningKeys.verify(body(ctx, %{issued: DateTime.add(@now, 300)}), ctx.root, 0, @now)
  end

  test "the error texts name the instant", ctx do
    ahead = ~U[2027-01-10 12:05:01Z]

    assert SigningKeys.verify(
             body(ctx, %{issued: ahead, expires: DateTime.add(ahead, 86_400)}),
             ctx.root,
             0,
             @now
           ) ==
             {:error, "clock: signing key list issued at 2027-01-10T12:05:01Z is in the future"}

    assert SigningKeys.verify(body(ctx, %{expires: @now}), ctx.root, 0, @now) ==
             {:error, "signing key list expired at 2027-01-10T12:00:00Z"}

    far = ~U[2027-02-14 12:00:01Z]

    assert SigningKeys.verify(body(ctx, %{expires: far}), ctx.root, 0, @now) ==
             {:error, "signing key list expires too far ahead (2027-02-14T12:00:01Z)"}

    for why <- [
          "signing key list signature invalid",
          "signing key list version 5 is older than 6"
        ] do
      refute Trust.clock_refusal?(why)
    end
  end

  test "the limits hold to the microsecond", ctx do
    ms = fn seconds -> DateTime.add(@now, seconds * 1_000_000 + 1, :microsecond) end

    assert {:error, "clock: " <> _} =
             SigningKeys.verify(
               body(ctx, %{issued: ms.(300), expires: DateTime.add(@now, 86_400)}),
               ctx.root,
               0,
               @now
             )

    assert {:error, "signing key list expires too far ahead" <> _} =
             SigningKeys.verify(body(ctx, %{expires: ms.(35 * 86_400)}), ctx.root, 0, @now)

    lifetime = %{issued: DateTime.add(@now, -1), expires: ms.(35 * 86_400 - 1)}

    assert {:error, "signing key list expires too far ahead" <> _} =
             SigningKeys.verify(body(ctx, lifetime), ctx.root, 0, @now)

    assert {:ok, _} =
             SigningKeys.verify(
               body(ctx, %{expires: DateTime.add(@now, 1, :microsecond)}),
               ctx.root,
               0,
               @now
             )
  end

  test "a malformed version floor refuses the list, never raises", ctx do
    for min <- [1.0, 0.0, nil, "1", -1, :x, [1]] do
      assert {:error, "signing key list version 5 is older than " <> _} =
               SigningKeys.verify(body(ctx), ctx.root, min, @now),
             inspect(min)
    end

    assert SigningKeys.at_least(5, nil) ==
             {:error, "signing key list version 5 is older than nil"}

    assert SigningKeys.at_least(5, 0) == :ok
  end

  test "a key entry without a status field is listed, never usable", ctx do
    full =
      :json.decode(
        TestKeys.list_payload(spec(ctx, %{keys: [{ctx.s1, "active"}, {ctx.s2, "active"}]}))
      )

    keys = Map.update!(full["keys"], ctx.s2.keyid, &Map.delete(&1, "status"))
    refute Map.has_key?(keys[ctx.s2.keyid], "status")

    assert {:ok, list} =
             SigningKeys.verify(
               signed(TestKeys.encode(%{full | "keys" => keys}), ctx),
               ctx.root,
               0,
               @now
             )

    assert %{key: {:p256, _}, status: nil} = list.keys[ctx.s2.keyid]
    assert Map.keys(SigningKeys.usable_signing_keys(list, ctx.root)) == [ctx.s1.keyid]
  end

  test "an intermediate role whose keyids are not a list of strings is no role", ctx do
    for ids <- [[ctx.i.keyid, 7], [nil, ctx.i.keyid], ctx.i.keyid, [ctx.i.keyid | :x], %{}, nil] do
      role = %{"keyids" => ids, "threshold" => 1}
      root = %{ctx.root | "roles" => Map.put(ctx.root["roles"], "intermediate", role)}
      assert SigningKeys.intermediate_keys(root) == {%{}, nil}, inspect(ids)
      assert SigningKeys.verify(body(ctx), root, 0, @now) == @invalid
    end
  end

  test "revoked, retiring, absent or unknown status and unknown types are listed, never usable",
       ctx do
    odd = %{TestKeys.new(:p256) | entry: %{"type" => "ml-dsa-65", "public" => "AAAA"}}

    keys = [
      {ctx.s1, "revoked"},
      {ctx.s2, "retiring"},
      {TestKeys.new(:p256), nil},
      {odd, "active"}
    ]

    assert {:ok, list} = SigningKeys.verify(body(ctx, %{keys: keys}), ctx.root, 0, @now)
    assert map_size(list.keys) == 4
    assert SigningKeys.usable_signing_keys(list, ctx.root) == %{}
  end

  test "a key the root names in any role is never a usable signing key", ctx do
    o = TestKeys.new(:ed25519)
    root = TestKeys.root(%{version: 3, root: [ctx.r], intermediate: [ctx.i], offline: [o]})
    keys = [{ctx.i, "active"}, {ctx.r, "active"}, {o, "active"}, {ctx.s1, "active"}]
    assert {:ok, list} = SigningKeys.verify(body(ctx, %{keys: keys}), root, 0, @now)
    assert Map.keys(SigningKeys.usable_signing_keys(list, root)) == [ctx.s1.keyid]

    assert Enum.sort(SigningKeys.root_keyids(root)) ==
             Enum.sort([ctx.r.keyid, ctx.i.keyid, o.keyid])
  end

  test "an intermediate key another role also names does not count", ctx do
    root = TestKeys.root(%{version: 3, root: [ctx.r], intermediate: [ctx.i], offline: [ctx.i]})
    assert {keys, 1} = SigningKeys.intermediate_keys(root)
    assert keys == %{}
    assert SigningKeys.verify(body(ctx), root, 0, @now) == @invalid
  end

  test "the intermediate threshold counts distinct intermediate keys", ctx do
    i2 = TestKeys.new(:p256)

    root =
      TestKeys.root(%{
        version: 3,
        root: [ctx.r],
        intermediate: [ctx.i, i2],
        intermediate_threshold: 2
      })

    assert {:ok, _} = SigningKeys.verify(body(ctx, %{}, [ctx.i, i2]), root, 0, @now)
    assert SigningKeys.verify(body(ctx, %{}, [ctx.i, ctx.i]), root, 0, @now) == @invalid
  end

  test "a root without an intermediate role authorizes no list", ctx do
    legacy =
      TestKeys.root(%{
        version: 2,
        root: [ctx.r],
        extra_keys: %{ctx.i.keyid => ctx.i.entry},
        extra_roles: %{"batch" => %{"keyids" => [ctx.i.keyid], "threshold" => 1}}
      })

    assert SigningKeys.intermediate_keys(legacy) == {%{}, nil}
    assert SigningKeys.verify(body(ctx), legacy, 0, @now) == @invalid
  end

  test "a batch role in the root names no signing key", ctx do
    root =
      TestKeys.root(%{
        version: 3,
        root: [ctx.r],
        intermediate: [ctx.i],
        extra_roles: %{"batch" => %{"keyids" => [ctx.s1.keyid], "threshold" => 1}}
      })

    assert {:ok, list} = SigningKeys.verify(body(ctx), root, 0, @now)
    assert Map.keys(SigningKeys.usable_signing_keys(list, root)) == []
  end

  test "verify_signed ignores the clock and the floor", ctx do
    old = body(ctx, %{issued: ~U[2020-01-01 00:00:00Z], expires: ~U[2020-01-31 00:00:00Z]})
    assert {:ok, %{version: 5} = list} = SigningKeys.verify_signed(old, ctx.root)
    assert list.body == old
    assert {:ok, list.payload} == Precompiled.Trust.Envelope.decode_payload(:json.decode(old))
  end

  test "hostile shapes are refused, never raised on", ctx do
    ok_list = fn over -> Map.merge(:json.decode(TestKeys.list_payload(spec(ctx))), over) end
    payload = fn map -> map |> TestKeys.encode() |> signed(ctx) end
    wrong_id = %{ctx.s1 | keyid: ctx.s2.keyid}

    bodies = [
      nil,
      42,
      "",
      "not json",
      "[]",
      signed("not json", ctx),
      signed("[1, 2]", ctx),
      payload.(ok_list.(%{"version" => -1})),
      payload.(ok_list.(%{"version" => 1.5})),
      payload.(ok_list.(%{"version" => "5"})),
      payload.(ok_list.(%{"issued" => 5})),
      payload.(ok_list.(%{"issued" => "yesterday"})),
      payload.(ok_list.(%{"expires" => nil})),
      payload.(ok_list.(%{"keys" => []})),
      payload.(ok_list.(%{"keys" => %{"a" => "b"}})),
      payload.(Map.delete(ok_list.(%{}), "keys")),
      body(ctx, %{keys: [{wrong_id, "active"}]})
    ]

    for b <- bodies do
      assert SigningKeys.verify(b, ctx.root, 0, @now) == @invalid, inspect(b)
      assert SigningKeys.verify_signed(b, ctx.root) == @invalid
    end

    for root <- [
          nil,
          %{},
          %{"roles" => []},
          %{"roles" => %{"intermediate" => %{"keyids" => [ctx.i.keyid], "threshold" => 0}}},
          %{
            ctx.root
            | "roles" => %{"intermediate" => %{"keyids" => [ctx.i.keyid | :x], "threshold" => 1}}
          },
          %{ctx.root | "keys" => nil}
        ] do
      assert SigningKeys.verify(body(ctx), root, 0, @now) == @invalid
      assert is_list(SigningKeys.root_keyids(root))
    end

    # An improper keyids list in another role still names its proper part.
    odd_role = %{"keyids" => [ctx.s1.keyid, 7 | :b], "threshold" => 1}
    root = %{ctx.root | "roles" => Map.put(ctx.root["roles"], "offline", odd_role)}
    assert {:ok, list} = SigningKeys.verify(body(ctx), root, 0, @now)
    assert ctx.s1.keyid in SigningKeys.root_keyids(root)
    assert SigningKeys.usable_signing_keys(list, root) == %{}

    assert SigningKeys.usable_signing_keys(nil, ctx.root) == %{}
    assert SigningKeys.usable_signing_keys(%{keys: [:x | :y]}, ctx.root) == %{}
  end
end
