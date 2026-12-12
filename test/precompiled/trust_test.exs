# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.TrustTest do
  use ExUnit.Case, async: false
  alias Precompiled.Fixture, as: F
  alias Precompiled.Trust
  @moduletag :tmp_dir

  setup_all do
    start_supervised!(Precompiled.TestServer)
    :ok
  end

  setup %{tmp_dir: dir} do
    f = F.new(dir)

    config = %{
      source: F.base_url(),
      except: [],
      root_path: f.root_path,
      home: Path.join(dir, "home"),
      fetch_retry_waits_ms: [0, 0]
    }

    %{f: f, config: config, fetch: &fetch/1}
  end

  defp shipped(config) do
    config.root_path
    |> File.read!()
    |> :json.decode()
    |> Map.fetch!("payload")
    |> Base.url_decode64!(padding: false)
    |> :json.decode()
  end

  defp state_dir(config), do: Trust.state_dir(config, shipped(config))

  # The batch under the signing key list the fixture serves, as the root in
  # use reads it (Check stores and judges the list; see check_list_test.exs).
  defp fetch_batch_cached(config, root, fetch) do
    {:ok, list} = Precompiled.Trust.SigningKeys.verify_signed(F.get(:signing_keys), root)
    Trust.fetch_batch_cached(config, root, list, fetch)
  end

  defp fetch(url) do
    case Precompiled.HTTP.get(url) do
      {:ok, body} -> {:ok, body}
      other -> other
    end
  end

  test "a run that verified an older batch never moves the floor or the cached batch back",
       %{tmp_dir: tmp} do
    dir = Path.join(tmp, "race")
    File.mkdir_p!(dir)
    # Another run sharing this home adopted sequence 9 while this one was
    # between its sequence check and its write for 5.
    File.write!(Path.join(dir, "state"), "9")
    File.write!(Path.join(dir, "batch.json"), "nine")

    keys = %{"t" => :key}
    assert :ok = Trust.write_state(dir, 5, keys, ["t"])
    assert File.read!(Path.join(dir, "state")) == "9"
    refute File.exists?(Path.join(dir, "state_keys"))
    assert :ok = Trust.cache_batch(dir, "five", nil, 5, keys)
    assert File.read!(Path.join(dir, "batch.json")) == "nine"

    assert :ok = Trust.write_state(dir, 10, keys, ["t"])
    assert File.read!(Path.join(dir, "state")) == "10"
    assert File.read!(Path.join(dir, "state_keys")) == "t"
    assert :ok = Trust.cache_batch(dir, "ten", nil, 10, keys)
    assert File.read!(Path.join(dir, "batch.json")) == "ten"
  end

  test "loads and verifies the shipped root", %{config: config, f: f} do
    assert {:ok, root} = Trust.load_root(config)
    assert {keys, 1} = Trust.root_keys(root, "intermediate")
    assert Map.keys(keys) == [f.intermediate.keyid]
  end

  test "a shipped root with a bad signature is refused", %{config: config, f: f} do
    bad = put_in(f.root_env, ["signatures"], [])
    File.write!(config.root_path, :json.encode(bad))
    assert {:error, _} = Trust.load_root(config)
  end

  test "fetches a valid batch and stores the sequence", %{config: config, f: f} do
    F.publish(f, %{"ash" => %{"versions" => %{}}}, sequence: 5)
    {:ok, root} = Trust.load_root(config)

    assert {:ok, %{sequence: 5, manifests: %{"ash" => sha}} = batch} =
             fetch_batch_cached(config, root, &cond_fetch/2)

    assert sha =~ ~r/\A[0-9a-f]{64}\z/

    assert batch |> Map.keys() |> Enum.sort() == [
             :content,
             :manifests,
             :otp_compiler_floors,
             :release_index,
             :sequence,
             :systems
           ]

    assert File.read!(Path.join(state_dir(config), "state")) =~ "5"
  end

  test "a batch whose manifests is not a map is malformed", %{config: config, f: f} do
    F.publish(f, %{}, batch_extra: %{"manifests" => ["ash"]})
    {:ok, root} = Trust.load_root(config)
    assert {:error, "batch malformed"} = fetch_batch_cached(config, root, &cond_fetch/2)
  end

  # A portal before the single manifest format signed `manifests_v2` beside a
  # `manifests` that names documents of the retired shape: the batch is
  # refused whole, whatever the map holds, and its sequence is not adopted.
  test "a batch that still carries manifests_v2 is refused", %{config: config, f: f} do
    for retired <- [%{}, %{"ash" => String.duplicate("a", 64)}, nil, ["ash"]] do
      F.publish(f, %{"ash" => %{"versions" => %{}}},
        sequence: 5,
        batch_extra: %{"manifests_v2" => retired}
      )

      {:ok, root} = Trust.load_root(config)

      assert {:error, "batch is from a portal before the single manifest format"} =
               fetch_batch_cached(config, root, &cond_fetch/2),
             inspect(retired)
    end

    refute File.exists?(Path.join(state_dir(config), "state"))
  end

  test "an expired batch is refused", %{config: config, f: f} do
    F.publish(f, %{}, expires: "2020-01-01T00:00:00Z")
    {:ok, root} = Trust.load_root(config)
    assert {:error, "batch expired" <> _} = fetch_batch_cached(config, root, &cond_fetch/2)
  end

  test "a replayed older batch is refused and state unchanged", %{
    config: config,
    f: f
  } do
    {:ok, root} = Trust.load_root(config)
    F.publish(f, %{}, sequence: 7)
    assert {:ok, _} = fetch_batch_cached(config, root, &cond_fetch/2)
    F.publish(f, %{}, sequence: 6)

    assert {:error, "batch sequence 6 is older than 7"} =
             fetch_batch_cached(config, root, &cond_fetch/2)

    assert File.read!(Path.join(state_dir(config), "state")) =~ "7"
  end

  test "a batch signed by an unknown key is refused", %{config: config, f: f} do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)

    other = %{
      keyid: Base.encode16(:crypto.hash(:sha256, pub), case: :lower),
      public: pub,
      private: priv
    }

    F.publish(f, %{}, signers: [other])
    {:ok, root} = Trust.load_root(config)

    assert {:error, "batch signature invalid" = why} =
             fetch_batch_cached(config, root, &cond_fetch/2)

    refute Trust.clock_refusal?(why)
  end

  test "a newer root signed by the current root is adopted and cached", %{
    config: config,
    f: f,
    fetch: fetch
  } do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)

    k2 = %{
      keyid: Base.encode16(:crypto.hash(:sha256, pub), case: :lower),
      public: pub,
      private: priv
    }

    root2 = F.root_payload(k2.keyid, pub, F.in_a_year(), 2)
    F.serve_root(f, F.sign(root2, [f.root_key, k2], :root))
    {:ok, root} = Trust.load_root(config)
    assert {:ok, new_root} = Trust.update_root(config, root, fetch)
    assert {%{} = keys, 1} = Trust.root_keys(new_root, "root")
    assert Map.keys(keys) == [k2.keyid]
    assert File.exists?(Path.join(state_dir(config), "roots.json"))
    assert {:ok, ^new_root} = Trust.load_root(config)
  end

  test "a newer root signed only by a stranger is ignored", %{config: config, f: f, fetch: fetch} do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)

    k2 = %{
      keyid: Base.encode16(:crypto.hash(:sha256, pub), case: :lower),
      public: pub,
      private: priv
    }

    F.serve_root(f, F.sign(F.root_payload(k2.keyid, pub, F.in_a_year(), 2), [k2], :root))
    {:ok, root} = Trust.load_root(config)
    assert {:ok, ^root} = Trust.update_root(config, root, fetch)
    refute File.exists?(Path.join(state_dir(config), "roots.json"))
  end

  test "a served root with a missing or zero root threshold is ignored, never raises", %{
    config: config,
    f: f,
    fetch: fetch
  } do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    keyid = Base.encode16(:crypto.hash(:sha256, pub), case: :lower)
    k2 = %{keyid: keyid, public: pub, private: priv}
    {:ok, root} = Trust.load_root(config)

    missing_threshold =
      raw_root(keyid, pub, F.in_a_year(), 2, root: %{"keyids" => [keyid]})

    F.serve_root(f, F.sign(missing_threshold, [f.root_key, k2], :root))
    assert {:ok, ^root} = Trust.update_root(config, root, fetch)
    refute File.exists?(Path.join(state_dir(config), "roots.json"))

    zero_threshold =
      raw_root(keyid, pub, F.in_a_year(), 2, root: %{"keyids" => [keyid], "threshold" => 0})

    F.serve_root(f, F.sign(zero_threshold, [f.root_key, k2], :root))
    assert {:ok, ^root} = Trust.update_root(config, root, fetch)
    refute File.exists?(Path.join(state_dir(config), "roots.json"))
  end

  test "a served root whose only key is undersized is ignored, never raises", %{
    config: config,
    f: f,
    fetch: fetch
  } do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    keyid = Base.encode16(:crypto.hash(:sha256, pub), case: :lower)
    short_pub = :crypto.strong_rand_bytes(10)
    {:ok, root} = Trust.load_root(config)

    payload =
      :json.encode(%{
        "version" => 2,
        "issued" => DateTime.to_iso8601(DateTime.utc_now()),
        "expires" => F.in_a_year(),
        "keys" => %{keyid => %{"type" => "ed25519", "public" => F.b64(short_pub)}},
        "roles" => %{
          "root" => %{"keyids" => [keyid], "threshold" => 1},
          "intermediate" => %{"keyids" => [keyid], "threshold" => 1}
        }
      })
      |> IO.iodata_to_binary()

    F.serve_root(f, F.sign(payload, [%{keyid: keyid, public: pub, private: priv}], :root))
    assert {:ok, ^root} = Trust.update_root(config, root, fetch)
    refute File.exists?(Path.join(state_dir(config), "roots.json"))
  end

  test "a root that names no intermediate role never loads: 1.0 reads only tiered roots", %{
    config: config,
    f: f
  } do
    payload =
      :json.encode(%{
        "version" => 1,
        "expires" => "2030-01-01T00:00:00Z",
        "keys" => %{f.root_key.keyid => f.root_key.entry},
        "roles" => %{
          "root" => %{"keyids" => [f.root_key.keyid], "threshold" => 1}
        }
      })
      |> IO.iodata_to_binary()

    File.write!(config.root_path, :json.encode(F.sign(payload, [f.root_key], :root)))
    assert {:error, "root document at " <> _} = Trust.load_root(config)
  end

  test "a shipped root past its own expiry is refused, not raised", %{tmp_dir: dir} do
    f = F.new(dir, root_expires: "2020-01-01T00:00:00Z")

    config = %{
      source: F.base_url(),
      except: [],
      root_path: f.root_path,
      home: Path.join(dir, "home")
    }

    assert {:error, "root document at " <> rest = why} = Trust.load_root(config)
    assert rest =~ "expired at 2020-01-01T00:00:00Z"
    assert Trust.clock_refusal?(why)
  end

  test "a served root with a higher version but expired is ignored, never raises", %{
    config: config,
    f: f,
    fetch: fetch
  } do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)

    k2 = %{
      keyid: Base.encode16(:crypto.hash(:sha256, pub), case: :lower),
      public: pub,
      private: priv
    }

    root2 = F.root_payload(k2.keyid, pub, "2020-01-01T00:00:00Z", 2)
    F.serve_root(f, F.sign(root2, [f.root_key, k2], :root))
    {:ok, root} = Trust.load_root(config)
    assert {:ok, ^root} = Trust.update_root(config, root, fetch)
    refute File.exists?(Path.join(state_dir(config), "roots.json"))
  end

  # Builds a root payload like F.root_payload/4 but lets the caller override
  # the "root" role's shape (to exercise a missing/zero threshold). It has
  # valid dates, so only the role's shape can refuse it.
  defp raw_root(keyid, public, expires, version, root: root_role) do
    :json.encode(%{
      "version" => version,
      "issued" => DateTime.to_iso8601(DateTime.utc_now()),
      "expires" => expires,
      "keys" => %{keyid => %{"type" => "ed25519", "public" => F.b64(public)}},
      "roles" => %{
        "root" => root_role,
        "intermediate" => %{"keyids" => [keyid], "threshold" => 1}
      }
    })
    |> IO.iodata_to_binary()
  end

  test "a garbage batch, or one signed unprefixed or over another kind's prefix, is refused: 1.0 counts only the batch prefix",
       %{config: config, f: f} do
    {:ok, root} = Trust.load_root(config)
    F.publish(f, %{}, sequence: 1)
    payload = F.get(:batch)["payload"] |> Base.url_decode64!(padding: false)
    unprefixed = Precompiled.TestKeys.envelope(payload, "", [f.key])
    others = for kind <- [:root, :signing_keys, :offline], do: F.sign(payload, [f.key], kind)

    for body <- ["nope" | Enum.map([unprefixed | others], &IO.iodata_to_binary(:json.encode(&1)))] do
      assert {:error, "batch signature invalid"} =
               fetch_batch_cached(config, root, fn _url, _etag -> {:ok, body, nil} end)
    end

    refute File.exists?(Path.join(state_dir(config), "state"))
  end

  test "state is kept per source: two sources do not see each other's sequence", %{
    config: config,
    f: f,
    fetch: fetch
  } do
    other = %{
      config
      | source: "http://localhost:#{Precompiled.TestServer.port()}/precompiled"
    }

    {:ok, root} = Trust.load_root(config)

    F.publish(f, %{}, sequence: 7)
    assert {:ok, %{sequence: 7}} = fetch_batch_cached(config, root, &cond_fetch/2)
    F.publish(f, %{}, sequence: 6)
    assert {:ok, %{sequence: 6}} = fetch_batch_cached(other, root, &cond_fetch/2)

    assert {:error, "batch sequence 6 is older than 7"} =
             fetch_batch_cached(config, root, &cond_fetch/2)

    refute state_dir(config) == state_dir(other)
    assert Path.dirname(state_dir(config)) == config.home
    assert File.read!(Path.join(state_dir(other), "state")) =~ "6"

    # R19: adopting a new root for source A is state kept per source too;
    # it must not raise source B's root_version floor.
    k2 = key()
    F.serve_root(f, root_env(k2, 2, F.in_a_year(), [f.root_key, k2]))
    assert {:ok, %{"version" => 2}} = Trust.update_root(config, root, fetch)
    assert File.exists?(Path.join(state_dir(config), "root_version"))
    refute File.exists?(Path.join(state_dir(other), "root_version"))
    assert {:ok, %{"version" => 1}} = Trust.load_root(other)
  end

  test "the state dir is keyed by the shipped root, not a rotated one", %{
    config: config,
    f: f,
    fetch: fetch
  } do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    k2 = %{keyid: F.sha(pub), public: pub, private: priv}

    F.serve_root(
      f,
      F.sign(F.root_payload(k2.keyid, pub, F.in_a_year(), 2), [f.root_key, k2], :root)
    )

    {:ok, root} = Trust.load_root(config)
    {:ok, rotated} = Trust.update_root(config, root, fetch)
    F.publish(f, %{}, sequence: 4)
    assert {:ok, %{sequence: 4}} = fetch_batch_cached(config, rotated, &cond_fetch/2)
    assert File.read!(Path.join(state_dir(config), "state")) =~ "4"
  end

  defp key() do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    %{keyid: F.sha(pub), public: pub, private: priv}
  end

  defp root_env(k, version, expires, signers),
    do: F.sign(F.root_payload(k.keyid, k.public, expires, version), signers, :root)

  defp write_chain(config, envs) do
    File.mkdir_p!(state_dir(config))
    File.write!(Path.join(state_dir(config), "roots.json"), :json.encode(envs))
  end

  defp version(root), do: root["version"]

  test "two-hop rotation: v2 signed by v1, then v3 signed by v2 only, ends on v3", %{
    config: config,
    f: f,
    fetch: fetch
  } do
    k2 = key()
    k3 = key()
    {:ok, v1} = Trust.load_root(config)

    F.serve_root(f, root_env(k2, 2, F.in_a_year(), [f.root_key, k2]))
    assert {:ok, v2} = Trust.update_root(config, v1, fetch)
    assert version(v2) == 2

    F.serve_root(f, root_env(k3, 3, F.in_a_year(), [k2, k3]))
    assert {:ok, v3} = Trust.update_root(config, v2, fetch)
    assert version(v3) == 3

    assert {:ok, ^v3} = Trust.load_root(config)

    chain =
      Path.join(state_dir(config), "roots.json") |> File.read!() |> :json.decode()

    assert length(chain) == 2
  end

  test "a self-signed root dropped into roots.json is ignored", %{config: config} do
    k9 = key()
    {:ok, v1} = Trust.load_root(config)
    write_chain(config, [root_env(k9, 9, F.in_a_year(), [k9])])
    assert {:ok, ^v1} = Trust.load_root(config)
  end

  test "an expired shipped root is fine when the chain leads to an unexpired root", %{
    tmp_dir: dir
  } do
    f = F.new(dir, root_expires: "2020-01-01T00:00:00Z")

    config = %{
      source: F.base_url(),
      except: [],
      root_path: f.root_path,
      home: Path.join(dir, "h")
    }

    k2 = key()
    write_chain(config, [root_env(k2, 2, F.in_a_year(), [f.root_key, k2])])

    assert {:ok, v2} = Trust.load_root(config)
    assert version(v2) == 2
  end

  # TUF: every step must verify under the previous root's root role and be
  # newer; only the root the fold ends on must be unexpired.
  test "an expired intermediate root does not stop the chain: v1 -> v2 (expired) -> v3", %{
    config: config,
    f: f
  } do
    k2 = key()
    k3 = key()

    write_chain(config, [
      root_env(k2, 2, "2020-01-01T00:00:00Z", [f.root_key, k2]),
      root_env(k3, 3, F.in_a_year(), [k2, k3])
    ])

    File.write!(Path.join(state_dir(config), "root_version"), "3")

    assert {:ok, v3} = Trust.load_root(config)
    assert version(v3) == 3
  end

  test "a chain whose final root is expired is refused", %{config: config, f: f} do
    k2 = key()
    k3 = key()

    write_chain(config, [
      root_env(k2, 2, F.in_a_year(), [f.root_key, k2]),
      root_env(k3, 3, "2020-01-01T00:00:00Z", [k2, k3])
    ])

    assert {:error, "cached root expired at 2020-01-01T00:00:00Z" = why} =
             Trust.load_root(config)

    assert Trust.clock_refusal?(why)
  end

  test "an expired intermediate not signed by the previous root still stops the chain", %{
    config: config
  } do
    k2 = key()
    k3 = key()
    {:ok, v1} = Trust.load_root(config)

    write_chain(config, [
      root_env(k2, 2, "2020-01-01T00:00:00Z", [k2]),
      root_env(k3, 3, F.in_a_year(), [k2, k3])
    ])

    assert {:ok, ^v1} = Trust.load_root(config)
  end

  test "update_root adopts across an expired intermediate and keeps the chain", %{
    config: config,
    f: f,
    fetch: fetch
  } do
    k2 = key()
    k3 = key()
    k4 = key()

    write_chain(config, [
      root_env(k2, 2, "2020-01-01T00:00:00Z", [f.root_key, k2]),
      root_env(k3, 3, F.in_a_year(), [k2, k3])
    ])

    {:ok, v3} = Trust.load_root(config)
    assert version(v3) == 3

    F.serve_root(f, root_env(k4, 4, F.in_a_year(), [k3, k4]))
    assert {:ok, v4} = Trust.update_root(config, v3, fetch)
    assert version(v4) == 4

    chain = Path.join(state_dir(config), "roots.json") |> File.read!() |> :json.decode()
    assert length(chain) == 3
    assert {:ok, ^v4} = Trust.load_root(config)
  end

  test "a chain entry after a bad one is not used", %{config: config, f: f} do
    k2 = key()
    k3 = key()
    k4 = key()
    {:ok, v1} = Trust.load_root(config)

    write_chain(config, [
      root_env(k2, 2, F.in_a_year(), [f.root_key, k2]),
      root_env(k3, 3, F.in_a_year(), [k3]),
      root_env(k4, 4, F.in_a_year(), [k3, k4])
    ])

    assert {:ok, v2} = Trust.load_root(config)
    assert version(v2) == 2
    refute v2 == v1
  end

  test "an unwritable state dir is named as such, not as a malformed batch", %{
    config: config,
    f: f
  } do
    F.publish(f, %{}, sequence: 2)
    {:ok, root} = Trust.load_root(config)
    File.mkdir_p!(config.home)
    File.write!(state_dir(config), "a file where the state dir should be")

    assert {:error, "state dir unwritable: " <> _} =
             fetch_batch_cached(config, root, &cond_fetch/2)
  end

  test "R17: an adopted root version survives roots.json disappearing", %{
    config: config,
    f: f,
    fetch: fetch
  } do
    # Adopt v2 through the existing rotation path (copy the setup of
    # "a newer root signed by the current root is adopted and cached").
    v2 = F.rotate_root(f, version: 2)
    {:ok, root} = Trust.load_root(config)
    assert {:ok, %{"version" => 2}} = Trust.update_root(config, root, fetch)
    File.rm!(Path.join(state_dir(config), "roots.json"))
    path = Path.join(state_dir(config), "root_version")

    assert {:error, "root version 1 is older than 2" <> rest} = Trust.load_root(config)
    assert rest =~ path
    refute rest =~ "delete "
    _ = v2
  end

  test "R4: a corrupt state file warns and counts as 0", %{config: config, f: f} do
    File.mkdir_p!(state_dir(config))
    File.write!(Path.join(state_dir(config), "state"), "not a number")
    F.publish(f, %{}, sequence: 4)
    {:ok, root} = Trust.load_root(config)

    {result, log} =
      capture_warning(fn -> fetch_batch_cached(config, root, &cond_fetch/2) end)

    assert {:ok, %{sequence: 4}} = result
    assert log =~ "sequence state"
  end

  test "a root_version write failure is named, not raised, and the adopted root is kept", %{
    config: config,
    f: f,
    fetch: fetch
  } do
    v2 = F.rotate_root(f, version: 2)
    dir = state_dir(config)
    # roots.json writes fine; renaming root_version.tmp onto this directory
    # fails with EISDIR, isolating write_root_version/2's own rescue from
    # the write that precedes it.
    File.mkdir_p!(Path.join(dir, "root_version"))
    {:ok, root} = Trust.load_root(config)

    {result, log} = capture_warning(fn -> Trust.update_root(config, root, fetch) end)
    assert {:ok, %{"version" => 2}} = result
    assert File.exists?(Path.join(dir, "roots.json"))
    assert log =~ "root version state"
    _ = v2
  end

  # Output.warning/1 goes through Mix.shell().info (stdout) when Mix is
  # running and IO.puts(:stderr) otherwise; capture both so this is not
  # fragile to which applies under `mix test` (see config_test.exs).
  defp capture_warning(fun) do
    stderr =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        stdio = ExUnit.CaptureIO.capture_io(fn -> send(self(), {:result, fun.()}) end)
        send(self(), {:stdio, stdio})
      end)

    assert_received {:result, result}
    assert_received {:stdio, stdio}
    {result, stdio <> stderr}
  end

  defp iso(dt), do: DateTime.to_iso8601(dt)
  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  test "R1: a batch issued 15 minutes ago is accepted", %{config: config, f: f} do
    F.publish(f, %{}, sequence: 3, issued: iso(ago(15 * 60)))
    {:ok, root} = Trust.load_root(config)
    assert {:ok, %{sequence: 3}} = fetch_batch_cached(config, root, &cond_fetch/2)
  end

  test "R2: an unexpired batch issued 25 hours ago is refused as stale", %{
    config: config,
    f: f
  } do
    F.publish(f, %{}, sequence: 3, issued: iso(ago(25 * 3600)))
    {:ok, root} = Trust.load_root(config)
    assert {:error, "batch stale" <> _} = fetch_batch_cached(config, root, &cond_fetch/2)
    refute File.exists?(Path.join(state_dir(config), "state"))
  end

  test "R7/R8: the clock offset moves now: 23 h accepted, 25 h stale", %{
    config: config,
    f: f
  } do
    F.publish(f, %{}, sequence: 3, issued: iso(DateTime.utc_now()))
    {:ok, root} = Trust.load_root(config)

    assert {:ok, _} =
             fetch_batch_cached(
               Map.put(config, :clock_offset_seconds, 23 * 3600),
               root,
               &cond_fetch/2
             )

    assert {:error, "batch stale" <> _ = why} =
             fetch_batch_cached(
               Map.put(config, :clock_offset_seconds, 25 * 3600),
               root,
               &cond_fetch/2
             )

    assert Trust.clock_refusal?(why)
  end

  test "R9: issued an hour in the future is refused as clock", %{
    config: config,
    f: f
  } do
    F.publish(f, %{}, issued: iso(DateTime.add(DateTime.utc_now(), 3600, :second)))
    {:ok, root} = Trust.load_root(config)
    assert {:error, "clock" <> _ = why} = fetch_batch_cached(config, root, &cond_fetch/2)
    assert Trust.clock_refusal?(why)
  end

  test "R10: issued 2 minutes in the future is accepted", %{config: config, f: f} do
    F.publish(f, %{}, issued: iso(DateTime.add(DateTime.utc_now(), 120, :second)))
    {:ok, root} = Trust.load_root(config)
    assert {:ok, _} = fetch_batch_cached(config, root, &cond_fetch/2)
  end

  test "R12: a clock before the library's compile-time floor is refused as clock", %{
    config: config,
    f: f
  } do
    F.publish(f, %{})
    {:ok, root} = Trust.load_root(config)
    behind = DateTime.diff(Trust.clock_floor(), DateTime.utc_now(), :second) - 86_400

    assert {:error, "clock is before " <> _ = why} =
             fetch_batch_cached(
               Map.put(config, :clock_offset_seconds, behind),
               root,
               &cond_fetch/2
             )

    assert Trust.clock_refusal?(why)
  end

  test "R13: a clock a year ahead sees an expired batch", %{config: config, f: f} do
    F.publish(f, %{}, expires: iso(DateTime.add(DateTime.utc_now(), 86_400, :second)))
    {:ok, root} = Trust.load_root(config)

    assert {:error, reason} =
             fetch_batch_cached(
               Map.put(config, :clock_offset_seconds, 365 * 86_400),
               root,
               &cond_fetch/2
             )

    assert reason =~ ~r/^batch (expired|stale)/
  end

  test "T8: a batch whose expires is more than 30 days after issued is refused", %{
    config: config,
    f: f
  } do
    now = DateTime.utc_now()
    F.publish(f, %{}, issued: iso(now), expires: iso(DateTime.add(now, 31 * 86_400, :second)))
    {:ok, root} = Trust.load_root(config)
    assert {:error, "batch lifetime" <> _} = fetch_batch_cached(config, root, &cond_fetch/2)
  end

  test "R11: a 30-day batch is still refused once 24 h past issued", %{
    config: config,
    f: f
  } do
    issued = ago(25 * 3600)

    F.publish(f, %{},
      issued: iso(issued),
      expires: iso(DateTime.add(issued, 30 * 86_400, :second))
    )

    {:ok, root} = Trust.load_root(config)
    assert {:error, "batch stale" <> _} = fetch_batch_cached(config, root, &cond_fetch/2)
  end

  test "a batch without issued is malformed", %{config: config, f: f} do
    F.publish(f, %{}, issued: nil)
    {:ok, root} = Trust.load_root(config)
    assert {:error, "batch malformed"} = fetch_batch_cached(config, root, &cond_fetch/2)
  end

  test "issued without any offset is malformed, never read as local time", %{
    config: config,
    f: f
  } do
    F.publish(f, %{}, issued: Calendar.strftime(ago(600), "%Y-%m-%dT%H:%M:%S"))
    {:ok, root} = Trust.load_root(config)
    assert {:error, "batch malformed"} = fetch_batch_cached(config, root, &cond_fetch/2)
  end

  test "issued with an offset is read as an instant", %{config: config, f: f} do
    # The same instant as 10 minutes ago, written in +01:00 local time.
    offset =
      Calendar.strftime(DateTime.add(ago(600), 3600, :second), "%Y-%m-%dT%H:%M:%S") <> "+01:00"

    F.publish(f, %{}, issued: offset)
    {:ok, root} = Trust.load_root(config)
    assert {:ok, _} = fetch_batch_cached(config, root, &cond_fetch/2)
  end

  test "root_keys drops keys whose keyid is not their hash or whose type is unknown" do
    good = key()
    misnamed = key()
    other_type = key()

    root = %{
      "keys" => %{
        good.keyid => %{"type" => "ed25519", "public" => F.b64(good.public)},
        "not-the-hash" => %{"type" => "ed25519", "public" => F.b64(misnamed.public)},
        other_type.keyid => %{"type" => "rsa", "public" => F.b64(other_type.public)}
      },
      "roles" => %{
        "intermediate" => %{
          "keyids" => [good.keyid, "not-the-hash", other_type.keyid],
          "threshold" => 1
        }
      }
    }

    assert {keys, 1} = Trust.root_keys(root, "intermediate")
    assert Map.keys(keys) == [good.keyid]
  end

  test "two concurrent batch fetches on one home both succeed", %{
    config: config,
    f: f
  } do
    F.publish(f, %{"ash" => %{"versions" => %{}}}, sequence: 5)
    {:ok, root} = Trust.load_root(config)

    results =
      1..8
      |> Task.async_stream(fn _ -> fetch_batch_cached(config, root, &cond_fetch/2) end,
        max_concurrency: 8
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.all?(results, &match?({:ok, %{sequence: 5}}, &1))
  end

  defp cond_fetch(url, etag) do
    headers = if etag, do: [{"if-none-match", etag}], else: []
    Precompiled.HTTP.request(url, headers: headers)
  end

  test "a cached batch is revalidated with its etag and reused on 304", %{config: config, f: f} do
    F.publish(f, %{"ash" => %{"versions" => %{}}}, sequence: 5)
    {:ok, root} = Trust.load_root(config)
    assert {:ok, %{sequence: 5}} = fetch_batch_cached(config, root, &cond_fetch/2)
    F.clear_requests()

    assert {:ok, %{sequence: 5, manifests: %{"ash" => _}}} =
             fetch_batch_cached(config, root, &cond_fetch/2)

    assert [%{path: "/precompiled/batch.json", if_none_match: "\"" <> _}] = F.requests()
  end

  test "a 304 still runs every freshness rule on the cached batch", %{config: config, f: f} do
    F.publish(f, %{}, sequence: 5)
    {:ok, root} = Trust.load_root(config)
    {:ok, _} = fetch_batch_cached(config, root, &cond_fetch/2)
    # 25 hours later the same batch (still a 304) is stale.
    later = Map.put(config, :clock_offset_seconds, 25 * 3600)
    assert {:error, "batch stale" <> _} = fetch_batch_cached(later, root, &cond_fetch/2)
  end

  test "a 304 never re-verifies a cached batch under another signing key list", %{
    config: config,
    f: f
  } do
    F.publish(f, %{}, sequence: 5)
    {:ok, root} = Trust.load_root(config)
    {:ok, _} = fetch_batch_cached(config, root, &cond_fetch/2)
    body = F.signing_keys(f, [{Precompiled.TestKeys.new(:p256), "active"}], version: 2)
    {:ok, other} = Precompiled.Trust.SigningKeys.verify_signed(body, root)
    F.clear_requests()

    assert {:error, "batch signature invalid"} =
             Trust.fetch_batch_cached(config, root, other, &cond_fetch/2)

    assert [%{if_none_match: "\"" <> _}] = F.requests()
  end

  test "a corrupt cached batch is refetched, never trusted", %{config: config, f: f} do
    F.publish(f, %{}, sequence: 5)
    {:ok, root} = Trust.load_root(config)
    {:ok, _} = fetch_batch_cached(config, root, &cond_fetch/2)
    File.write!(Path.join(state_dir(config), "batch.json"), "{not json")
    F.clear_requests()

    assert {:ok, %{sequence: 5}} = fetch_batch_cached(config, root, &cond_fetch/2)
    assert [%{path: "/precompiled/batch.json", if_none_match: nil}] = F.requests()
  end

  test "a cached batch past the size cap is ignored", %{config: config, f: f} do
    F.publish(f, %{}, sequence: 5)
    {:ok, root} = Trust.load_root(config)
    {:ok, _} = fetch_batch_cached(config, root, &cond_fetch/2)
    File.write!(Path.join(state_dir(config), "batch.json"), :binary.copy("x", 8_388_609))
    offline = Map.put(config, :offline, true)

    assert {:error, "batch unavailable: offline, no cached batch"} =
             fetch_batch_cached(offline, root, &cond_fetch/2)
  end

  test "a newer batch replaces the cache only once it verifies", %{config: config, f: f} do
    F.publish(f, %{}, sequence: 7)
    {:ok, root} = Trust.load_root(config)
    {:ok, _} = fetch_batch_cached(config, root, &cond_fetch/2)
    F.publish(f, %{}, sequence: 6)

    assert {:error, "batch sequence 6 is older than 7"} =
             fetch_batch_cached(config, root, &cond_fetch/2)

    offline = Map.put(config, :offline, true)
    assert {:ok, %{sequence: 7}} = fetch_batch_cached(offline, root, &cond_fetch/2)
  end

  test "offline uses the cached batch and makes no request", %{config: config, f: f} do
    F.publish(f, %{}, sequence: 5)
    {:ok, root} = Trust.load_root(config)
    offline = Map.put(config, :offline, true)

    assert {:error, "batch unavailable: offline, no cached batch"} =
             fetch_batch_cached(offline, root, &cond_fetch/2)

    {:ok, _} = fetch_batch_cached(config, root, &cond_fetch/2)
    F.clear_requests()
    assert {:ok, %{sequence: 5}} = fetch_batch_cached(offline, root, &cond_fetch/2)
    assert F.requests() == []

    # Offline, a cached batch that has gone stale is refused like any other.
    stale = Map.put(offline, :clock_offset_seconds, 25 * 3600)
    assert {:error, "batch stale" <> _} = fetch_batch_cached(stale, root, &cond_fetch/2)
  end

  test "a batch's content origins are read, https only", %{config: config, f: f} do
    F.publish(f, %{},
      batch_extra: %{"content" => ["https://cdn.example.test/p/", "http://cdn.example.test"]}
    )

    {:ok, root} = Trust.load_root(config)

    assert {:ok, %{content: ["https://cdn.example.test/p"]}} =
             fetch_batch_cached(config, root, &cond_fetch/2)

    F.publish(f, %{}, sequence: 2, batch_extra: %{"content" => "not a list"})
    assert {:ok, %{content: nil}} = fetch_batch_cached(config, root, &cond_fetch/2)
  end

  test "a batch's systems table is read as a sha, and a malformed one is ignored", %{
    config: config,
    f: f
  } do
    sha = String.duplicate("ab", 32)
    F.publish(f, %{}, batch_extra: %{"systems" => sha})
    {:ok, root} = Trust.load_root(config)
    assert {:ok, %{systems: ^sha}} = fetch_batch_cached(config, root, &cond_fetch/2)

    F.publish(f, %{}, sequence: 2, batch_extra: %{"systems" => 42})

    assert {:ok, %{sequence: 2, systems: nil}} =
             fetch_batch_cached(config, root, &cond_fetch/2)

    F.publish(f, %{}, sequence: 3, batch_extra: %{"systems" => String.upcase(sha)})

    assert {:ok, %{sequence: 3, systems: nil}} =
             fetch_batch_cached(config, root, &cond_fetch/2)

    F.publish(f, %{}, sequence: 4)

    assert {:ok, %{sequence: 4, systems: nil}} =
             fetch_batch_cached(config, root, &cond_fetch/2)
  end

  # The compiler boundaries the batch signs: kept by string key as they
  # are, for Precompiled.OtpFloor.floors/1 to read; a value that is no map
  # is ignored, as none.
  test "a batch's otp_compiler_floors are read as a map, and one of another shape is ignored",
       %{config: config, f: f} do
    {:ok, root} = Trust.load_root(config)
    floors = %{"28" => "28.5.0.12", "29" => "29.3"}
    F.publish(f, %{}, batch_extra: %{"otp_compiler_floors" => floors})

    assert {:ok, %{otp_compiler_floors: ^floors}} =
             fetch_batch_cached(config, root, &cond_fetch/2)

    F.publish(f, %{},
      sequence: 2,
      batch_extra: %{"otp_compiler_floors" => %{"28" => "28.5.0.12", "29" => 29.3}}
    )

    assert {:ok, %{sequence: 2, otp_compiler_floors: %{"28" => "28.5.0.12", "29" => 29.3}}} =
             fetch_batch_cached(config, root, &cond_fetch/2)

    for {seq, bad} <- [{3, ["29.3"]}, {4, "29.3"}, {5, 42}] do
      F.publish(f, %{}, sequence: seq, batch_extra: %{"otp_compiler_floors" => bad})

      assert {:ok, %{sequence: ^seq, otp_compiler_floors: nil}} =
               fetch_batch_cached(config, root, &cond_fetch/2)
    end

    F.publish(f, %{}, sequence: 6)

    assert {:ok, %{sequence: 6, otp_compiler_floors: nil}} =
             fetch_batch_cached(config, root, &cond_fetch/2)
  end

  test "a batch with an unknown extra key parses unchanged", %{config: config, f: f} do
    {:ok, root} = Trust.load_root(config)
    F.publish(f, %{"demo" => %{"versions" => %{}}}, sequence: 1)
    {:ok, plain} = fetch_batch_cached(config, root, &cond_fetch/2)

    F.publish(f, %{"demo" => %{"versions" => %{}}},
      sequence: 2,
      batch_extra: %{"future" => %{}}
    )

    {:ok, extra} = fetch_batch_cached(config, root, &cond_fetch/2)
    assert extra.sequence == 2
    assert Map.delete(extra, :sequence) == Map.delete(plain, :sequence)
  end

  test "the root is due for a check until a fetch of it is stamped", %{
    config: config,
    fetch: fetch
  } do
    assert Trust.root_check_due?(config)
    {:ok, root} = Trust.load_root(config)
    {:ok, _} = Trust.update_root(config, root, fetch)
    refute Trust.root_check_due?(config)
    refute Trust.root_check_due?(Map.put(config, :clock_offset_seconds, 3599))
    assert Trust.root_check_due?(Map.put(config, :clock_offset_seconds, 3600))
    # A stamp from the future (a clock set back) is due too.
    assert Trust.root_check_due?(Map.put(config, :clock_offset_seconds, -60))
  end

  describe "an unreachable source falls back to the cached batch" do
    setup %{config: config, f: f} do
      F.publish(f, %{}, sequence: 5)
      {:ok, root} = Trust.load_root(config)
      {:ok, _} = fetch_batch_cached(config, root, &cond_fetch/2)
      %{root: root}
    end

    defp answer(result), do: fn _url, _etag -> result end

    test "on a transport error, timeout, 5xx or deadline", %{config: config, root: root} do
      for why <- ["Status 503 Service Unavailable", "run deadline passed", "econnrefused"] do
        out =
          ExUnit.CaptureIO.capture_io(fn ->
            assert {:ok, %{sequence: 5, source_unreachable: true}} =
                     fetch_batch_cached(config, root, answer({:error, {:unreachable, why}}))
          end)

        assert out =~ "source unreachable (#{why}); using the cached batch (sequence 5)"
      end

      # A live batch, fresh or revalidated, carries no such flag.
      assert {:ok, live} = fetch_batch_cached(config, root, &cond_fetch/2)
      refute Map.has_key?(live, :source_unreachable)
    end

    test "only while the cached batch passes every check", %{config: config, root: root} do
      later = Map.put(config, :clock_offset_seconds, 25 * 3600)
      unreachable = answer({:error, {:unreachable, "Status 502 Bad Gateway"}})

      assert {:error, "batch unavailable: Status 502 Bad Gateway (cached batch: " <> why} =
               fetch_batch_cached(later, root, unreachable)

      assert why =~ "batch stale"
    end

    test "never on a response the source gave and that is refused", %{
      config: config,
      root: root,
      f: f
    } do
      assert {:error, "batch unavailable: Status 404 Not Found"} =
               fetch_batch_cached(config, root, answer({:error, "Status 404 Not Found"}))

      assert {:error, "batch unavailable: redirect to another host refused"} =
               fetch_batch_cached(
                 config,
                 root,
                 answer({:error, "redirect to another host refused"})
               )

      assert {:error, "batch signature invalid"} =
               fetch_batch_cached(
                 config,
                 root,
                 answer(
                   {:ok, F.sign("{}", [], :batch) |> :json.encode() |> IO.iodata_to_binary(), nil}
                 )
               )

      assert {:error, "batch signature invalid"} =
               fetch_batch_cached(config, root, answer({:ok, "not json", nil}))

      F.publish(f, %{}, sequence: 4)

      assert {:error, "batch sequence 4 is older than 5"} =
               fetch_batch_cached(config, root, &cond_fetch/2)
    end

    test "a 503 from the real source is unreachable", %{config: config, root: root} do
      F.withdraw_batch()
      fetch = &Precompiled.Fetch.get_conditional(config, &1, &2)

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, %{sequence: 5}} = fetch_batch_cached(config, root, fetch)
        end)

      assert out =~ "source unreachable (Status 503"
    end
  end

  test "runs writing the cache while new batches are published keep a verifiable cache", %{
    config: config,
    f: f
  } do
    F.publish(f, %{}, sequence: 1)
    {:ok, root} = Trust.load_root(config)

    publisher =
      Task.async(fn ->
        for seq <- 2..12 do
          F.publish(f, %{}, sequence: seq)
          Process.sleep(2)
        end
      end)

    results =
      1..8
      |> Task.async_stream(fn _ ->
        for _ <- 1..4, do: fetch_batch_cached(config, root, &cond_fetch/2)
      end)
      |> Enum.flat_map(fn {:ok, r} -> r end)

    Task.await(publisher)

    assert Enum.all?(results, fn
             {:ok, %{sequence: s}} -> s in 1..12
             {:error, "batch sequence " <> _} -> true
             _ -> false
           end)

    # Whatever the race left, the next online run settles on the newest
    # batch and the cache then serves it offline.
    assert {:ok, %{sequence: 12}} = fetch_batch_cached(config, root, &cond_fetch/2)

    assert {:ok, %{sequence: 12}} =
             fetch_batch_cached(Map.put(config, :offline, true), root, &cond_fetch/2)
  end

  test "batch content origins are https only, even on loopback", %{
    config: config,
    f: f
  } do
    F.publish(f, %{},
      batch_extra: %{"content" => ["http://127.0.0.1:9", "https://cdn.example.test"]}
    )

    {:ok, root} = Trust.load_root(config)

    assert {:ok, %{content: ["https://cdn.example.test"]}} =
             fetch_batch_cached(config, root, &cond_fetch/2)
  end

  # The batch the fixture serves, as the bytes a bundle holds.
  defp bundle_with_batch(dir) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "batch.json"), :json.encode(F.get(:batch)))
    "file://" <> dir
  end

  defp file_fetch(config), do: &Precompiled.Fetch.get_conditional(config, &1, &2)

  test "state_key shares one sequence floor between two sources", %{
    config: config,
    f: f,
    tmp_dir: dir
  } do
    online = Map.put(config, :state_key, "device")
    F.publish(f, %{}, sequence: 5)
    {:ok, root} = Trust.load_root(online)
    assert {:ok, %{sequence: 5}} = fetch_batch_cached(online, root, &cond_fetch/2)

    F.publish(f, %{}, sequence: 4)
    bundle = %{online | source: bundle_with_batch(Path.join(dir, "bundle"))}

    assert {:error, "batch sequence 4 is older than 5"} =
             fetch_batch_cached(bundle, root, file_fetch(bundle))

    # Without the shared key the bundle is a source of its own, with its own floor.
    alone = Map.delete(bundle, :state_key)
    assert {:ok, %{sequence: 4}} = fetch_batch_cached(alone, root, file_fetch(alone))
  end

  test "a bundle batch older than 24 h but unexpired passes; expired still fails", %{
    config: config,
    f: f,
    tmp_dir: dir
  } do
    issued = DateTime.utc_now() |> DateTime.add(-3 * 86_400) |> DateTime.to_iso8601()
    F.publish(f, %{}, issued: issued)
    source = bundle_with_batch(Path.join(dir, "b1"))
    bundle = %{config | source: source} |> Map.put(:bundle, true)
    {:ok, root} = Trust.load_root(bundle)

    assert {:ok, %{sequence: 1}} = fetch_batch_cached(bundle, root, file_fetch(bundle))

    not_bundle = %{bundle | bundle: false, home: Path.join(dir, "h2")}

    assert {:error, "batch stale: issued " <> _} =
             fetch_batch_cached(not_bundle, root, file_fetch(not_bundle))

    expired = DateTime.utc_now() |> DateTime.add(-1) |> DateTime.to_iso8601()
    F.publish(f, %{}, issued: issued, expires: expired, sequence: 2)
    source = bundle_with_batch(Path.join(dir, "b2"))
    bundle = %{bundle | source: source}

    assert {:error, "batch expired at " <> _ = why} =
             fetch_batch_cached(bundle, root, file_fetch(bundle))

    assert Trust.clock_refusal?(why)

    # The other checks still hold for a bundle: a lifetime over 30 days.
    long = DateTime.utc_now() |> DateTime.add(40 * 86_400) |> DateTime.to_iso8601()
    F.publish(f, %{}, issued: issued, expires: long, sequence: 3)
    bundle = %{bundle | source: bundle_with_batch(Path.join(dir, "b3"))}

    assert {:error, "batch lifetime over 30 days" <> _ = why} =
             fetch_batch_cached(bundle, root, file_fetch(bundle))

    refute Trust.clock_refusal?(why)
  end

  test "Check.fetch_batch/1 is the run's batch fetch, with the run's deadline", %{
    config: config,
    f: f
  } do
    F.publish(f, %{}, sequence: 7)

    assert {:ok, %{sequence: 7}} =
             config
             |> Precompiled.Check.with_deadline()
             |> Precompiled.Check.fetch_batch()
  end

  # Root and batch checks see one time.
  test "a shipped root's expiry is judged on the injected clock, both ways", %{tmp_dir: dir} do
    soon = Path.join(dir, "soon")
    File.mkdir_p!(soon)
    f = F.new(soon, root_expires: iso(DateTime.add(DateTime.utc_now(), 3600, :second)))

    config = %{
      source: F.base_url(),
      except: [],
      root_path: f.root_path,
      home: Path.join(dir, "h1")
    }

    assert {:ok, _} = Trust.load_root(config)

    assert {:error, "root document at " <> rest = why} =
             Trust.load_root(Map.put(config, :clock_offset_seconds, 7200))

    assert rest =~ "expired at"
    assert Trust.clock_refusal?(why)

    past = Path.join(dir, "past")
    File.mkdir_p!(past)
    g = F.new(past, root_expires: iso(DateTime.add(DateTime.utc_now(), -3600, :second)))

    late = %{
      source: F.base_url(),
      except: [],
      root_path: g.root_path,
      home: Path.join(dir, "h2")
    }

    assert {:error, _} = Trust.load_root(late)
    assert {:ok, _} = Trust.load_root(Map.put(late, :clock_offset_seconds, -7200))
  end

  test "a served root is adopted only when it is unexpired on the injected clock", %{
    config: config,
    f: f,
    fetch: fetch
  } do
    k2 = key()
    expires = iso(DateTime.add(DateTime.utc_now(), 3600, :second))
    F.serve_root(f, root_env(k2, 2, expires, [f.root_key, k2]))
    {:ok, v1} = Trust.load_root(config)
    ahead = Map.put(config, :clock_offset_seconds, 7200)
    assert {:ok, ^v1} = Trust.update_root(ahead, v1, fetch)
    assert {:ok, %{"version" => 2}} = Trust.update_root(config, v1, fetch)
  end

  describe "root dates" do
    # A root payload from raw fields, signed by `signers`.
    defp raw_v2(f, fields, signers, root_keys \\ nil, root_threshold \\ 1) do
      k2 = hd(signers -- [f.root_key])
      root_keys = root_keys || [k2]

      keys =
        Map.new(Enum.uniq(root_keys ++ [k2]), fn k ->
          {k.keyid,
           %{"type" => "ed25519", "public" => Base.url_encode64(k.public, padding: false)}}
        end)
        |> Map.put(f.intermediate.keyid, f.intermediate.entry)

      doc =
        Map.merge(
          %{
            "version" => 2,
            "keys" => keys,
            "roles" => %{
              "root" => %{
                "keyids" => Enum.map(root_keys, & &1.keyid),
                "threshold" => root_threshold
              },
              "intermediate" => %{"keyids" => [f.intermediate.keyid], "threshold" => 1}
            }
          },
          fields
        )

      F.sign(IO.iodata_to_binary(:json.encode(doc)), signers, :root)
    end

    defp at(seconds), do: iso(DateTime.add(DateTime.utc_now(), seconds, :second))

    test "a served root without issued, or living over 400 days, is not adopted", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      k2 = key()
      {:ok, v1} = Trust.load_root(config)

      for fields <- [
            %{"expires" => at(86_400)},
            %{"issued" => at(-60), "expires" => at(401 * 86_400)},
            %{"issued" => at(-60), "expires" => at(-120)}
          ] do
        F.serve_root(f, raw_v2(f, fields, [f.root_key, k2]))
        assert {:ok, ^v1} = Trust.update_root(config, v1, fetch), inspect(fields)
      end

      F.serve_root(
        f,
        raw_v2(f, %{"issued" => at(-60), "expires" => at(399 * 86_400)}, [f.root_key, k2])
      )

      assert {:ok, %{"version" => 2}} = Trust.update_root(config, v1, fetch)
    end

    test "a served root issued more than 300 s ahead is not adopted", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      k2 = key()
      {:ok, v1} = Trust.load_root(config)

      F.serve_root(
        f,
        raw_v2(f, %{"issued" => at(3600), "expires" => at(300 * 86_400)}, [f.root_key, k2])
      )

      assert {:ok, ^v1} = Trust.update_root(config, v1, fetch)

      F.serve_root(
        f,
        raw_v2(f, %{"issued" => at(200), "expires" => at(300 * 86_400)}, [f.root_key, k2])
      )

      assert {:ok, %{"version" => 2}} = Trust.update_root(config, v1, fetch)
    end

    # A device whose clock is behind names its clock.
    test "a shipped root issued in the future is a clock refusal", %{tmp_dir: dir} do
      d = Path.join(dir, "ahead")
      File.mkdir_p!(d)
      f = F.new(d, root_version: 2, root_expires: at(400 * 86_400))

      config = %{
        source: F.base_url(),
        except: [],
        root_path: f.root_path,
        home: Path.join(dir, "h")
      }

      assert {:error, "clock: root issued at " <> _ = why} = Trust.load_root(config)
      assert Trust.clock_refusal?(why)
      assert {:ok, _} = Trust.load_root(Map.put(config, :clock_offset_seconds, 40 * 86_400))
    end

    test "a shipped root of version 2 without issued is invalid; version 1 needs none", %{
      tmp_dir: dir
    } do
      k = key()
      i = Precompiled.TestKeys.new(:p256)

      doc = %{
        "version" => 2,
        "expires" => at(86_400),
        "keys" => %{
          k.keyid => %{
            "type" => "ed25519",
            "public" => Base.url_encode64(k.public, padding: false)
          },
          i.keyid => i.entry
        },
        "roles" => %{
          "root" => %{"keyids" => [k.keyid], "threshold" => 1},
          "intermediate" => %{"keyids" => [i.keyid], "threshold" => 1}
        }
      }

      path = Path.join(dir, "v2-no-issued.json")
      File.write!(path, :json.encode(F.sign(IO.iodata_to_binary(:json.encode(doc)), [k], :root)))
      config = %{source: F.base_url(), except: [], root_path: path, home: Path.join(dir, "h")}
      assert {:error, "root document at " <> rest} = Trust.load_root(config)
      assert rest =~ "invalid"

      v1 = Path.join(dir, "v1-no-issued.json")
      payload = IO.iodata_to_binary(:json.encode(Map.put(doc, "version", 1)))
      File.write!(v1, :json.encode(F.sign(payload, [k], :root)))
      assert {:ok, %{"version" => 1}} = Trust.load_root(%{config | root_path: v1})
    end

    # A threshold above the key count can never be met.
    test "a root role of two keys and threshold 3, signed by both, is not adopted", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      k2 = key()
      k3 = key()
      {:ok, v1} = Trust.load_root(config)

      env =
        raw_v2(
          f,
          %{"issued" => at(-60), "expires" => at(86_400)},
          [f.root_key, k2, k3],
          [k2, k3],
          3
        )

      F.serve_root(f, env)
      assert {:ok, ^v1} = Trust.update_root(config, v1, fetch)
    end
  end

  test "the state dir is named by the smallest root keyid, whatever the listed order", %{
    tmp_dir: dir
  } do
    [a, b] = Enum.sort_by([key(), key()], & &1.keyid)
    pub = &Base.url_encode64(&1.public, padding: false)

    root = fn ids ->
      %{
        "version" => 1,
        "expires" => iso(DateTime.add(DateTime.utc_now(), 86_400, :second)),
        "keys" => %{
          a.keyid => %{"type" => "ed25519", "public" => pub.(a)},
          b.keyid => %{"type" => "ed25519", "public" => pub.(b)}
        },
        "roles" => %{
          "root" => %{"keyids" => ids, "threshold" => 1},
          "batch" => %{"keyids" => [a.keyid], "threshold" => 1}
        }
      }
    end

    config = %{source: "https://example.invalid/api/precompiled", home: dir}
    one = Trust.state_dir(config, root.([a.keyid, b.keyid]))
    other = Trust.state_dir(config, root.([b.keyid, a.keyid]))
    assert one == other
    hash = Base.encode16(:crypto.hash(:sha256, config.source <> "|" <> a.keyid), case: :lower)
    assert one == Path.join(dir, binary_part(hash, 0, 16))
  end

  describe "the root walk" do
    defp roots_requests(),
      do: Enum.filter(F.requests(), &String.starts_with?(&1.path, "/precompiled/roots/"))

    # v1 (the fixture's key) -> v2 (root key k2, signed by v1 and k2) -> v3
    # (root key k3, signed by k2 and k3 only: a client on v1 cannot reach it
    # in one hop).
    defp chain(f, v2_expires \\ nil) do
      k2 = key()
      k3 = key()
      v2 = root_env(k2, 2, v2_expires || F.in_a_year(), [f.root_key, k2])
      v3 = root_env(k3, 3, F.in_a_year(), [k2, k3])
      %{k2: k2, k3: k3, v2: v2, v3: v3}
    end

    test "v1 -> roots/2 (root keys change) -> roots/3, root.json = v3: ends on v3", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      c = chain(f)
      F.serve_roots(f, %{2 => c.v2, 3 => c.v3})
      F.serve_root(f, c.v3)
      {:ok, v1} = Trust.load_root(config)
      F.clear_requests()
      assert {:ok, %{"version" => 3}} = Trust.update_root(config, v1, fetch)
      assert Enum.map(roots_requests(), & &1.path) == ["/precompiled/roots/2.json"]
      assert {:ok, %{"version" => 3}} = Trust.load_root(config)
      assert File.read!(Path.join(state_dir(config), "root_version")) == "3"
    end

    test "an expired v2 in the middle does not stop the walk", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      c = chain(f, iso(DateTime.add(DateTime.utc_now(), -86_400, :second)))
      F.serve_roots(f, %{2 => c.v2, 3 => c.v3})
      F.serve_root(f, c.v3)
      {:ok, v1} = Trust.load_root(config)
      assert {:ok, %{"version" => 3}} = Trust.update_root(config, v1, fetch)
    end

    test "the walk never adopts an expired final root", %{config: config, f: f, fetch: fetch} do
      k2 = key()
      k3 = key()
      v2 = root_env(k2, 2, F.in_a_year(), [f.root_key, k2])
      v3 = root_env(k3, 3, iso(DateTime.add(DateTime.utc_now(), -60, :second)), [k2, k3])
      F.serve_roots(f, %{2 => v2, 3 => v3})
      F.serve_root(f, v3)
      {:ok, v1} = Trust.load_root(config)
      assert {:ok, ^v1} = Trust.update_root(config, v1, fetch)
      refute File.exists?(Path.join(state_dir(config), "roots.json"))
    end

    # A gap on the wire is reported once, and the walk keeps what it reached.
    test "a missing roots/3 ends the walk on v2 and reports the gap", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      c = chain(f)
      k4 = key()
      v4 = root_env(k4, 4, F.in_a_year(), [c.k3, k4])
      F.serve_roots(f, %{2 => c.v2})
      F.serve_root(f, v4)
      {:ok, v1} = Trust.load_root(config)

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, %{"version" => 2}} = Trust.update_root(config, v1, fetch)
        end)

      assert out =~
               "serves root version 4, but roots/3.json is missing or does not follow root version 2"
    end

    test "a missing roots/2 with root.json signed by v1's keys too still reaches root.json", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      k3 = key()
      v3 = root_env(k3, 3, F.in_a_year(), [f.root_key, k3])
      F.serve_roots(f, %{})
      F.serve_root(f, v3)
      {:ok, v1} = Trust.load_root(config)
      assert {:ok, %{"version" => 3}} = Trust.update_root(config, v1, fetch)
    end

    test "a missing roots/2 and a root.json v1 did not sign: stay on v1, report the gap", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      c = chain(f)
      F.serve_roots(f, %{})
      F.serve_root(f, c.v3)
      {:ok, v1} = Trust.load_root(config)

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, ^v1} = Trust.update_root(config, v1, fetch)
        end)

      assert out =~ "staying on root version 1"
    end

    test "a root.json claiming a far version is walked at most 64 steps", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      roots =
        Map.new(2..80, fn v -> {v, root_env(f.root_key, v, F.in_a_year(), [f.root_key])} end)

      F.serve_roots(f, roots)
      F.serve_root(f, root_env(f.root_key, 200, F.in_a_year(), [f.root_key]))
      {:ok, v1} = Trust.load_root(config)
      F.clear_requests()

      ExUnit.CaptureIO.capture_io(fn ->
        assert {:ok, %{"version" => 200}} = Trust.update_root(config, v1, fetch)
      end)

      assert length(roots_requests()) == 64
    end

    # Stopped by the step limit, not by a gap: the line says so, and the
    # next update walks on from where this one stopped.
    test "a walk stopped at the step limit says so, not that a root is missing", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      roots =
        Map.new(2..80, fn v -> {v, root_env(f.root_key, v, F.in_a_year(), [f.root_key])} end)

      F.serve_roots(f, roots)
      k = key()
      F.serve_root(f, root_env(k, 200, F.in_a_year(), [k]))
      {:ok, v1} = Trust.load_root(config)

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, %{"version" => 65}} = Trust.update_root(config, v1, fetch)
        end)

      assert out =~
               "the source serves root version 200; the root walk reached its limit of 64 steps " <>
                 "at root version 65"

      refute out =~ "missing"

      {:ok, v65} = Trust.load_root(config)
      assert v65["version"] == 65

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, %{"version" => 80}} = Trust.update_root(config, v65, fetch)
        end)

      assert out =~ "roots/81.json is missing or does not follow root version 80"
    end

    # The root at the limit is expired: nothing is adopted, and the line
    # promises nothing.
    test "a walk that reaches its limit on an expired root adopts nothing, promises nothing", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      past = iso(DateTime.add(DateTime.utc_now(), -60, :second))

      roots =
        Map.new(2..80, fn
          65 -> {65, root_env(f.root_key, 65, past, [f.root_key])}
          v -> {v, root_env(f.root_key, v, F.in_a_year(), [f.root_key])}
        end)

      F.serve_roots(f, roots)
      k = key()
      F.serve_root(f, root_env(k, 200, F.in_a_year(), [k]))
      {:ok, v1} = Trust.load_root(config)

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, ^v1} = Trust.update_root(config, v1, fetch)
        end)

      assert out =~ "the root walk reached its limit of 64 steps at root version 65"
      refute out =~ "walks on"
      refute out =~ "missing"
    end

    test "the next version alone costs one request: no walk", %{
      config: config,
      f: f,
      fetch: fetch
    } do
      c = chain(f)
      F.serve_roots(f, %{2 => c.v2})
      F.serve_root(f, c.v2)
      {:ok, v1} = Trust.load_root(config)
      F.clear_requests()
      assert {:ok, %{"version" => 2}} = Trust.update_root(config, v1, fetch)
      assert roots_requests() == []
    end
  end

  describe "an expired root in use (TUF 5.3)" do
    defp expired_home(dir) do
      d = Path.join(dir, "expired")
      File.mkdir_p!(d)
      f = F.new(d, root_expires: iso(DateTime.add(DateTime.utc_now(), -86_400, :second)))

      config = %{
        source: F.base_url(),
        except: [],
        root_path: f.root_path,
        home: Path.join(dir, "eh"),
        fetch_retry_waits_ms: [0, 0]
      }

      {f, config}
    end

    defp run_fetch(config),
      do: config |> Precompiled.Check.with_deadline() |> Precompiled.Check.fetch_batch()

    test "a served v2 signed by the expired v1 is adopted and its batch verifies", %{
      tmp_dir: dir
    } do
      {f, config} = expired_home(dir)
      k2 = key()
      F.serve_root(f, root_env(k2, 2, F.in_a_year(), [f.root_key, k2]))
      F.publish(f, %{}, sequence: 3)
      assert {:ok, %{sequence: 3}} = run_fetch(config)
      assert {:ok, %{"version" => 2}} = Trust.load_root(config)
    end

    test "a served v2 that is expired too: the error text is unchanged", %{tmp_dir: dir} do
      {f, config} = expired_home(dir)
      k2 = key()

      F.serve_root(
        f,
        root_env(k2, 2, iso(DateTime.add(DateTime.utc_now(), -60, :second)), [f.root_key, k2])
      )

      assert {:error, "root document at " <> rest = why} = run_fetch(config)
      assert rest =~ "expired at"
      assert Trust.clock_refusal?(why)
    end

    test "offline: an error, and no request", %{tmp_dir: dir} do
      {_f, config} = expired_home(dir)
      F.clear_requests()
      assert {:error, _} = run_fetch(Map.put(config, :offline, true))
      assert F.requests() == []
    end

    test "a served v2 the expired v1 did not sign: an error", %{tmp_dir: dir} do
      {f, config} = expired_home(dir)
      k2 = key()
      F.serve_root(f, root_env(k2, 2, F.in_a_year(), [k2]))
      assert {:error, "root document at " <> _} = run_fetch(config)
    end

    test "a clock far ahead: the refresh is tried, the served root is expired at that clock too",
         %{config: config, f: f} do
      k2 = key()
      F.serve_root(f, root_env(k2, 2, F.in_a_year(), [f.root_key, k2]))
      F.clear_requests()
      ahead = Map.put(config, :clock_offset_seconds, 10 * 365 * 86_400)
      assert {:error, why} = run_fetch(ahead)
      assert Trust.clock_refusal?(why)
      assert Enum.any?(F.requests(), &(&1.path == "/precompiled/root.json"))
    end

    test "an expired v1 walks roots/2 to a served v3 it did not sign", %{tmp_dir: dir} do
      {f, config} = expired_home(dir)
      [k2, k3] = [key(), key()]
      F.serve_roots(f, %{2 => root_env(k2, 2, F.in_a_year(), [f.root_key, k2])})
      F.serve_root(f, root_env(k3, 3, F.in_a_year(), [k2, k3]))
      F.publish(f, %{}, sequence: 4)
      assert {:ok, %{sequence: 4}} = run_fetch(config)
      assert {:ok, %{"version" => 3}} = Trust.load_root(config)
    end

    test "an expired v3 in use (roots.json), a served v4 it signed: v4", %{config: config, f: f} do
      k2 = key()
      k3 = key()
      k4 = key()

      write_chain(config, [
        root_env(k2, 2, F.in_a_year(), [f.root_key, k2]),
        root_env(k3, 3, iso(DateTime.add(DateTime.utc_now(), -60, :second)), [k2, k3])
      ])

      F.serve_root(f, root_env(k4, 4, F.in_a_year(), [k3, k4]))
      F.publish(f, %{}, sequence: 5)
      assert {:ok, %{sequence: 5}} = run_fetch(config)
      assert {:ok, %{"version" => 4}} = Trust.load_root(config)
    end
  end

  describe "a sequence floor keyed to the signing keys that set it (TUF 5.3.11)" do
    # Floor 10^9 set by the fixture's signing key; a list revoking it and
    # naming a new key; the new key's batch at 5 is accepted; a batch by the
    # revoked key is refused for its signature, not its sequence. This
    # replaces 0.x's floor scoped to a root's batch role.
    test "a revoked key's floor binds nothing; the new key starts a new count", %{
      config: config,
      f: f
    } do
      F.publish(f, %{}, sequence: 1_000_000_000)
      {:ok, root} = Trust.load_root(config)

      assert {:ok, %{sequence: 1_000_000_000}} =
               fetch_batch_cached(config, root, &cond_fetch/2)

      s2 = Precompiled.TestKeys.new(:p256)
      F.publish_signing_keys(f, [{f.key, "revoked"}, {s2, "active"}], version: 2)
      F.publish(f, %{}, sequence: 5, signers: [s2])
      assert {:ok, %{sequence: 5}} = fetch_batch_cached(config, root, &cond_fetch/2)

      F.publish(f, %{}, sequence: 999_999_999, signers: [f.key])

      assert {:error, "batch signature invalid"} =
               fetch_batch_cached(config, root, &cond_fetch/2)
    end

    test "adding a signing key keeps the floor", %{config: config, f: f} do
      F.publish(f, %{}, sequence: 9)
      {:ok, root} = Trust.load_root(config)
      assert {:ok, _} = fetch_batch_cached(config, root, &cond_fetch/2)
      s2 = Precompiled.TestKeys.new(:p256)
      F.publish_signing_keys(f, [{f.key, "active"}, {s2, "active"}], version: 2)
      F.publish(f, %{}, sequence: 8, signers: [s2])

      assert {:error, "batch sequence 8 is older than 9"} =
               fetch_batch_cached(config, root, &cond_fetch/2)
    end

    test "the same key keeps its floor", %{config: config, f: f} do
      F.publish(f, %{}, sequence: 9)
      {:ok, v1} = Trust.load_root(config)
      assert {:ok, _} = fetch_batch_cached(config, v1, &cond_fetch/2)
      F.publish(f, %{}, sequence: 8)

      assert {:error, "batch sequence 8 is older than 9"} =
               fetch_batch_cached(config, v1, &cond_fetch/2)
    end

    test "a state dir with neither state_keys nor state_role: its floor binds any key", %{
      tmp_dir: dir
    } do
      d = Path.join(dir, "legacy")
      File.mkdir_p!(d)
      File.write!(Path.join(d, "state"), "40")
      assert Trust.floor(d, %{"aaaa" => :key}) == 40
      assert Trust.floor(d, %{"bbbb" => :key}) == 40
    end

    test "a crash between the two writes never refuses the new key's batches", %{tmp_dir: dir} do
      d = Path.join(dir, "torn")
      File.mkdir_p!(d)
      # The new key's sequence written, its keys not yet: the old keys remain.
      File.write!(Path.join(d, "state"), "5")
      File.write!(Path.join(d, "state_keys"), "old")
      assert Trust.floor(d, %{"new" => :key}) == 0
      assert :ok = Trust.write_state(d, 6, %{"new" => :key}, ["new"])
      assert Trust.floor(d, %{"new" => :key}) == 6
      assert Trust.floor(d, %{"old" => :key}) == 0
    end

    test "state_keys ignores signer order", %{tmp_dir: dir} do
      [a, b] = Enum.sort(["b" <> String.duplicate("0", 63), "a" <> String.duplicate("0", 63)])
      keys = %{a => :key, b => :key}
      :ok = Trust.write_state(dir, 1, keys, [b, a])
      one = File.read!(Path.join(dir, "state_keys"))
      :ok = Trust.write_state(dir, 1, keys, [a, b])
      assert File.read!(Path.join(dir, "state_keys")) == one
      assert one == a <> "\n" <> b
    end
  end
end
