# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.TrustTest do
  use ExUnit.Case, async: true

  alias ChainTest.{LocalServer, Result, Signed, Trust}

  @moduletag :tmp_dir

  @checks ~w(root_pin root_signature root_expiry served_root batch_signature batch_threshold
             batch_format batch_expiry batch_freshness batch_lifetime)

  setup %{tmp_dir: tmp} do
    served = Path.join(tmp, "served")
    File.mkdir_p!(served)
    {base, pid} = LocalServer.serve(served)
    on_exit(fn -> LocalServer.stop(pid) end)
    %{served: served, source: base, key: Signed.key()}
  end

  # Writes the pinned root (also the "library" root unless overridden), the
  # served root and the served batch, then runs the check.
  defp run(ctx, root, batch, opts \\ []) do
    pinned = Path.join(ctx.tmp_dir, "pinned_root.json")
    File.write!(pinned, root)
    File.write!(Path.join(ctx.served, "root.json"), Keyword.get(opts, :served_root, root))
    if batch, do: File.write!(Path.join(ctx.served, "batch.json"), batch)

    Trust.check(%{
      source: ctx.source,
      root_path: pinned,
      library_root_path: Keyword.get(opts, :library_root_path, pinned)
    })
  end

  defp by_check(results), do: Map.new(results, &{&1.check, &1})
  defp class(results, check), do: Map.fetch!(by_check(results), check).class
  defp detail(results, check), do: Map.fetch!(by_check(results), check).detail

  test "a correctly signed root and batch pass every check", ctx do
    manifests = %{"jason" => String.duplicate("b", 64)}
    {results, info} = run(ctx, Signed.root(ctx.key), Signed.batch(ctx.key, manifests: manifests))

    assert Enum.map(results, & &1.check) == @checks
    assert Enum.all?(results, &match?(%Result{step: :trust, class: :pass}, &1)), inspect(results)
    assert Result.exit_code(results) == 0

    assert %{sequence: 7, root_version: 1, manifests: ^manifests} = info
  end

  test "the info names the by-sha documents the batch names, one of another shape left out",
       ctx do
    a = String.duplicate("a", 64)
    c = String.duplicate("c", 64)

    index = %{
      "format" => 1,
      "shards" => %{"00" => c, "01" => "nope"},
      "modules" => %{"Elixir.Decimal" => a}
    }

    batch = Signed.batch(ctx.key, extra: %{"systems" => a, "release_index" => index})
    {_results, info} = run(ctx, Signed.root(ctx.key), batch)

    assert info.documents == [
             "systems/by-sha/#{a}.json",
             "release-index/by-sha/#{a}.json",
             "release-index/by-sha/#{c}.json"
           ]

    {_results, info} =
      run(ctx, Signed.root(ctx.key), Signed.batch(ctx.key, extra: %{"systems" => 1}))

    assert info.documents == []
  end

  # A portal before the single manifest format signed `manifests_v2` beside
  # a `manifests` of the retired shape; the client refuses such a batch.
  test "a batch that still carries manifests_v2 fails batch_format", ctx do
    batch = Signed.batch(ctx.key, extra: %{"manifests_v2" => %{}})
    {results, info} = run(ctx, Signed.root(ctx.key), batch)

    assert class(results, "batch_format") == :fail
    assert by_check(results)["batch_format"].detail =~ "manifests_v2"
    assert info == nil
  end

  test "batch_path verifies a numbered batch instead of batch.json", ctx do
    root = Signed.root(ctx.key)
    pinned = Path.join(ctx.tmp_dir, "pinned_root.json")
    File.write!(pinned, root)
    File.write!(Path.join(ctx.served, "root.json"), root)
    File.write!(Path.join(ctx.served, "batch.json"), Signed.batch(ctx.key, sequence: 7))
    File.mkdir_p!(Path.join(ctx.served, "batches"))
    File.write!(Path.join(ctx.served, "batches/9.json"), Signed.batch(ctx.key, sequence: 9))

    {results, info} =
      Trust.check(%{
        source: ctx.source,
        root_path: pinned,
        library_root_path: pinned,
        batch_path: "batches/9.json"
      })

    assert Enum.all?(results, &(&1.class == :pass)), inspect(results)
    assert info.sequence == 9

    {results, nil} =
      Trust.check(%{
        source: ctx.source,
        root_path: pinned,
        library_root_path: pinned,
        batch_path: "batches/10.json"
      })

    assert Enum.find(results, &(&1.check == "batch_signature")).detail =~ "batches/10.json"
  end

  test "one flipped bit in the batch signature fails batch_signature", ctx do
    env = JSON.decode!(Signed.batch(ctx.key))
    [%{"sig" => sig} = s] = env["signatures"]
    <<first, rest::binary>> = Base.url_decode64!(sig, padding: false)
    flipped = Base.url_encode64(<<Bitwise.bxor(first, 1), rest::binary>>, padding: false)
    batch = JSON.encode!(%{env | "signatures" => [%{s | "sig" => flipped}]})

    {results, info} = run(ctx, Signed.root(ctx.key), batch)

    assert class(results, "batch_signature") == :fail
    assert class(results, "batch_threshold") == :fail
    assert class(results, "batch_expiry") == :not_exercised
    assert info == nil
    assert Result.exit_code(results) == 1
  end

  test "a batch signed by a key the root does not name fails", ctx do
    {results, info} = run(ctx, Signed.root(ctx.key), Signed.batch(Signed.key()))

    %{"batch_signature" => sig} = by_check(results)
    assert sig.class == :fail
    assert sig.detail =~ "not named"
    assert class(results, "batch_threshold") == :fail
    assert info == nil
  end

  test "a root key that is not in the batch role cannot sign a batch", ctx do
    root = Signed.root(ctx.key, batch_key: Signed.key())
    {results, _} = run(ctx, root, Signed.batch(ctx.key))
    assert class(results, "batch_signature") == :fail
  end

  test "one valid signature under a threshold of two fails batch_threshold", ctx do
    other = Signed.key()
    root = Signed.root(ctx.key, batch_keys: [ctx.key, other], batch_threshold: 2)
    {results, info} = run(ctx, root, Signed.batch(ctx.key))

    assert class(results, "batch_signature") == :pass
    assert class(results, "batch_threshold") == :fail
    assert info == nil
  end

  test "two valid signatures meet a threshold of two", ctx do
    other = Signed.key()
    root = Signed.root(ctx.key, batch_keys: [ctx.key, other], batch_threshold: 2)
    {results, info} = run(ctx, root, Signed.batch([ctx.key, other]))

    assert class(results, "batch_threshold") == :pass
    assert info.sequence == 7
  end

  test "a bad signature from a named key next to a valid one fails batch_signature", ctx do
    other = Signed.key()
    root = Signed.root(ctx.key, batch_keys: [ctx.key, other])
    env = JSON.decode!(Signed.batch([ctx.key, other]))
    [good, bad] = env["signatures"]
    bad = %{bad | "sig" => Base.url_encode64(:binary.copy(<<0>>, 64), padding: false)}
    {results, info} = run(ctx, root, JSON.encode!(%{env | "signatures" => [good, bad]}))

    assert class(results, "batch_signature") == :fail
    assert class(results, "batch_threshold") == :pass
    assert info.sequence == 7
  end

  test "a key listed under a keyid that is not its sha256 cannot sign a batch", ctx do
    {pub, _} = signer = Signed.key()
    fake_id = String.duplicate("c", 64)
    root_env = JSON.decode!(Signed.root(ctx.key))
    payload = Base.url_decode64!(root_env["payload"], padding: false) |> JSON.decode!()

    payload =
      payload
      |> put_in(["keys", fake_id], %{
        "type" => "ed25519",
        "public" => Base.url_encode64(pub, padding: false)
      })
      |> put_in(["roles", "batch", "keyids"], [fake_id])

    root = Signed.envelope(JSON.encode!(payload), [ctx.key])

    # The batch signature claims the listed (wrong) keyid.
    env = JSON.decode!(Signed.batch(signer))
    sigs = Enum.map(env["signatures"], &%{&1 | "keyid" => fake_id})
    batch = JSON.encode!(%{env | "signatures" => sigs})

    {results, info} = run(ctx, root, batch)

    assert class(results, "root_signature") == :pass
    assert class(results, "batch_signature") == :fail
    assert class(results, "batch_threshold") == :fail
    assert info == nil
  end

  test "two signatures from the same key count once against the threshold", ctx do
    other = Signed.key()
    root = Signed.root(ctx.key, batch_keys: [ctx.key, other], batch_threshold: 2)
    {results, info} = run(ctx, root, Signed.batch([ctx.key, ctx.key]))

    assert %Result{class: :fail, detail: detail} = by_check(results)["batch_threshold"]
    assert detail =~ "1 valid"
    assert info == nil
  end

  test "a batch that expires before it was issued fails batch_lifetime", ctx do
    now = DateTime.utc_now()
    batch = Signed.batch(ctx.key, issued: now, expires: DateTime.add(now, -1, :second))
    {results, _} = run(ctx, Signed.root(ctx.key), batch)

    assert %Result{class: :fail, detail: detail} = by_check(results)["batch_lifetime"]
    assert detail =~ "not after"
  end

  test "a lifetime of exactly 24 h passes batch_lifetime", ctx do
    now = DateTime.utc_now()
    batch = Signed.batch(ctx.key, issued: now, expires: DateTime.add(now, 24, :hour))
    {results, _} = run(ctx, Signed.root(ctx.key), batch)
    assert class(results, "batch_lifetime") == :pass
  end

  test "an expired batch fails batch_expiry", ctx do
    now = DateTime.utc_now()

    batch =
      Signed.batch(ctx.key,
        issued: DateTime.add(now, -2, :hour),
        expires: DateTime.add(now, -1, :hour)
      )

    {results, _} = run(ctx, Signed.root(ctx.key), batch)

    assert class(results, "batch_expiry") == :fail
    assert class(results, "batch_freshness") == :pass
    assert class(results, "batch_lifetime") == :pass
  end

  test "a batch issued 25 hours ago fails batch_freshness", ctx do
    issued = DateTime.add(DateTime.utc_now(), -25, :hour)
    batch = Signed.batch(ctx.key, issued: issued, expires: DateTime.add(issued, 24, :hour))
    {results, _} = run(ctx, Signed.root(ctx.key), batch)

    assert %Result{class: :fail, detail: detail} = by_check(results)["batch_freshness"]
    assert detail =~ "24 h"
  end

  test "a batch issued more than 300 s ahead fails batch_freshness", ctx do
    batch = Signed.batch(ctx.key, issued: DateTime.add(DateTime.utc_now(), 400, :second))
    {results, _} = run(ctx, Signed.root(ctx.key), batch)
    assert class(results, "batch_freshness") == :fail
  end

  test "a batch issued 60 s ahead passes batch_freshness", ctx do
    batch = Signed.batch(ctx.key, issued: DateTime.add(DateTime.utc_now(), 60, :second))
    {results, _} = run(ctx, Signed.root(ctx.key), batch)
    assert class(results, "batch_freshness") == :pass
  end

  test "a 7-day lifetime fails batch_lifetime", ctx do
    issued = DateTime.utc_now()
    batch = Signed.batch(ctx.key, issued: issued, expires: DateTime.add(issued, 7, :day))
    {results, _} = run(ctx, Signed.root(ctx.key), batch)

    assert class(results, "batch_lifetime") == :fail
    assert class(results, "batch_expiry") == :pass
  end

  test "a malformed batch payload fails batch_format", ctx do
    batch = Signed.envelope(~s({"version": 1, "sequence": "seven"}), [ctx.key])
    {results, info} = run(ctx, Signed.root(ctx.key), batch)

    assert class(results, "batch_signature") == :pass
    assert class(results, "batch_format") == :fail
    assert class(results, "batch_expiry") == :not_exercised
    assert info == nil
  end

  test "an unavailable batch fails and leaves the rest not exercised", ctx do
    {results, info} = run(ctx, Signed.root(ctx.key), nil)

    assert %Result{class: :fail, detail: detail} = by_check(results)["batch_signature"]
    assert detail =~ "404"
    assert class(results, "batch_lifetime") == :not_exercised
    assert info == nil
  end

  test "a pinned root that does not verify fails root_signature", ctx do
    env = JSON.decode!(Signed.root(ctx.key))
    other_sig = JSON.decode!(Signed.root(Signed.key()))["signatures"]
    root = JSON.encode!(%{env | "signatures" => other_sig})
    {results, info} = run(ctx, root, Signed.batch(ctx.key))

    assert class(results, "root_signature") == :fail
    assert class(results, "batch_signature") == :not_exercised
    assert info == nil
  end

  test "an expired pinned root fails root_expiry", ctx do
    root = Signed.root(ctx.key, expires: DateTime.add(DateTime.utc_now(), -1, :day))
    {results, _} = run(ctx, root, Signed.batch(ctx.key))
    assert class(results, "root_expiry") == :fail
  end

  test "a different served root is a miss and the pinned root is used", ctx do
    served = Signed.root(Signed.key(), version: 2)
    {results, info} = run(ctx, Signed.root(ctx.key), Signed.batch(ctx.key), served_root: served)

    assert %Result{class: :miss, detail: "served root differs; pinned root used"} =
             by_check(results)["served_root"]

    assert class(results, "batch_signature") == :pass
    assert info.root_version == 1
  end

  test "the pinned root differing from the library's fails root_pin", ctx do
    other = Path.join(ctx.tmp_dir, "library_root.json")
    File.write!(other, Signed.root(Signed.key()))
    {results, _} = run(ctx, Signed.root(ctx.key), Signed.batch(ctx.key), library_root_path: other)

    assert %Result{class: :fail, detail: detail} = by_check(results)["root_pin"]
    assert detail =~ "differs"
  end

  test "the harness pins a byte copy of the library's root" do
    assert File.read!(Trust.pinned_root_path()) == File.read!(Trust.library_root_path())
  end

  test "the default check pins the shipped root and the library's" do
    cfg = Trust.config(%{source: "http://127.0.0.1:1"})
    assert cfg.root_path == Trust.pinned_root_path()
    assert cfg.library_root_path == Trust.library_root_path()
  end

  test "the real pinned root verifies under the harness's own code" do
    {:ok, l} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)
    :gen_tcp.close(l)

    {results, info} = Trust.check(%{source: "http://127.0.0.1:#{port}", timeout_ms: 2_000})
    by = by_check(results)

    assert by["root_pin"].class == :pass
    assert by["root_signature"].class == :pass
    assert by["root_expiry"].class == :pass
    assert by["served_root"].class == :miss
    # The shipped root is tiered: no signing key list, so no batch check runs.
    assert by["signing_keys"].class == :fail
    assert by["batch_signature"].class == :not_exercised
    assert info == nil
  end

  describe "tiered roots" do
    alias ChainTest.Tiered

    @tiered_checks ~w(root_pin root_signature root_expiry served_root signing_keys batch_signature
                      batch_threshold batch_format batch_expiry batch_freshness batch_lifetime)

    setup do
      r = Tiered.new(:ed25519)
      i = Tiered.new(:p256)
      s = Tiered.new(:p256)
      root = Tiered.root_envelope(%{root: [r], intermediate: [i]}, [r])
      list = Tiered.list(%{keys: [{s, "active"}]}, [i])
      %{r: r, i: i, s: s, root: root, root_map: JSON.decode!(Tiered.payload(root)), list: list}
    end

    defp tiered(ctx, batch, opts \\ []) do
      File.mkdir_p!(Path.join(ctx.served, "keys"))

      case Keyword.get(opts, :list, ctx.list) do
        nil -> File.rm(Path.join(ctx.served, "keys/signing.json"))
        list -> File.write!(Path.join(ctx.served, "keys/signing.json"), list)
      end

      run(ctx, Keyword.get(opts, :root, ctx.root), batch)
    end

    test "a tiered root, its list and a batch a listed key signed pass every check", ctx do
      {results, info} = tiered(ctx, Tiered.batch([ctx.s]))

      assert Enum.map(results, & &1.check) == @tiered_checks
      assert Enum.all?(results, &(&1.class == :pass)), inspect(results)
      assert %{sequence: 7, root_version: 1} = info
    end

    test "a batch signed unprefixed or over another kind's prefix fails", ctx do
      for kind <- [:none, :signing_keys, :root, :offline] do
        {results, info} = tiered(ctx, Tiered.batch([ctx.s], [], kind))
        assert class(results, "batch_signature") == :fail, inspect(kind)
        assert info == nil
      end
    end

    test "a tiered root signed without the root prefix fails root_signature", ctx do
      root = Tiered.root_envelope(%{root: [ctx.r], intermediate: [ctx.i]}, [ctx.r], :none)
      {results, info} = tiered(ctx, Tiered.batch([ctx.s]), root: root)
      assert class(results, "root_signature") == :fail
      assert info == nil
    end

    test "a root with both an intermediate and a batch role, or neither, fails", ctx do
      both =
        Tiered.root_envelope(
          %{
            root: [ctx.r],
            intermediate: [ctx.i],
            extra_roles: %{"batch" => %{"keyids" => [ctx.r.keyid], "threshold" => 1}}
          },
          [ctx.r]
        )

      neither = Tiered.root_envelope(%{root: [ctx.r]}, [ctx.r])

      for root <- [both, neither] do
        {results, _} = tiered(ctx, Tiered.batch([ctx.s]), root: root)
        assert class(results, "root_signature") == :fail
        assert {:error, _} = Trust.self_verify(root)
      end
    end

    test "no list: signing_keys fails and the batch is not exercised", ctx do
      {results, info} = tiered(ctx, Tiered.batch([ctx.s]), list: nil)
      assert class(results, "signing_keys") == :fail
      assert class(results, "batch_signature") == :not_exercised
      assert info == nil
    end

    test "a list another key signed, or the intermediate signed unprefixed, fails", ctx do
      other = Tiered.new(:p256)

      for list <- [
            Tiered.list(%{keys: [{ctx.s, "active"}]}, [other]),
            Tiered.envelope(Tiered.list_payload(%{keys: [{ctx.s, "active"}]}), :none, [ctx.i]),
            Tiered.envelope(Tiered.list_payload(%{keys: [{ctx.s, "active"}]}), :batch, [ctx.i])
          ] do
        {results, _} = tiered(ctx, Tiered.batch([ctx.s]), list: list)
        assert class(results, "signing_keys") == :fail
      end
    end

    test "a revoked, unknown-status or root-named key cannot sign a batch", ctx do
      revoked = Tiered.new(:p256)
      retiring = Tiered.new(:ed25519)
      keys = [{ctx.s, "active"}, {revoked, "revoked"}, {retiring, "retiring"}, {ctx.r, "active"}]
      list = Tiered.list(%{keys: keys}, [ctx.i])
      now = DateTime.utc_now()

      assert {:ok, %{keys: usable}} = Trust.verify_list(list, ctx.root_map, now)
      assert Map.keys(usable) == [ctx.s.keyid]

      for k <- [revoked, retiring, ctx.r] do
        assert {:error, "batch signature invalid"} =
                 Trust.verify_batch(Tiered.batch([k]), list, ctx.root_map, now)
      end

      assert {:ok, _} = Trust.verify_batch(Tiered.batch([ctx.s]), list, ctx.root_map, now)
    end

    test "DER signatures of 70, 71 and 72 bytes all verify", ctx do
      payload = ChainTest.Signed.batch_payload()

      for n <- 70..72 do
        sig = Tiered.sig_of_length(ctx.s, :batch, payload, n)

        batch =
          JSON.encode!(%{
            "payload" => Base.url_encode64(payload, padding: false),
            "signatures" => [Tiered.entry(ctx.s, sig)]
          })

        assert {:ok, _} = Trust.verify_batch(batch, ctx.list, ctx.root_map, DateTime.utc_now()),
               "#{n}"
      end
    end

    test "17 signature entries sign nothing, one of them valid", ctx do
      env = JSON.decode!(ctx.list)
      payload = Tiered.payload(ctx.list)
      junk = for _ <- 1..16, do: %{"keyid" => String.duplicate("0", 64), "sig" => "AAAA"}
      seventeen = JSON.encode!(%{env | "signatures" => env["signatures"] ++ junk})
      sixteen = JSON.encode!(%{env | "signatures" => env["signatures"] ++ tl(junk)})
      now = DateTime.utc_now()

      assert {:error, "signing key list signature invalid"} =
               Trust.verify_list(seventeen, ctx.root_map, now)

      assert {:ok, %{payload: ^payload}} = Trust.verify_list(sixteen, ctx.root_map, now)

      batch = JSON.decode!(Tiered.batch([ctx.s]))
      batch = JSON.encode!(%{batch | "signatures" => batch["signatures"] ++ junk})
      assert {:error, _} = Trust.verify_batch(batch, ctx.list, ctx.root_map, now)
    end

    test "the list's size, key count, key entries and dates", ctx do
      now = DateTime.utc_now()
      list = &Tiered.list(&1, [ctx.i])
      verify = &Trust.verify_list(&1, ctx.root_map, now)
      keys = [{ctx.s, "active"}]

      big = list.(%{keys: keys, extra: %{"pad" => String.duplicate("x", 65_536)}})
      assert {:error, "signing key list signature invalid"} = verify.(big)

      many = for _ <- 1..33, do: {Tiered.new(:ed25519), "active"}
      assert {:error, "signing key list signature invalid"} = verify.(list.(%{keys: many}))
      assert {:ok, _} = verify.(list.(%{keys: Enum.take(many, 32)}))

      bad = %{ctx.s | entry: %{ctx.s.entry | "public" => "AAAA"}}

      assert {:error, "signing key list signature invalid"} =
               verify.(list.(%{keys: [{bad, "active"}]}))

      odd = %{
        ctx.s
        | keyid: String.duplicate("e", 64),
          entry: %{"type" => "ml-dsa-65", "public" => "AAAA"}
      }

      assert {:ok, %{keys: usable}} = verify.(list.(%{keys: [{odd, "active"} | keys]}))
      assert Map.keys(usable) == [ctx.s.keyid]

      ahead = DateTime.add(now, 400, :second)

      assert {:error, "clock: signing key list issued at " <> _} =
               verify.(list.(%{keys: keys, issued: ahead}))

      assert {:ok, _} = verify.(list.(%{keys: keys, issued: DateTime.add(now, 200, :second)}))

      expired = %{
        keys: keys,
        issued: DateTime.add(now, -31, :day),
        expires: DateTime.add(now, -1, :hour)
      }

      assert {:error, "signing key list expired at " <> _} = verify.(list.(expired))

      far = %{
        keys: keys,
        issued: DateTime.add(now, -1, :day),
        expires: DateTime.add(now, 36, :day)
      }

      long = %{
        keys: keys,
        issued: DateTime.add(now, -10, :day),
        expires: DateTime.add(now, 26, :day)
      }

      assert {:error, "signing key list expires too far ahead" <> _} = verify.(list.(far))
      assert {:error, "signing key list expires too far ahead" <> _} = verify.(list.(long))
    end

    test "an intermediate key the root role also names is no intermediate key", ctx do
      root = Tiered.root(%{root: [ctx.r], intermediate: [ctx.r]})
      list = Tiered.list(%{keys: [{ctx.s, "active"}]}, [ctx.r])
      assert {:error, _} = Trust.verify_list(list, root, DateTime.utc_now())
    end

    test "follows/2: tiered after tiered over the prefix only; legacy after tiered never", ctx do
      r2 = Tiered.new(:ed25519)
      v1 = ctx.root_map
      spec = %{root: [r2], intermediate: [ctx.i], version: 2}

      assert {:ok, %{"version" => 2}} = Trust.follows(Tiered.root_envelope(spec, [ctx.r, r2]), v1)
      assert {:error, _} = Trust.follows(Tiered.root_envelope(spec, [ctx.r, r2], :none), v1)
      assert {:error, _} = Trust.follows(Tiered.root_envelope(spec, [r2]), v1)

      legacy = ChainTest.Signed.root({ctx.r.public, ctx.r.private}, version: 2)
      assert {:error, _} = Trust.follows(legacy, v1)
    end

    test "a list older than the root's min_signing_keys_version is refused", ctx do
      now = DateTime.utc_now()
      floor = &Map.put(ctx.root_map, "min_signing_keys_version", &1)

      assert {:error, "signing key list version 1 is older than 5"} =
               Trust.verify_list(ctx.list, floor.(5), now)

      assert {:ok, %{version: 1}} = Trust.verify_list(ctx.list, floor.(1), now)
      assert {:ok, %{version: 1}} = Trust.verify_list(ctx.list, ctx.root_map, now)

      for bad <- [-1, "5", 1.5, nil] do
        assert {:error, why} = Trust.verify_list(ctx.list, floor.(bad), now), inspect(bad)
        assert why =~ "min_signing_keys_version"
      end
    end

    test "a root whose min_signing_keys_version is above the served list fails signing_keys",
         ctx do
      spec = %{root: [ctx.r], intermediate: [ctx.i]}

      root =
        Tiered.envelope(
          JSON.encode!(Map.put(Tiered.root(spec), "min_signing_keys_version", 2)),
          :root,
          [ctx.r]
        )

      {results, info} = tiered(ctx, Tiered.batch([ctx.s]), root: root)
      assert class(results, "signing_keys") == :fail
      assert detail(results, "signing_keys") =~ "signing key list version 1 is older than 2"
      assert info == nil
    end

    test "follows/2: the first tiered root after a legacy one needs both flavours", ctx do
      {legacy_pub, _} = ctx.key

      v1 = %{
        "version" => 1,
        "keys" => %{
          ChainTest.Signed.keyid(ctx.key) => %{
            "type" => "ed25519",
            "public" => Base.url_encode64(legacy_pub, padding: false)
          }
        },
        "roles" => %{
          "root" => %{"keyids" => [ChainTest.Signed.keyid(ctx.key)], "threshold" => 1},
          "batch" => %{"keyids" => [ChainTest.Signed.keyid(ctx.key)], "threshold" => 1}
        }
      }

      r2 = Tiered.new(:ed25519)
      old = %{type: "ed25519", keyid: ChainTest.Signed.keyid(ctx.key), private: elem(ctx.key, 1)}
      payload = JSON.encode!(Tiered.root(%{root: [r2], intermediate: [ctx.i], version: 2}))
      entry = fn key, kind -> Tiered.entry(key, Tiered.sig(key, kind, payload)) end

      env =
        &JSON.encode!(%{
          "payload" => Base.url_encode64(payload, padding: false),
          "signatures" => &1
        })

      both = env.([entry.(r2, :root), entry.(r2, :none), entry.(old, :none)])
      assert {:ok, %{"version" => 2}} = Trust.follows(both, v1)
      assert {:error, _} = Trust.follows(env.([entry.(r2, :root), entry.(old, :root)]), v1)
      assert {:error, _} = Trust.follows(env.([entry.(r2, :none), entry.(old, :none)]), v1)

      assert {:error, why} = Trust.follows(env.([entry.(r2, :root), entry.(old, :none)]), v1)
      assert why =~ "its own root role, unprefixed"
    end
  end

  describe "the envelope vectors shared with the client and the portal" do
    @vectors Path.expand("../../../../test/fixtures/envelope_vectors.json", __DIR__)

    test "every vector gives the outcome it names" do
      %{"vectors" => vectors} = @vectors |> File.read!() |> JSON.decode!()
      assert length(vectors) >= 43

      for %{"kind" => kind, "key" => key, "envelope" => env, "valid" => valid} = v <- vectors do
        keys = [key | Map.get(v, "extra_keys", [])]
        prefix = Map.get(v, "prefix", {:kind, kind})
        threshold = Map.get(v, "threshold", 1)
        result = Trust.verify_envelope(JSON.encode!(env), prefix, keys, threshold)
        assert match?({:ok, _, _}, result) == valid, "vector #{v["name"]}: #{inspect(result)}"
      end
    end
  end

  describe "manifest_sha/2" do
    test "names the document the batch's manifests names, under manifests" do
      info = %{manifests: %{"a" => "s1", "b" => "s2"}}
      assert Trust.manifest_sha(info, "a") == {"s1", "manifests"}
      assert Trust.manifest_sha(info, "b") == {"s2", "manifests"}
      assert Trust.manifest_sha(info, "c") == nil
    end
  end
end
