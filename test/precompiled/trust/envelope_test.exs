# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Trust.EnvelopeTest do
  use ExUnit.Case, async: true
  alias Precompiled.TestKeys
  alias Precompiled.Trust.Envelope

  @kinds [:root, :signing_keys, :batch, :offline]
  @payload ~s({"version":1,"sequence":7})

  defp keys_of(ks),
    do: Envelope.resolve(Map.new(ks, &{&1.keyid, &1.entry}), Enum.map(ks, & &1.keyid))

  defp one(k, sig),
    do: %{
      "payload" => TestKeys.b64(@payload),
      "signatures" => [%{"keyid" => k.keyid, "sig" => TestKeys.b64(sig)}]
    }

  test "the four prefixes are exact and none is a prefix of another" do
    assert Envelope.prefix(:root) == "precompiled-root\n"
    assert Envelope.prefix(:signing_keys) == "precompiled-signing-keys\n"
    assert Envelope.prefix(:batch) == "precompiled-batch\n"
    assert Envelope.prefix(:offline) == "precompiled-offline\n"

    for a <- @kinds,
        b <- @kinds,
        a != b,
        do: refute(String.starts_with?(Envelope.prefix(a), Envelope.prefix(b)))
  end

  for type <- [:ed25519, :p256] do
    test "#{type}: of the 4 x 4 signed and checked kinds only the diagonal verifies" do
      k = TestKeys.new(unquote(type))

      for signed <- @kinds, checked <- @kinds do
        env = TestKeys.envelope(@payload, Envelope.prefix(signed), [k])
        result = Envelope.verify(env, Envelope.prefix(checked), keys_of([k]), 1)

        if signed == checked,
          do: assert(result == {:ok, @payload, [k.keyid]}),
          else: assert(result == {:error, :below_threshold})
      end
    end

    test "#{type}: an unprefixed signature verifies under no kind" do
      k = TestKeys.new(unquote(type))
      env = TestKeys.envelope(@payload, "", [k])

      for kind <- @kinds,
          do:
            assert(
              Envelope.verify(env, Envelope.prefix(kind), keys_of([k]), 1) ==
                {:error, :below_threshold}
            )
    end
  end

  test "a keyid is the sha256 of the 32 raw bytes (ed25519) or of the 91 DER bytes (p256)" do
    e = TestKeys.new(:ed25519)
    p = TestKeys.new(:p256)
    assert byte_size(p.public) == 91
    assert {:ok, {:ed25519, raw}} = Envelope.key(e.entry, e.keyid)
    assert raw == e.public
    assert {:ok, {:p256, point}} = Envelope.key(p.entry, p.keyid)
    assert point == p.raw and byte_size(point) == 65
    assert Envelope.key(p.entry, e.keyid) == :error
    assert Envelope.key(%{p.entry | "type" => "ed25519"}, p.keyid) == :error
    assert Envelope.key(%{e.entry | "type" => "ecdsa-p256-sha256"}, e.keyid) == :error

    assert Envelope.key(%{"type" => "ecdsa-p384-sha384", "public" => p.entry["public"]}, p.keyid) ==
             :error
  end

  test "a P-384 key, a compressed point and a 90- or 92-byte SPKI never resolve" do
    p = TestKeys.new(:p256)
    {p384, _} = :crypto.generate_key(:ecdh, :secp384r1)
    p384_spki = Base.decode16!("3076301006072A8648CE3D020106052B81040022036200") <> p384
    <<header::binary-size(26), 4, xy::binary-size(64)>> = p.public

    for der <- [
          p384_spki,
          header <> <<2>> <> xy,
          binary_part(p.public, 0, 90),
          p.public <> <<0>>
        ] do
      id = TestKeys.sha256_hex(der)
      entry = %{"type" => "ecdsa-p256-sha256", "public" => TestKeys.b64(der)}
      assert Envelope.resolve(%{id => entry}, [id]) == %{}
    end
  end

  describe "ecdsa-p256-sha256 signatures" do
    setup do
      k = TestKeys.new(:p256)
      %{k: k, msg: Envelope.prefix(:batch) <> @payload}
    end

    test "DER signatures of 70, 71 and 72 bytes all verify", %{k: k, msg: msg} do
      by_len =
        Stream.repeatedly(fn -> TestKeys.sign(k, msg) end)
        |> Enum.take(400)
        |> Enum.group_by(&byte_size/1)

      assert Enum.all?([70, 71, 72], &Map.has_key?(by_len, &1))

      for len <- [70, 71, 72],
          sig <- Enum.take(by_len[len], 3),
          do:
            assert(
              {:ok, @payload, [_]} =
                Envelope.verify(one(k, sig), Envelope.prefix(:batch), keys_of([k]), 1)
            )
    end

    test "bad signatures are false, never a raise", %{k: k, msg: msg} do
      good = TestKeys.sign(k, msg)
      {r, s} = TestKeys.der_to_rs(good)

      for sig <- [
            TestKeys.sign(k, @payload),
            r <> s,
            binary_part(good, 0, byte_size(good) - 1),
            :crypto.strong_rand_bytes(72),
            :crypto.strong_rand_bytes(8),
            <<>>
          ] do
        assert Envelope.verify(one(k, sig), Envelope.prefix(:batch), keys_of([k]), 1) ==
                 {:error, :below_threshold}
      end
    end
  end

  test "random public keys and signatures never raise" do
    for _ <- 1..500 do
      id = TestKeys.sha256_hex(:crypto.strong_rand_bytes(4))
      type = Enum.random(["ed25519", "ecdsa-p256-sha256", "x", nil])
      pub = TestKeys.b64(:crypto.strong_rand_bytes(Enum.random([0, 31, 32, 65, 91, 200])))
      keys = Envelope.resolve(%{id => %{"type" => type, "public" => pub}}, [id])
      sig = TestKeys.b64(:crypto.strong_rand_bytes(Enum.random([0, 1, 64, 70, 72, 100])))

      env = %{
        "payload" => TestKeys.b64(@payload),
        "signatures" => [%{"keyid" => id, "sig" => sig}]
      }

      assert {:error, _} = Envelope.verify(env, Envelope.prefix(:batch), keys, 1)
    end
  end

  test "random 91-byte points under the p256 header resolve or not, and never raise on verify" do
    header = Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")

    for _ <- 1..200 do
      der = header <> <<4>> <> :crypto.strong_rand_bytes(64)
      id = TestKeys.sha256_hex(der)

      keys =
        Envelope.resolve(
          %{id => %{"type" => "ecdsa-p256-sha256", "public" => TestKeys.b64(der)}},
          [id]
        )

      env = %{
        "payload" => TestKeys.b64(@payload),
        "signatures" => [%{"keyid" => id, "sig" => TestKeys.b64(:crypto.strong_rand_bytes(71))}]
      }

      assert {:error, :below_threshold} = Envelope.verify(env, Envelope.prefix(:batch), keys, 1)
    end
  end

  test "more than 16 entries verify nothing, even with a valid one among them" do
    k = TestKeys.new(:ed25519)
    %{"signatures" => [good]} = env = TestKeys.envelope(@payload, Envelope.prefix(:batch), [k])
    junk = for i <- 1..16, do: %{"keyid" => "junk#{i}", "sig" => "AA"}

    assert {:ok, _, [_]} =
             Envelope.verify(
               %{env | "signatures" => [good | Enum.take(junk, 15)]},
               Envelope.prefix(:batch),
               keys_of([k]),
               1
             )

    assert Envelope.verify(
             %{env | "signatures" => [good | junk]},
             Envelope.prefix(:batch),
             keys_of([k]),
             1
           ) ==
             {:error, :too_many_signatures}
  end

  test "the threshold counts distinct keyids: one key signing twice is one" do
    a = TestKeys.new(:ed25519)
    b = TestKeys.new(:p256)
    twice = TestKeys.envelope(@payload, Envelope.prefix(:root), [a, a])
    both = TestKeys.envelope(@payload, Envelope.prefix(:root), [a, b])

    assert Envelope.verify(twice, Envelope.prefix(:root), keys_of([a, b]), 2) ==
             {:error, :below_threshold}

    assert {:ok, @payload, signers} =
             Envelope.verify(both, Envelope.prefix(:root), keys_of([a, b]), 2)

    assert signers == Enum.sort([a.keyid, b.keyid])
  end

  test "malformed envelopes" do
    for env <- [
          "",
          "[]",
          "{",
          ~s({"payload":1,"signatures":[]}),
          ~s({"payload":"***","signatures":[]}),
          %{},
          nil,
          7
        ] do
      assert {:error, _} = Envelope.verify(env, Envelope.prefix(:batch), %{}, 1)
    end
  end

  test "hostile shapes inside a well-formed envelope never raise" do
    k = TestKeys.new(:ed25519)
    %{"signatures" => [good]} = env = TestKeys.envelope(@payload, Envelope.prefix(:batch), [k])
    keys = keys_of([k])

    assert Envelope.verify(
             %{env | "signatures" => [good | good]},
             Envelope.prefix(:batch),
             keys,
             1
           ) ==
             {:error, :bad_envelope}

    for entries <- [[7], [nil], [[]], [%{"keyid" => 1, "sig" => "AA"}], [%{"keyid" => k.keyid}]],
        do:
          assert(
            Envelope.verify(%{env | "signatures" => entries}, Envelope.prefix(:batch), keys, 1) ==
              {:error, :below_threshold}
          )

    for bad_keys <- [
          %{k.keyid => :junk},
          %{k.keyid => {:ed25519, <<1, 2>>}},
          %{k.keyid => {:p256, k.public}}
        ],
        do:
          assert(
            Envelope.verify(env, Envelope.prefix(:batch), bad_keys, 1) ==
              {:error, :below_threshold}
          )

    for threshold <- [0, -1, 1.0, nil],
        do:
          assert(
            Envelope.verify(env, Envelope.prefix(:batch), keys, threshold) ==
              {:error, :bad_envelope}
          )

    assert Envelope.resolve(%{k.keyid => k.entry}, [k.keyid | :tail]) == %{}
    assert Envelope.resolve([], [k.keyid]) == %{}
    assert Envelope.decode_payload(%{"payload" => "***"}) == :error
    assert Envelope.decode_payload(env) == {:ok, @payload}
  end

  describe "weak and malformed keys never count" do
    @ed_p 2 ** 255 - 19
    # libsodium's small-order blocklist: the eight torsion points and the non-canonical forms of 0, 1.
    @small_order [
      0,
      1,
      0x05FC536D880238B13933C6D305ACDFD5F098EFF289F4C345B027B2C28F95E826,
      0x7A03AC9277FDC74EC6CC392CFA53202A0F67100D760B3CBA4FD84D3D706A17C7,
      @ed_p - 1,
      @ed_p,
      @ed_p + 1
    ]

    defp le32(i), do: <<i::little-size(256)>>

    defp ed_entry(raw),
      do: {TestKeys.sha256_hex(raw), %{"type" => "ed25519", "public" => TestKeys.b64(raw)}}

    test "small-order Ed25519 points never resolve, with either sign bit" do
      assert Enum.at(@small_order, 2) + Enum.at(@small_order, 3) == @ed_p

      for y <- @small_order, sign <- [0, 1] do
        <<low::binary-size(31), top>> = le32(y)
        {id, entry} = ed_entry(low <> <<Bitwise.bor(top, sign * 0x80)>>)
        assert Envelope.key(entry, id) == :error, "y=#{y} sign=#{sign}"
      end
    end

    defp ed_pow(b, e), do: :binary.decode_unsigned(:crypto.mod_pow(b, e, @ed_p))

    test "an Ed25519 y with no x on the curve never resolves; one with an x does" do
      d = Integer.mod(-121_665 * ed_pow(121_666, @ed_p - 2), @ed_p)

      outcomes =
        for y <- 2..40, sign <- [0, 1] do
          u = Integer.mod(y * y - 1, @ed_p)
          v = Integer.mod(d * y * y + 1, @ed_p)
          point? = ed_pow(Integer.mod(u * ed_pow(v, @ed_p - 2), @ed_p), div(@ed_p - 1, 2)) == 1
          <<low::binary-size(31), top>> = le32(y)
          raw = low <> <<Bitwise.bor(top, sign * 0x80)>>
          {id, entry} = ed_entry(raw)
          expected = if point?, do: {:ok, {:ed25519, raw}}, else: :error
          assert Envelope.key(entry, id) == expected, "y=#{y} sign=#{sign}"
          point?
        end

      assert true in outcomes and false in outcomes
      {id, entry} = ed_entry(le32(2))
      assert Envelope.key(entry, id) == :error
    end

    test "a non-canonical Ed25519 encoding (y >= p) never resolves" do
      for y <- (@ed_p + 2)..(@ed_p + 18), sign <- [0, 1] do
        <<low::binary-size(31), top>> = le32(y)
        {id, entry} = ed_entry(low <> <<Bitwise.bor(top, sign * 0x80)>>)
        assert Envelope.key(entry, id) == :error, "y=p+#{y - @ed_p} sign=#{sign}"
      end
    end

    test "the identity key with a forged signature verifies nothing, even in a hand-built key map" do
      identity = le32(1)
      id = TestKeys.sha256_hex(identity)
      forged = identity <> <<0::256>>
      env = one(%{keyid: id}, forged)

      assert Envelope.resolve(%{id => elem(ed_entry(identity), 1)}, [id]) == %{}

      assert Envelope.verify(env, Envelope.prefix(:batch), %{id => {:ed25519, identity}}, 1) ==
               {:error, :below_threshold}

      alias_raw = le32(@ed_p + 1)
      {alias_id, _} = ed_entry(alias_raw)

      both = %{
        env
        | "signatures" =>
            env["signatures"] ++ [%{"keyid" => alias_id, "sig" => TestKeys.b64(forged)}]
      }

      keys = %{id => {:ed25519, identity}, alias_id => {:ed25519, alias_raw}}
      assert Envelope.verify(both, Envelope.prefix(:batch), keys, 1) == {:error, :below_threshold}
    end

    test "an off-curve P-256 point never resolves" do
      header = Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
      p = TestKeys.new(:p256)
      <<4, x::binary-size(32), yi::256>> = p.raw

      for point <- [
            <<4>> <> :binary.copy(<<1>>, 64),
            <<4, 0::512>>,
            <<4>> <> x <> <<rem(yi + 1, 2 ** 256)::256>>,
            <<4>> <> :binary.copy(<<0xFF>>, 64)
          ] do
        der = header <> point
        id = TestKeys.sha256_hex(der)
        entry = %{"type" => "ecdsa-p256-sha256", "public" => TestKeys.b64(der)}
        assert Envelope.key(entry, id) == :error
      end

      assert {:ok, {:p256, _}} = Envelope.key(p.entry, p.keyid)
    end

    test "a key map whose keyid does not name its key counts nothing" do
      k = TestKeys.new(:ed25519)
      %{"signatures" => [entry]} = env = TestKeys.envelope(@payload, Envelope.prefix(:root), [k])
      {:ok, key} = Envelope.key(k.entry, k.keyid)

      assert Envelope.verify(env, Envelope.prefix(:root), %{k.keyid => key}, 1) ==
               {:ok, @payload, [k.keyid]}

      relabelled = %{env | "signatures" => [%{entry | "keyid" => "a"}, %{entry | "keyid" => "b"}]}

      assert Envelope.verify(relabelled, Envelope.prefix(:root), %{"a" => key, "b" => key}, 1) ==
               {:error, :below_threshold}
    end
  end

  describe "one key counts once" do
    @n 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551

    defp der_int(i) do
      bytes = :binary.encode_unsigned(i)
      bytes = if :binary.first(bytes) >= 0x80, do: <<0>> <> bytes, else: bytes
      <<2, byte_size(bytes)>> <> bytes
    end

    defp rs_to_der(r, s) do
      body = der_int(r) <> der_int(s)
      <<0x30, byte_size(body)>> <> body
    end

    test "two different P-256 signatures by one key and a high-S copy never meet threshold 2" do
      k = TestKeys.new(:p256)
      msg = Envelope.prefix(:batch) <> @payload
      s1 = TestKeys.sign(k, msg)
      s2 = TestKeys.sign(k, msg)
      assert s1 != s2
      {<<r::256>>, <<s::256>>} = TestKeys.der_to_rs(s1)
      high = rs_to_der(r, @n - s)
      assert high != s1

      assert {:ok, @payload, [_]} =
               Envelope.verify(one(k, high), Envelope.prefix(:batch), keys_of([k]), 1)

      entries = for sig <- [s1, s2, high], do: %{"keyid" => k.keyid, "sig" => TestKeys.b64(sig)}
      env = %{"payload" => TestKeys.b64(@payload), "signatures" => entries}

      assert {:ok, @payload, [id]} =
               Envelope.verify(env, Envelope.prefix(:batch), keys_of([k]), 1)

      assert id == k.keyid

      assert Envelope.verify(env, Envelope.prefix(:batch), keys_of([k]), 2) ==
               {:error, :below_threshold}
    end
  end

  test "only the four prefixes are accepted: an empty or truncated prefix is malformed" do
    k = TestKeys.new(:ed25519)

    for prefix <- ["", "precompiled-batch", "precompiled-", "precompiled-batch\n\n", "x"] do
      env = TestKeys.envelope(@payload, prefix, [k])
      assert Envelope.verify(env, prefix, keys_of([k]), 1) == {:error, :bad_envelope}
    end
  end

  describe "vectors shared with the portal" do
    @vectors Path.expand("../../fixtures/envelope_vectors.json", __DIR__)

    test "every vector gives the outcome it names" do
      %{"vectors" => vectors} = @vectors |> File.read!() |> :json.decode()
      assert length(vectors) >= 43
      assert Enum.count(vectors, & &1["valid"]) >= 15

      for %{"kind" => kind, "key" => key, "envelope" => env, "valid" => valid} = v <- vectors do
        all = [key | Map.get(v, "extra_keys", [])]
        keys = Envelope.resolve(Map.new(all, &{&1["keyid"], &1}), Enum.map(all, & &1["keyid"]))
        prefix = Map.get(v, "prefix", Envelope.prefix(String.to_existing_atom(kind)))
        result = Envelope.verify(env, prefix, keys, Map.get(v, "threshold", 1))
        assert match?({:ok, _, _}, result) == valid, "vector #{v["name"]}: #{inspect(result)}"
      end
    end
  end
end
