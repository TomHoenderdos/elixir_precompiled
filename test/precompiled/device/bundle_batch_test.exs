# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.BundleBatchTest do
  # The fixture is one shared Agent.
  use ExUnit.Case, async: false
  import Precompiled.DeviceFixture
  alias Precompiled.Device.Source
  alias Precompiled.{Fixture, TestKeys}

  @moduletag :tmp_dir

  describe "bundles" do
    test "a bundle with keys/signing.json installs from its batch.json", %{tmp_dir: dir} do
      bundle = bundle(dir, offline: false)
      assert File.exists?(Path.join(bundle, "keys/signing.json"))
      assert {:ok, batch} = Source.batch(bundle_config(bundle))
      refute Map.get(batch, :offline)
      assert Map.keys(batch.manifests) == ["jason"]
    end

    test "a bundle without keys/signing.json: the batch path is refused, offline.json still works",
         %{tmp_dir: dir} do
      plain = bundle(dir, offline: false)
      File.rm!(Path.join(plain, "keys/signing.json"))

      assert {:error, {:batch, "signing key list unavailable: " <> _}} =
               Source.batch(bundle_config(plain))

      with_offline = bundle(Path.join(dir, "b2"), offline: true)
      File.rm!(Path.join(with_offline, "keys/signing.json"))
      assert {:ok, %{offline: true}} = Source.batch(bundle_config(with_offline))
    end

    test "a bundle's list that the trusted root's intermediate key did not sign: refused",
         %{tmp_dir: dir} do
      f = Fixture.new(dir, offline_key: true)
      plain = write_bundle!(f, dir, %{"jason" => manifest(%{"1.0.0" => []})})
      stranger = TestKeys.new(:p256)
      forged = Fixture.signing_keys(f, [{f.key, "active"}], version: 2, signers: [stranger])
      File.write!(Path.join(plain, "keys/signing.json"), forged)

      assert {:error, {:batch, why}} = Source.batch(bundle_config(plain))
      assert why =~ "signing key list"
    end

    # A device's home keeps one stored list, whichever source brought it.
    test "a bundle carrying a list older than the stored one: the stored list decides",
         %{tmp_dir: dir} do
      f = Fixture.new(dir, offline_key: true)
      next = TestKeys.new(:p256)
      home = Path.join(dir, "home")
      packages = %{"jason" => manifest(%{"1.0.0" => []})}

      Fixture.publish_signing_keys(f, [{f.key, "revoked"}, {next, "active"}], version: 2)
      newer = write_bundle!(f, Path.join(dir, "newer"), packages, signers: [next])
      assert {:ok, _} = Source.batch(bundle_config(newer, root: f.root_path, home: home))

      # An older bundle: list version 1 names the revoked key active and its
      # batch is signed by that key.
      Fixture.publish_signing_keys(f, [{f.key, "active"}], version: 1)
      older = write_bundle!(f, Path.join(dir, "older"), packages, sequence: 2)

      assert {:error, {:batch, why}} =
               Source.batch(bundle_config(older, root: f.root_path, home: home))

      assert why =~ "batch signature invalid"

      # The same bundle verifies in a home that never stored the newer list.
      assert {:ok, _} =
               Source.batch(
                 bundle_config(older, root: f.root_path, home: Path.join(dir, "fresh"))
               )

      # A bundle with a newer list than the stored one brings it in.
      Fixture.publish_signing_keys(f, [{next, "active"}], version: 3)
      newest = write_bundle!(f, Path.join(dir, "newest"), packages, signers: [next], sequence: 3)
      assert {:ok, _} = Source.batch(bundle_config(newest, root: f.root_path, home: home))
    end
  end
end
