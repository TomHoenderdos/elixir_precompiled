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
    assert File.read!(Path.join(dir, "state_keys")) == "s1\ns2"
    assert Trust.floor(dir, @s2) == 50
  end

  test "adding a key does not reset the floor", %{tmp_dir: dir} do
    :ok = Trust.write_state(dir, 50, @s1, ["s1"])
    assert Trust.floor(dir, @both) == 50
  end

  test "a crash between the two writes never refuses falsely", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "state"), "70")
    File.write!(Path.join(dir, "state_keys"), "s1")
    assert Trust.floor(dir, @s1) == 70
    assert Trust.floor(dir, @s2) == 0
  end

  test "state_role without state_keys: a 0.x floor binds nothing", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "state"), "4269")
    File.write!(Path.join(dir, "state_role"), "0123456789abcdef")
    assert Trust.floor(dir, @s1) == 0
  end

  test "neither file: unknown provenance binds", %{tmp_dir: dir} do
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
    assert File.read!(Path.join(dir, "state_keys")) == "s2"
  end

  test "an older batch written after a newer one moves neither the floor nor its keys",
       %{tmp_dir: dir} do
    :ok = Trust.write_state(dir, 1_000_000_000, @both, ["s1"])
    :ok = Trust.write_state(dir, 90, @both, ["s2"])
    assert File.read!(Path.join(dir, "state")) == "1000000000"
    assert File.read!(Path.join(dir, "state_keys")) == "s1"
    assert Trust.floor(dir, @s2) == 0
  end
end
