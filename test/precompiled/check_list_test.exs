# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.CheckListTest do
  use ExUnit.Case, async: false
  alias Precompiled.{Check, Fixture, TestKeys}

  @moduletag :tmp_dir

  setup_all do
    start_supervised!(Precompiled.TestServer)
    :ok
  end

  setup %{tmp_dir: dir} do
    f = Fixture.new(dir)
    Fixture.publish(f, [])
    config = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
    %{f: f, config: config}
  end

  test "the list is fetched with the root, and the batch verifies under it", %{config: config} do
    assert {:ok, %{sequence: _}} = Check.fetch_batch(config)
    assert Fixture.requests_to("/precompiled/keys/signing.json") == 1
  end

  test "a batch by a key the stored list does not name fetches root and list once more",
       %{f: f, config: config} do
    {:ok, _} = Check.fetch_batch(config)
    s2 = TestKeys.new(:p256)
    Fixture.publish_signing_keys(f, [{f.key, "active"}, {s2, "active"}], version: 2)
    Fixture.publish(%{f | key: s2}, [])
    Fixture.clear_requests()
    assert {:ok, _} = Check.fetch_batch(config)
    assert Fixture.requests_to("/precompiled/keys/signing.json") == 1
    assert Fixture.requests_to("/precompiled/root.json") == 1
  end

  test "a revoked signer is refused at the next hourly list check", %{f: f, config: config} do
    {:ok, _} = Check.fetch_batch(config)
    s2 = TestKeys.new(:p256)
    Fixture.publish_signing_keys(f, [{f.key, "revoked"}, {s2, "active"}], version: 2)
    # Within the hour the stored list still names it active: accepted.
    assert {:ok, _} = Check.fetch_batch(config)
    # The check is due: the new list revokes it; no retry after a due check.
    assert {:error, "batch signature invalid"} =
             Check.fetch_batch(Map.put(config, :root_check_seconds, 0))
  end

  test "no list anywhere: every dependency misses with the list's reason",
       %{f: f, config: config} do
    Fixture.withdraw_signing_keys(f)
    assert {:error, "signing key list unavailable: " <> _} = Check.fetch_batch(config)
  end

  test "offline with a stored list: no request, the stored list judges the cached batch",
       %{config: config} do
    {:ok, _} = Check.fetch_batch(config)
    Fixture.clear_requests()
    assert {:ok, _} = Check.fetch_batch(Map.put(config, :offline, true))
    assert Fixture.requests() == []
  end

  test "offline with no stored list: the list is unavailable, nothing is asked",
       %{config: config} do
    assert {:error, "signing key list unavailable: " <> _} =
             Check.fetch_batch(Map.put(config, :offline, true))

    assert Fixture.requests_to("/precompiled/keys/signing.json") == 0
  end

  test "a stored list that is no longer usable is updated with the root before the check is due",
       %{f: f, config: config} do
    {:ok, _} = Check.fetch_batch(config)
    home = config.home
    [dir] = File.ls!(home)
    File.rm!(Path.join([home, dir, "signing_keys.json"]))
    Fixture.publish_signing_keys(f, [{f.key, "active"}], version: 2)
    Fixture.clear_requests()
    assert {:ok, _} = Check.fetch_batch(config)
    assert Fixture.requests_to("/precompiled/keys/signing.json") == 1
    assert Fixture.requests_to("/precompiled/root.json") == 1
  end

  test "an unreachable list with a usable stored one keeps working with a warning",
       %{config: config} do
    {:ok, _} = Check.fetch_batch(config)
    Fixture.fail_next("/precompiled/keys/signing.json", [502, 502, 502])

    out =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        send(
          self(),
          {:stdio,
           ExUnit.CaptureIO.capture_io(fn ->
             send(self(), {:r, Check.fetch_batch(Map.put(config, :root_check_seconds, 0))})
           end)}
        )
      end)

    assert_received {:r, {:ok, _}}
    assert_received {:stdio, stdio}
    assert stdio <> out =~ "signing key list update failed ("
    assert stdio <> out =~ "); using version 1"
  end
end
