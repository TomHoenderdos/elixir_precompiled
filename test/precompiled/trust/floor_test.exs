# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Trust.FloorTest do
  use ExUnit.Case, async: true
  alias Precompiled.Trust

  @moduletag :tmp_dir
  @s1 %{"s1" => :key}
  @s2 %{"s2" => :key}
  @both %{"s1" => :key, "s2" => :key}
  @later ~U[2027-06-01 00:00:00Z]

  test "a floor binds while one of the keys that set it is usable", %{tmp_dir: dir} do
    :ok = Trust.write_state(dir, 1_000_000, @s1, ["s1"])
    assert Trust.floor(dir, @s1) == 1_000_000
    assert Trust.floor(dir, @both) == 1_000_000
  end

  test "a floor set by keys that are all revoked binds nothing", %{tmp_dir: dir} do
    :ok = Trust.write_state(dir, 1_000_000, @s1, ["s1"])
    assert Trust.floor(dir, @s2) == 0
  end

  test "a dual-signed floor survives the revocation of one signer", %{tmp_dir: dir} do
    :ok = Trust.write_state(dir, 50, @both, ["s2", "s1"])
    assert Trust.read_floor(dir).keys == ["s1", "s2"]
    assert Trust.floor(dir, @s2) == 50
  end

  test "adding a key does not reset the floor", %{tmp_dir: dir} do
    :ok = Trust.write_state(dir, 50, @s1, ["s1"])
    assert Trust.floor(dir, @both) == 50
  end

  test "old format: a sequence and its keys in two files bind as before", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "state"), "70")
    File.write!(Path.join(dir, "state_keys"), "s1")
    assert Trust.floor(dir, @s1) == 70
    assert Trust.floor(dir, @s2) == 0
  end

  test "old format: state_role without state_keys, a 0.x floor, binds nothing", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "state"), "4269")
    File.write!(Path.join(dir, "state_role"), "0123456789abcdef")
    assert Trust.floor(dir, @s1) == 0
  end

  test "old format: a sequence with neither file of provenance binds", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "state"), "4269")
    assert Trust.floor(dir, @s1) == 4269
  end

  test "the floor never goes down within its keys", %{tmp_dir: dir} do
    :ok = Trust.write_state(dir, 90, @s1, ["s1"])
    :ok = Trust.write_state(dir, 80, @s1, ["s1"])
    assert Trust.floor(dir, @s1) == 90
  end

  test "a write under keys the old floor does not bind starts a new count", %{tmp_dir: dir} do
    :ok = Trust.write_state(dir, 1_000_000, @s1, ["s1"])
    :ok = Trust.write_state(dir, 5, @s2, ["s2"])
    assert Trust.floor(dir, @s2) == 5
    assert Trust.read_floor(dir).keys == ["s2"]
  end

  test "an older batch written after a newer one moves neither the floor nor its keys",
       %{tmp_dir: dir} do
    :ok = Trust.write_state(dir, 1_000_000_000, @both, ["s1"])
    :ok = Trust.write_state(dir, 90, @both, ["s2"])
    assert %{sequence: 1_000_000_000, keys: ["s1"]} = Trust.read_floor(dir)
    assert Trust.floor(dir, @s2) == 0
  end

  describe "migration from the two-file state" do
    test "the old files decide until the floor file is written", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "state"), "70")
      File.write!(Path.join(dir, "state_keys"), "s1")
      :ok = Trust.write_state(dir, 60, @s1, ["s1"], ~U[2027-01-01 00:00:00Z])
      assert Trust.floor(dir, @s1) == 70
      refute File.exists?(Path.join(dir, "batch_floor"))

      :ok = Trust.write_state(dir, 71, @s1, ["s1"], ~U[2027-01-01 00:00:00Z])
      assert %{sequence: 71, keys: ["s1"]} = Trust.read_floor(dir)
      File.write!(Path.join(dir, "state"), "1000000000")
      assert Trust.floor(dir, @s1) == 71
    end

    test "an old floor with no known keys binds until the first write", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "state"), "40")
      :ok = Trust.write_state(dir, 30, @s1, ["s1"])
      assert Trust.floor(dir, @s1) == 40
      :ok = Trust.write_state(dir, 41, @s1, ["s1"])
      assert Trust.floor(dir, @s1) == 41
    end

    test "an unreadable floor file warns and falls back to the old files", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "state"), "70")
      File.write!(Path.join(dir, "batch_floor"), "{not json")

      out = ExUnit.CaptureIO.capture_io(fn -> assert Trust.floor(dir, @s1) == 70 end)
      assert out =~ "batch floor"
    end
  end

  describe "the issued floor" do
    test "is the newest issued seen and never goes down", %{tmp_dir: dir} do
      :ok = Trust.write_state(dir, 1, @s1, ["s1"], ~U[2027-01-01 10:00:00Z])
      :ok = Trust.write_state(dir, 2, @s1, ["s1"], ~U[2027-01-01 09:58:00Z])
      assert %{sequence: 2, issued: ~U[2027-01-01 10:00:00Z]} = Trust.read_floor(dir)
    end

    test "survives a write under new keys", %{tmp_dir: dir} do
      :ok = Trust.write_state(dir, 100, @s1, ["s1"], ~U[2027-01-01 10:00:00Z])
      :ok = Trust.write_state(dir, 5, @s2, ["s2"], ~U[2027-01-01 10:01:00Z])

      assert %{sequence: 5, keys: ["s2"], issued: ~U[2027-01-01 10:01:00Z]} =
               Trust.read_floor(dir)
    end

    test "refuses only an issued more than 300 s older than it", %{tmp_dir: dir} do
      :ok = Trust.write_state(dir, 1, @s1, ["s1"], ~U[2027-01-01 10:00:00Z])
      assert :ok = Trust.issued_floor(dir, ~U[2027-01-01 09:55:00Z], @later)

      assert {:error, "batch issued at 2027-01-01T09:54:59Z is older than the newest seen " <> _} =
               Trust.issued_floor(dir, ~U[2027-01-01 09:54:59Z], @later)
    end

    test "nothing stored binds nothing", %{tmp_dir: dir} do
      assert :ok = Trust.issued_floor(dir, ~U[2000-01-01 00:00:00Z], @later)
    end

    # A floor a stolen key set while the clock ran ahead must not refuse
    # honest batches after NTP; it is kept for when real time reaches it.
    test "a floor more than 300 s ahead of the clock does not apply, and is kept",
         %{tmp_dir: dir} do
      :ok = Trust.write_state(dir, 1, @s1, ["s1"], ~U[2028-01-01 10:00:00Z])
      assert :ok = Trust.issued_floor(dir, ~U[2027-01-01 08:00:00Z], ~U[2027-01-01 10:00:00Z])
      assert Trust.read_floor(dir).issued == ~U[2028-01-01 10:00:00Z]

      assert {:error, "batch issued at " <> _} =
               Trust.issued_floor(dir, ~U[2028-01-01 09:54:59Z], ~U[2028-01-01 09:57:00Z])
    end
  end
end
