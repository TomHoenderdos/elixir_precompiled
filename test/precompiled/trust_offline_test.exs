# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.TrustOfflineTest do
  use ExUnit.Case, async: false
  alias Precompiled.{Fixture, TestKeys, Trust}

  @moduletag :tmp_dir

  @sha String.duplicate("a", 64)
  @ten_years 10 * 365 * 86_400

  setup %{tmp_dir: dir} do
    fixture = Fixture.new(dir, offline_key: true)
    config = config(dir, fixture, "home")
    {:ok, root} = Trust.load_root(config)
    %{fixture: fixture, config: config, root: root}
  end

  defp config(dir, fixture, home) do
    %{
      source: "file://" <> dir,
      root_path: fixture.root_path,
      home: Path.join(dir, home),
      state_key: "device"
    }
  end

  defp key() do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    %{keyid: Fixture.sha(pub), public: pub, private: priv}
  end

  defp entry(k), do: {k.keyid, %{"type" => "ed25519", "public" => Fixture.b64(k.public)}}

  # A root signed by `root_key` with the given extra keys and roles, written
  # as the shipped root of a fresh config under `dir/name`.
  defp custom_root(dir, name, root_key, keys, roles, expires \\ "2030-01-01T00:00:00Z") do
    sub = Path.join(dir, name)
    File.mkdir_p!(sub)
    intermediate = Precompiled.TestKeys.new(:p256)

    payload =
      %{
        "version" => 1,
        "expires" => expires,
        "keys" =>
          Map.new([entry(root_key) | Enum.map(keys, &entry/1)])
          |> Map.put(intermediate.keyid, intermediate.entry),
        "roles" =>
          Map.merge(
            %{
              "root" => %{"keyids" => [root_key.keyid], "threshold" => 1},
              "intermediate" => %{"keyids" => [intermediate.keyid], "threshold" => 1}
            },
            roles
          )
      }
      |> :json.encode()
      |> IO.iodata_to_binary()

    path = Path.join(sub, "root.json")
    File.write!(path, :json.encode(Fixture.sign(payload, [root_key], :root)))
    c = config(sub, %{root_path: path}, "home")
    {:ok, root} = Trust.load_root(c)
    {c, root}
  end

  defp envelope(payload, signers) do
    payload
    |> :json.encode()
    |> IO.iodata_to_binary()
    |> Fixture.sign(signers, :offline)
    |> :json.encode()
    |> IO.iodata_to_binary()
  end

  defp doc(overrides) do
    Map.merge(
      %{
        "version" => 1,
        "kind" => "offline",
        "sequence" => 5,
        "issued" => "2026-11-09T00:00:00Z",
        "manifests" => %{"recon" => @sha}
      },
      overrides
    )
  end

  describe "an offline document that verifies" do
    test "verifies with no expiry and no clock", %{fixture: f, config: c, root: root} do
      body = Fixture.offline_document(f, %{"recon" => @sha}, sequence: 10)

      assert {:ok,
              %{
                offline: true,
                sequence: 10,
                manifests: %{"recon" => @sha},
                content: nil,
                systems: nil
              }} = Trust.verify_offline(c, root, body)

      # Years later, a skewed clock changes nothing.
      assert {:ok, _} =
               Trust.verify_offline(Map.put(c, :clock_offset_seconds, @ten_years), root, body)

      # Nor a clock before this library was built.
      assert {:ok, _} =
               Trust.verify_offline(Map.put(c, :clock_offset_seconds, -@ten_years), root, body)
    end

    test "an issued time years in the past or the future plays no part",
         %{fixture: f, config: c, root: root} do
      old = envelope(doc(%{"sequence" => 1, "issued" => "2001-01-01T00:00:00Z"}), [f.offline_key])
      assert {:ok, %{sequence: 1}} = Trust.verify_offline(c, root, old)

      future =
        envelope(doc(%{"sequence" => 2, "issued" => "2099-01-01T00:00:00Z"}), [f.offline_key])

      assert {:ok, %{sequence: 2}} = Trust.verify_offline(c, root, future)
    end

    test "with a root that expired long ago, on the offline path", %{tmp_dir: dir} do
      sub = Path.join(dir, "expired") |> tap(&File.mkdir_p!/1)
      f = Fixture.new(sub, offline_key: true, root_expires: "2020-01-01T00:00:00Z")
      c = config(sub, f, "home")

      assert {:error, "root document at " <> _} = Trust.load_root(c)
      assert {:ok, root} = Trust.load_root(c, offline: true)
      assert root["expires"] == "2020-01-01T00:00:00Z"

      body = Fixture.offline_document(f, %{"recon" => @sha}, sequence: 3)
      assert {:ok, %{sequence: 3}} = Trust.verify_offline(c, root, body)

      skewed = Map.put(c, :clock_offset_seconds, @ten_years)
      assert {:ok, ^root} = Trust.load_root(skewed, offline: true)
      assert {:ok, %{sequence: 3}} = Trust.verify_offline(skewed, root, body)
    end

    test "an equal sequence is accepted and a higher one raises the floor",
         %{fixture: f, config: c, root: root} do
      assert {:ok, _} =
               Trust.verify_offline(c, root, Fixture.offline_document(f, %{}, sequence: 9))

      assert {:ok, _} =
               Trust.verify_offline(c, root, Fixture.offline_document(f, %{}, sequence: 9))

      assert {:ok, _} =
               Trust.verify_offline(c, root, Fixture.offline_document(f, %{}, sequence: 12))

      dir = Trust.state_dir(c, root)
      assert File.read!(Path.join(dir, "offline_state")) == "12"
    end

    test "keeps its own floor, apart from the batch sequence", %{
      fixture: f,
      config: c,
      root: root
    } do
      dir = Trust.state_dir(c, root)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "state"), "1000")

      assert {:ok, %{sequence: 5}} =
               Trust.verify_offline(c, root, Fixture.offline_document(f, %{}, sequence: 5))

      assert File.read!(Path.join(dir, "state")) == "1000"
    end

    test "the floor never drops when a stored one is higher than this document",
         %{fixture: f, config: c, root: root} do
      dir = Trust.state_dir(c, root)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "offline_state"), "7")

      assert {:ok, _} =
               Trust.verify_offline(c, root, Fixture.offline_document(f, %{}, sequence: 7))

      assert File.read!(Path.join(dir, "offline_state")) == "7"
    end
  end

  describe "offline documents (tiered root)" do
    test "signed by the offline key over the offline prefix: accepted with no list and no clock",
         %{fixture: f, config: c} do
      body = Fixture.offline_document(f, %{"jason" => @sha})
      Fixture.withdraw_signing_keys(f)
      {:ok, root} = Trust.load_root(c, offline: true)
      skewed = Map.put(c, :clock_offset_seconds, 50 * 365 * 86_400)

      assert {:ok, %{offline: true, manifests: %{"jason" => @sha}}} =
               Trust.verify_offline(skewed, root, body)

      refute File.exists?(Path.join(Trust.state_dir(c, root), "signing_keys.json"))
    end

    test "signed without a prefix, or over another document's prefix: refused",
         %{fixture: f, config: c} do
      {:ok, root} = Trust.load_root(c, offline: true)
      payload = Fixture.offline_payload(f, %{"jason" => @sha})

      for prefix <- [
            "",
            "precompiled-batch\n",
            "precompiled-root\n",
            "precompiled-signing-keys\n",
            "precompiled-offline",
            "precompiled-offline\r\n"
          ] do
        env = TestKeys.encode(TestKeys.envelope(payload, prefix, [f.offline_key]))

        assert Trust.verify_offline(c, root, env) ==
                 {:error, "offline document signature invalid"},
               "accepted prefix #{inspect(prefix)}"
      end

      env = TestKeys.encode(TestKeys.envelope(payload, "precompiled-offline\n", [f.offline_key]))
      assert {:ok, %{offline: true}} = Trust.verify_offline(c, root, env)
    end

    test "an unprefixed signature beside a prefixed one by the same key counts once",
         %{fixture: f, config: c} do
      {:ok, root} = Trust.load_root(c, offline: true)
      payload = Fixture.offline_payload(f, %{"jason" => @sha})
      good = TestKeys.envelope(payload, "precompiled-offline\n", [f.offline_key])
      bare = TestKeys.envelope(payload, "", [f.offline_key])

      for sigs <- [
            bare["signatures"] ++ good["signatures"],
            good["signatures"] ++ bare["signatures"]
          ] do
        env = TestKeys.encode(%{good | "signatures" => sigs})
        assert {:ok, %{offline: true}} = Trust.verify_offline(c, root, env)
      end

      only_bare =
        TestKeys.encode(%{good | "signatures" => bare["signatures"] ++ bare["signatures"]})

      assert Trust.verify_offline(c, root, only_bare) ==
               {:error, "offline document signature invalid"}
    end
  end

  describe "keys only from the offline role" do
    test "signed by the batch key instead of the offline role: refused",
         %{fixture: f, config: c, root: root} do
      body = Fixture.offline_document(f, %{}, sequence: 1, signers: [f.key])
      assert {:error, "offline document signature invalid"} = Trust.verify_offline(c, root, body)
    end

    test "signed by an unknown key: refused", %{fixture: f, config: c, root: root} do
      body = Fixture.offline_document(f, %{}, sequence: 1, signers: [key()])
      assert {:error, "offline document signature invalid"} = Trust.verify_offline(c, root, body)
    end

    test "an unsigned document is refused", %{fixture: f, config: c, root: root} do
      body = Fixture.offline_document(f, %{}, sequence: 1, signers: [])
      assert {:error, "offline document signature invalid"} = Trust.verify_offline(c, root, body)
    end

    test "a payload changed after signing is refused", %{fixture: f, config: c, root: root} do
      env = Fixture.offline_document(f, %{"recon" => @sha}, sequence: 4) |> :json.decode()

      forged =
        doc(%{"sequence" => 4, "manifests" => %{"recon" => String.duplicate("b", 64)}})
        |> :json.encode()
        |> IO.iodata_to_binary()

      body =
        env
        |> Map.put("payload", Fixture.b64(forged))
        |> :json.encode()
        |> IO.iodata_to_binary()

      assert {:error, "offline document signature invalid"} = Trust.verify_offline(c, root, body)
    end

    test "a root without an offline role refuses every offline document", %{tmp_dir: dir} do
      f = Fixture.new(Path.join(dir, "plain") |> tap(&File.mkdir_p!/1))
      c = config(dir, f, "h2")
      {:ok, root} = Trust.load_root(c)
      assert {:error, "root has no offline role"} = Trust.verify_offline(c, root, "{}")

      # Even one signed by the root and batch key.
      body = envelope(doc(%{}), [f.root_key, f.key])
      assert {:error, "root has no offline role"} = Trust.verify_offline(c, root, body)
    end

    test "an offline role that names only the online key is no offline role", %{tmp_dir: dir} do
      k = key()

      {c, root} =
        custom_root(dir, "shared", k, [], %{
          "offline" => %{"keyids" => [k.keyid], "threshold" => 1}
        })

      body = envelope(doc(%{}), [k])
      assert {:error, "root has no offline role"} = Trust.verify_offline(c, root, body)
    end

    test "the online key in the offline role next to an offline key never counts",
         %{tmp_dir: dir} do
      k = key()
      off = key()

      {c, root} =
        custom_root(dir, "mixed", k, [off], %{
          "offline" => %{"keyids" => [off.keyid, k.keyid], "threshold" => 1}
        })

      assert {:error, "offline document signature invalid"} =
               Trust.verify_offline(c, root, envelope(doc(%{}), [k]))

      assert {:ok, _} = Trust.verify_offline(c, root, envelope(doc(%{}), [off]))
    end

    test "a key another role names is never an offline key, whatever the role", %{tmp_dir: dir} do
      k = key()
      other = key()

      {c, root} =
        custom_root(dir, "other", k, [other], %{
          "targets" => %{"keyids" => [other.keyid], "threshold" => 1},
          "offline" => %{"keyids" => [other.keyid], "threshold" => 1}
        })

      assert {:error, "root has no offline role"} =
               Trust.verify_offline(c, root, envelope(doc(%{}), [other]))
    end

    test "threshold zero is no offline role", %{tmp_dir: dir} do
      k = key()
      off = key()

      {c, root} =
        custom_root(dir, "zero", k, [off], %{
          "offline" => %{"keyids" => [off.keyid], "threshold" => 0}
        })

      assert {:error, "root has no offline role"} =
               Trust.verify_offline(c, root, envelope(doc(%{}), [off]))
    end

    test "a keyid listed twice or signing twice counts once", %{tmp_dir: dir} do
      k = key()
      off = key()

      {c, root} =
        custom_root(dir, "twice", k, [off], %{
          "offline" => %{"keyids" => [off.keyid, off.keyid], "threshold" => 2}
        })

      assert {:error, "offline document signature invalid"} =
               Trust.verify_offline(c, root, envelope(doc(%{}), [off, off]))
    end

    test "a threshold of two needs two distinct offline keys", %{tmp_dir: dir} do
      k = key()
      a = key()
      b = key()

      {c, root} =
        custom_root(dir, "two", k, [a, b], %{
          "offline" => %{"keyids" => [a.keyid, b.keyid], "threshold" => 2}
        })

      assert {:error, "offline document signature invalid"} =
               Trust.verify_offline(c, root, envelope(doc(%{}), [a, k]))

      assert {:ok, _} = Trust.verify_offline(c, root, envelope(doc(%{}), [a, b]))
    end
  end

  describe "the sequence floor" do
    test "a lower sequence than one seen is refused", %{fixture: f, config: c, root: root} do
      assert {:ok, _} =
               Trust.verify_offline(c, root, Fixture.offline_document(f, %{}, sequence: 9))

      assert {:error, "offline sequence 8 is below 9"} =
               Trust.verify_offline(c, root, Fixture.offline_document(f, %{}, sequence: 8))
    end

    test "the floor survives a new process: it is read from the state dir",
         %{fixture: f, config: c, root: root} do
      dir = Trust.state_dir(c, root)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "offline_state"), "1762646400")

      assert {:error, "offline sequence 1762646399 is below 1762646400"} =
               Trust.verify_offline(
                 c,
                 root,
                 Fixture.offline_document(f, %{}, sequence: 1_762_646_399)
               )
    end

    # Written before the floor was scoped to the offline role: it binds
    # every offline role, as a batch floor without its role does.
    test "an offline_state without its role binds any offline role",
         %{fixture: f, config: c, root: root} do
      dir = Trust.state_dir(c, root)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "offline_state"), "9")

      assert {:error, "offline sequence 8 is below 9"} =
               Trust.verify_offline(c, root, Fixture.offline_document(f, %{}, sequence: 8))

      assert {:ok, _} =
               Trust.verify_offline(c, root, Fixture.offline_document(f, %{}, sequence: 9))

      assert File.exists?(Path.join(dir, "offline_state_role"))
    end

    test "a state dir that cannot be written refuses the document",
         %{fixture: f, config: c, root: root} do
      File.write!(c.home, "not a directory")

      assert {:error, "state dir unwritable: " <> _} =
               Trust.verify_offline(c, root, Fixture.offline_document(f, %{}, sequence: 1))
    end
  end

  describe "malformed documents" do
    test "a document that is a batch (kind missing) is malformed",
         %{fixture: f, config: c, root: root} do
      payload =
        :json.encode(%{
          "version" => 1,
          "sequence" => 3,
          "manifests" => %{}
        })
        |> IO.iodata_to_binary()

      body =
        Fixture.sign(payload, [f.offline_key], :offline)
        |> :json.encode()
        |> IO.iodata_to_binary()

      assert {:error, "offline document malformed"} = Trust.verify_offline(c, root, body)
    end

    test "every wrong field shape is malformed", %{fixture: f, config: c, root: root} do
      for overrides <- [
            %{"kind" => "batch"},
            %{"version" => 2},
            %{"sequence" => "5"},
            %{"sequence" => 5.0},
            %{"sequence" => 0},
            %{"sequence" => -1},
            %{"manifests" => []},
            %{"manifests" => nil},
            %{"manifests" => %{"recon" => "short"}},
            %{"manifests" => %{"recon" => String.duplicate("A", 64)}},
            %{"manifests" => %{"../recon" => @sha}},
            %{"manifests" => %{"recon" => 1}}
          ] do
        body = envelope(doc(overrides), [f.offline_key])

        assert {:error, "offline document malformed"} = Trust.verify_offline(c, root, body),
               "accepted #{inspect(overrides)}"
      end

      for key <- ["kind", "version", "sequence", "manifests"] do
        body = envelope(Map.delete(doc(%{}), key), [f.offline_key])
        assert {:error, "offline document malformed"} = Trust.verify_offline(c, root, body)
      end

      refute File.exists?(Path.join(Trust.state_dir(c, root), "offline_state"))
    end

    # A signer before the single manifest format wrote `manifests_v2` beside
    # a `manifests` that names documents of the retired shape: refused whole,
    # and its sequence is not adopted.
    test "a document that still carries manifests_v2 is refused",
         %{fixture: f, config: c, root: root} do
      for retired <- [%{}, %{"recon" => @sha}] do
        body = Fixture.offline_document(f, %{}, sequence: 3, extra: %{"manifests_v2" => retired})

        assert {:error, "offline document is from a signer before the single manifest format"} =
                 Trust.verify_offline(c, root, body)
      end

      refute File.exists?(Path.join(Trust.state_dir(c, root), "offline_state"))
    end

    test "a signed payload that is not a JSON object is malformed",
         %{fixture: f, config: c, root: root} do
      for payload <- ["not json", "[1,2]", "5"] do
        body =
          Fixture.sign(payload, [f.offline_key], :offline)
          |> :json.encode()
          |> IO.iodata_to_binary()

        assert {:error, "offline document malformed"} = Trust.verify_offline(c, root, body)
      end
    end

    test "a body that is not an envelope is refused", %{config: c, root: root} do
      for body <- ["", "not json", "[]", ~s({"payload": 1})] do
        assert {:error, "offline document signature invalid"} =
                 Trust.verify_offline(c, root, body)
      end
    end
  end

  describe "the source an offline document is read from" do
    test "an https source is refused and the floor is not written",
         %{fixture: f, config: c, root: root} do
      body = Fixture.offline_document(f, %{"recon" => @sha}, sequence: 10)
      https = Map.put(c, :source, "https://example.com")

      assert {:error, "offline documents are only read from a file:// source"} =
               Trust.verify_offline(https, root, body)

      refute File.exists?(Path.join(Trust.state_dir(c, root), "offline_state"))
    end

    test "a file:// source is accepted", %{fixture: f, config: c, root: root} do
      body = Fixture.offline_document(f, %{"recon" => @sha}, sequence: 1)
      assert {:ok, %{sequence: 1}} = Trust.verify_offline(c, root, body)
    end
  end

  describe "a trusted root that cannot be read" do
    test "is reported distinctly from a malformed document",
         %{fixture: f, config: c, root: root} do
      body = Fixture.offline_document(f, %{"recon" => @sha}, sequence: 10)
      unreadable = Map.put(c, :root_path, Path.join(c.home, "no-such-root.json"))

      assert {:error, "cannot read trusted root"} = Trust.verify_offline(unreadable, root, body)
    end
  end

  describe "the bundle's root on the offline path" do
    setup %{fixture: f} do
      next = key()

      expired =
        Fixture.root_payload(f.root_key.keyid, f.root_key.public, "2020-01-01T00:00:00Z", 2, next)

      %{next: next, expired_env: Fixture.sign(expired, [f.root_key], :root)}
    end

    test "a newer root that expired is adopted for offline use only",
         %{config: c, root: root, expired_env: env, next: next} do
      fetch = fn _url -> {:ok, env |> :json.encode() |> IO.iodata_to_binary()} end

      assert {:ok, %{"version" => 1}} = Trust.update_root(c, root, fetch)
      assert {:ok, %{"version" => 2} = v2} = Trust.update_root(c, root, fetch, offline: true)

      # Online, the root in use has expired; offline it is still the root.
      assert {:error, "cached root expired at 2020-01-01T00:00:00Z"} = Trust.load_root(c)
      assert {:ok, ^v2} = Trust.load_root(c, offline: true)

      body = envelope(doc(%{"sequence" => 1}), [next])
      assert {:ok, %{sequence: 1}} = Trust.verify_offline(c, v2, body)
    end

    test "a root that does not chain is never adopted, offline or not",
         %{config: c, root: root, next: next} do
      stranger = key()

      foreign =
        Fixture.root_payload(stranger.keyid, stranger.public, "2030-01-01T00:00:00Z", 2, next)
        |> Fixture.sign([stranger], :root)
        |> :json.encode()
        |> IO.iodata_to_binary()

      assert {:ok, ^root} = Trust.update_root(c, root, fn _ -> {:ok, foreign} end, offline: true)
      assert {:ok, ^root} = Trust.load_root(c, offline: true)
    end
  end

  describe "the split root v2 of the key ceremony, from a bundle" do
    # Firmware ships v1 (one key, no offline role). The bundle's root.json
    # is v2: root {ra, rb}, batch {b1}, offline {o}, signed by v1's key and ra.
    # `offline: :root_a` names the root key ra in the offline role too.
    defp split_setup(dir, v2_opts \\ [], offline \\ nil) do
      [k1, ra, rb, b1, o] = for _ <- 1..5, do: key()
      fw = Path.join(dir, "fw")
      File.mkdir_p!(fw)
      v1 = Fixture.root_payload(k1.keyid, k1.public, Fixture.in_a_year(), 1)
      File.write!(Path.join(fw, "root.json"), :json.encode(Fixture.sign(v1, [k1], :root)))
      bundle = Path.join(dir, "bundle")
      File.mkdir_p!(bundle)
      offline_keys = if offline == :root_a, do: [ra], else: [o]

      v2 =
        Fixture.split_root_payload([ra, rb], [b1], offline_keys, Fixture.in_a_year(), 2, v2_opts)

      File.write!(Path.join(bundle, "root.json"), :json.encode(Fixture.sign(v2, [k1, ra], :root)))

      config = %{
        source: "file://" <> bundle,
        except: [],
        root_path: Path.join(fw, "root.json"),
        home: Path.join(dir, "home"),
        bundle: true,
        root_check_stamp: false
      }

      {:ok, v1_root} = Trust.load_root(config, offline: true)

      {:ok, root} =
        Trust.update_root(config, v1_root, &Precompiled.Fetch.get_body/1, offline: true)

      %{config: config, root: root, k1: k1, ra: ra, rb: rb, b1: b1, o: o}
    end

    defp doc(o, signers),
      do:
        Fixture.offline_document(%{offline_key: o}, %{"recon" => String.duplicate("a", 64)},
          signers: signers
        )

    test "v2 is adopted from the bundle; only its offline key signs an offline document", %{
      tmp_dir: dir
    } do
      s = split_setup(dir)
      assert s.root["version"] == 2

      assert {:ok, %{offline: true, manifests: %{"recon" => _}}} =
               Trust.verify_offline(s.config, s.root, doc(s.o, [s.o]))

      for k <- [s.k1, s.ra, s.rb, s.b1] do
        assert {:error, "offline document signature invalid"} =
                 Trust.verify_offline(s.config, s.root, doc(s.o, [k]))
      end
    end

    test "a bundle's v2 that lives over 400 days is not adopted: no offline role, every document refused",
         %{tmp_dir: dir} do
      issued = DateTime.utc_now() |> DateTime.add(-100, :day) |> DateTime.to_iso8601()
      s = split_setup(dir, issued: issued)
      assert s.root["version"] == 1

      assert {:error, "root has no offline role"} =
               Trust.verify_offline(s.config, s.root, doc(s.o, [s.o]))
    end

    # A leaked offline key signs a document at a huge sequence; a root that
    # replaces the offline role must let the new offline key's documents in
    # from their own sequence, and keep refusing the leaked key.
    test "a floor a replaced offline key raised does not bind the next offline key", %{
      tmp_dir: dir
    } do
      s = split_setup(dir)
      leaked = Fixture.offline_document(%{offline_key: s.o}, %{}, sequence: 1_000_000_000)
      assert {:ok, %{sequence: 1_000_000_000}} = Trust.verify_offline(s.config, s.root, leaked)

      o2 = key()

      v3 =
        Fixture.split_root_payload([s.ra, s.rb], [s.b1], [o2], Fixture.in_a_year(), 3)

      bundle = String.replace_prefix(s.config.source, "file://", "")
      File.write!(Path.join(bundle, "root.json"), :json.encode(Fixture.sign(v3, [s.ra], :root)))

      {:ok, v3_root} =
        Trust.update_root(s.config, s.root, &Precompiled.Fetch.get_body/1, offline: true)

      assert v3_root["version"] == 3

      assert {:ok, %{sequence: 1}} =
               Trust.verify_offline(s.config, v3_root, doc(o2, [o2]))

      assert {:ok, %{sequence: 2}} =
               Trust.verify_offline(
                 s.config,
                 v3_root,
                 Fixture.offline_document(%{offline_key: o2}, %{}, sequence: 2)
               )

      assert {:error, "offline sequence 1 is below 2"} =
               Trust.verify_offline(s.config, v3_root, doc(o2, [o2]))

      assert {:error, "offline document signature invalid"} =
               Trust.verify_offline(s.config, v3_root, leaked)
    end

    # A key another role names is never an offline key.
    test "an offline role naming a root key is no offline role", %{tmp_dir: dir} do
      s = split_setup(dir, [], :root_a)
      assert s.root["version"] == 2

      assert {:error, "root has no offline role"} =
               Trust.verify_offline(s.config, s.root, doc(s.ra, [s.ra]))
    end
  end
end
