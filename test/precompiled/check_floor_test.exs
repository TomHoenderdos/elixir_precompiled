# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.CheckFloorTest do
  use ExUnit.Case, async: false
  import Precompiled.DeviceFixture, only: [write_bundle!: 4, bundle_config: 2, manifest: 1]
  alias Precompiled.{Check, Fixture, TestKeys, Trust}
  alias Precompiled.Device.Source

  @moduletag :tmp_dir

  setup_all do
    start_supervised!(Precompiled.TestServer)
    :ok
  end

  defp ago(seconds), do: DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.to_iso8601()

  defp due(config), do: Map.put(config, :root_check_seconds, 0)

  defp strip(keyid) do
    Agent.update(Fixture, fn st ->
      Map.update!(st, :batch, fn env ->
        Map.update!(env, "signatures", &Enum.reject(&1, fn s -> s["keyid"] == keyid end))
      end)
    end)
  end

  defp floor_file(config), do: Path.join(Trust.state_dir(config), "batch_floor")

  describe "the issued floor" do
    # Both keys sign every batch; a mirror strips the new key's entry, so the
    # sequence floor names only the old key, which is then revoked.
    test "a replayed older batch is refused after the key that set the sequence floor is revoked",
         %{tmp_dir: dir} do
      f = Fixture.new(dir)
      config = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      s2 = TestKeys.new(:p256)
      Fixture.publish_signing_keys(f, [{f.key, "active"}, {s2, "active"}], version: 2)
      Fixture.publish(f, [], sequence: 120, signers: [f.key, s2], issued: ago(7200))
      replay = Fixture.get(:batch)
      Fixture.publish(f, [], sequence: 150, signers: [f.key, s2], issued: ago(60))
      strip(s2.keyid)
      assert {:ok, %{sequence: 150}} = Check.fetch_batch(config)
      assert Trust.read_floor(Trust.state_dir(config)).keys == [f.key.keyid]

      Fixture.publish_signing_keys(f, [{f.key, "revoked"}, {s2, "active"}], version: 3)
      Agent.update(Fixture, &Map.put(&1, :batch, replay))

      assert {:error, "batch issued at " <> rest} = Check.fetch_batch(due(config))
      assert rest =~ "is older than the newest seen"
      assert Trust.read_floor(Trust.state_dir(config)).sequence == 150
    end

    test "batches from two portal nodes a few seconds out of order are accepted",
         %{tmp_dir: dir} do
      f = Fixture.new(dir)
      config = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      Fixture.publish(f, [], sequence: 10, issued: ago(30))
      assert {:ok, %{sequence: 10}} = Check.fetch_batch(config)
      Fixture.publish(f, [], sequence: 11, issued: ago(45))
      assert {:ok, %{sequence: 11}} = Check.fetch_batch(config)
      Fixture.publish(f, [], sequence: 12, issued: ago(330))
      assert {:ok, %{sequence: 12}} = Check.fetch_batch(config)
    end

    # A stolen key signs for a clock 10 days ahead; NTP then corrects it
    # and the list revokes that key.
    test "a floor stored ahead of the clock does not apply until real time reaches it",
         %{tmp_dir: dir} do
      f = Fixture.new(dir)
      config = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      stolen = TestKeys.new(:p256)
      d = 10 * 86_400
      Fixture.publish_signing_keys(f, [{f.key, "active"}, {stolen, "active"}], version: 1)
      Fixture.publish(f, [], sequence: 10, issued: ago(60))
      assert {:ok, _} = Check.fetch_batch(config)

      Fixture.publish(f, [],
        sequence: 11,
        signers: [stolen],
        issued: ago(-d),
        expires: ago(-d - 86_400)
      )

      assert {:ok, _} = Check.fetch_batch(Map.put(config, :clock_offset_seconds, d))
      ahead = Trust.read_floor(Trust.state_dir(config)).issued

      Fixture.publish_signing_keys(f, [{f.key, "active"}, {stolen, "revoked"}], version: 2)
      Fixture.publish(f, [], sequence: 12, issued: ago(600))
      assert {:ok, %{sequence: 12}} = Check.fetch_batch(due(config))
      Fixture.publish(f, [], sequence: 13, issued: ago(10))
      assert {:ok, %{sequence: 13}} = Check.fetch_batch(config)

      assert {:ok, %{sequence: 13}} =
               Check.fetch_batch(Map.put(config, :clock_offset_seconds, 400))

      assert Trust.read_floor(Trust.state_dir(config)).issued == ahead
    end

    test "a floor stored 200 s ahead of the clock still applies", %{tmp_dir: dir} do
      f = Fixture.new(dir)
      config = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      Fixture.publish(f, [], sequence: 10, issued: ago(-200))
      assert {:ok, _} = Check.fetch_batch(config)
      s2 = TestKeys.new(:p256)
      Fixture.publish_signing_keys(f, [{f.key, "revoked"}, {s2, "active"}], version: 2)
      Fixture.publish(f, [], sequence: 5, signers: [s2], issued: ago(600))
      assert {:error, "batch issued at " <> _} = Check.fetch_batch(due(config))
    end

    test "an unreadable floor file is reported once per run", %{tmp_dir: dir} do
      f = Fixture.new(dir)
      config = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      Fixture.publish(f, [], sequence: 10)
      assert {:ok, _} = Check.fetch_batch(config)

      for _run <- 1..2 do
        File.write!(floor_file(config), "{not json")
        out = ExUnit.CaptureIO.capture_io(fn -> assert {:ok, _} = Check.fetch_batch(config) end)
        assert length(String.split(out, "batch floor state")) == 2
      end
    end

    test "never resets: a new signing key does not lower it", %{tmp_dir: dir} do
      f = Fixture.new(dir)
      config = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      Fixture.publish(f, [], sequence: 100, issued: ago(60))
      assert {:ok, _} = Check.fetch_batch(config)
      s2 = TestKeys.new(:p256)
      Fixture.publish_signing_keys(f, [{f.key, "revoked"}, {s2, "active"}], version: 2)
      Fixture.publish(f, [], sequence: 5, signers: [s2], issued: ago(3600))

      assert {:error, "batch issued at " <> _} = Check.fetch_batch(due(config))

      Fixture.publish(f, [], sequence: 5, signers: [s2], issued: ago(10))
      assert {:ok, %{sequence: 5}} = Check.fetch_batch(due(config))
    end

    test "a bundle's batch is held to it; offline.json is not", %{tmp_dir: dir} do
      f = Fixture.new(dir, offline_key: true)
      home = Path.join(dir, "home")
      packages = %{"jason" => manifest(%{"1.0.0" => []})}
      s2 = TestKeys.new(:p256)
      Fixture.publish_signing_keys(f, [{f.key, "active"}, {s2, "active"}], version: 2)
      newer = write_bundle!(f, Path.join(dir, "newer"), packages, sequence: 9, issued: ago(60))
      config = bundle_config(newer, root: f.root_path, home: home)
      assert {:ok, %{sequence: 9}} = Source.batch(config)

      Fixture.publish_signing_keys(f, [{f.key, "revoked"}, {s2, "active"}], version: 3)

      older =
        write_bundle!(f, Path.join(dir, "older"), packages,
          sequence: 3,
          signers: [s2],
          issued: ago(7200)
        )

      assert {:error, {:batch, "batch issued at " <> _}} =
               Source.batch(bundle_config(older, root: f.root_path, home: home))

      floor = File.read!(floor_file(config))

      offline =
        write_bundle!(f, Path.join(dir, "offline"), packages,
          sequence: 3,
          signers: [s2],
          issued: ago(7200),
          offline: true
        )

      assert {:ok, %{offline: true}} =
               Source.batch(bundle_config(offline, root: f.root_path, home: home))

      assert File.read!(floor_file(config)) == floor
    end
  end

  describe "one atomic floor file" do
    test "the sequence, its signers and the issued floor are written together",
         %{tmp_dir: dir} do
      f = Fixture.new(dir)
      config = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      issued = ago(20)
      Fixture.publish(f, [], sequence: 10, issued: issued)
      assert {:ok, _} = Check.fetch_batch(config)
      state_dir = Trust.state_dir(config)
      floor = Trust.read_floor(state_dir)
      assert floor.sequence == 10
      assert floor.keys == [f.key.keyid]
      {:ok, at, _} = DateTime.from_iso8601(issued)
      assert DateTime.compare(floor.issued, at) == :eq
      refute File.exists?(Path.join(state_dir, "state"))
      refute File.exists?(Path.join(state_dir, "state_keys"))
    end

    # A crash between two files once left a sequence beside keys that did
    # not set it; a stray old-format file now binds nothing.
    test "an old-format sequence beside the floor file binds nothing", %{tmp_dir: dir} do
      f = Fixture.new(dir)
      config = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      s0 = TestKeys.new(:p256)
      Fixture.publish_signing_keys(f, [{f.key, "active"}, {s0, "active"}], version: 1)
      Fixture.publish(f, [], sequence: 10)
      assert {:ok, _} = Check.fetch_batch(config)
      File.write!(Path.join(Trust.state_dir(config), "state"), "1000000000")
      Fixture.publish_signing_keys(f, [{f.key, "active"}, {s0, "revoked"}], version: 2)
      Fixture.publish(f, [], sequence: 11)
      assert {:ok, %{sequence: 11}} = Check.fetch_batch(due(config))
    end
  end
end
