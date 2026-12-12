# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.CheckRootsTest do
  use ExUnit.Case, async: false
  alias Precompiled.{Check, Fixture, TestKeys, Trust}

  @moduletag :tmp_dir

  setup_all do
    start_supervised!(Precompiled.TestServer)
    :ok
  end

  # The result and everything printed to stdout and stderr.
  defp quiet(fun) do
    err =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        send(self(), {:out, ExUnit.CaptureIO.capture_io(fn -> send(self(), {:r, fun.()}) end)})
      end)

    assert_received {:r, r}
    assert_received {:out, out}
    {r, out <> err}
  end

  defp root_env(f, version) do
    rk = f.root_key

    Fixture.sign(
      Fixture.root_payload(rk.keyid, rk.public, Fixture.in_a_year(), version),
      [rk],
      :root
    )
  end

  defp due(config), do: Map.put(config, :root_check_seconds, 0)

  defp chain_versions(config) do
    Path.join(Trust.state_dir(config), "roots.json")
    |> File.read!()
    |> :json.decode()
    |> Enum.map(fn env ->
      env["payload"]
      |> Base.url_decode64!(padding: false)
      |> :json.decode()
      |> Map.fetch!("version")
    end)
  end

  describe "two clients that ship different roots share one home" do
    # A home at v5 (walked v3 -> v4 -> v5); then a release that ships v4.
    test "the newer client's shipped root inside the adopted chain still ends on the newest root",
         %{tmp_dir: dir} do
      f = Fixture.new(dir, root_version: 3, root_expires: Fixture.in_a_year())
      Fixture.publish(f, [])
      old = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      assert {:ok, _} = Check.fetch_batch(old)

      v4 = root_env(f, 4)
      v5 = root_env(f, 5)
      Fixture.serve_roots(f, %{4 => v4})
      Fixture.serve_root(f, v5)
      assert {:ok, _} = Check.fetch_batch(due(old))
      assert {:ok, %{"version" => 5}} = Trust.load_root(old)

      v4_path = Path.join(dir, "root-v4.json")
      File.write!(v4_path, :json.encode(v4))
      new = %{old | root_path: v4_path}
      assert Trust.state_dir(new) == Trust.state_dir(old)

      assert {:ok, %{"version" => 5}} = Trust.load_root(new)
      assert {:ok, %{"version" => 5}} = Trust.load_root(new, offline: true)
      assert {:ok, _} = Check.fetch_batch(new)
      assert {:ok, _} = Check.fetch_batch(due(new))
      assert {:ok, _} = Check.fetch_batch(old)

      # The newer client adopts v6 and keeps every root on file.
      Fixture.serve_root(f, root_env(f, 6))
      assert {:ok, _} = Check.fetch_batch(due(new))
      assert chain_versions(new) == [4, 5, 6]
      assert {:ok, %{"version" => 6}} = Trust.load_root(old)
    end

    # v4 adds a second root key; v5 names only the new one. The newer client
    # (ships v4) runs first and writes a chain the older one cannot fold.
    test "an older client heals a chain it cannot fold by walking from its own root",
         %{tmp_dir: dir} do
      f = Fixture.new(dir, root_version: 3, root_expires: Fixture.in_a_year())
      Fixture.publish(f, [])
      old = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      rk = f.root_key
      # Sorts after the old key: the state dir keeps its name.
      k2 =
        Stream.repeatedly(fn -> TestKeys.new(:ed25519) end) |> Enum.find(&(&1.keyid > rk.keyid))

      exp = Fixture.in_a_year()

      v4 =
        Fixture.split_root_payload([rk, k2], [f.intermediate], [], exp, 4)
        |> Fixture.sign([rk, k2], :root)

      v5 =
        Fixture.split_root_payload([k2], [f.intermediate], [], exp, 5)
        |> Fixture.sign([k2], :root)

      Fixture.serve_roots(f, %{4 => v4})
      Fixture.serve_root(f, v5)

      v4_path = Path.join(dir, "root-v4.json")
      File.write!(v4_path, :json.encode(v4))
      new = %{old | root_path: v4_path}
      assert Trust.state_dir(new) == Trust.state_dir(old)

      assert {:ok, _} = Check.fetch_batch(new)
      assert {:ok, _} = Check.fetch_batch(old)
      assert {:ok, %{"version" => 5}} = Trust.load_root(old)
      assert {:ok, _} = Check.fetch_batch(due(old))
      assert {:ok, _} = Check.fetch_batch(new)
    end

    test "a chain the source no longer serves stays an error that advises no floor removal",
         %{tmp_dir: dir} do
      f = Fixture.new(dir, root_version: 3, root_expires: Fixture.in_a_year())
      Fixture.publish(f, [])
      config = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      Fixture.serve_root(f, root_env(f, 4))
      assert {:ok, _} = Check.fetch_batch(config)
      assert {:ok, %{"version" => 4}} = Trust.load_root(config)
      File.rm!(Path.join(Trust.state_dir(config), "roots.json"))
      Fixture.serve_root(f, f.root_env)

      {result, _out} = quiet(fn -> Check.fetch_batch(config) end)
      assert {:error, "root version 3 is older than 4" <> rest} = result
      refute rest =~ "delete "
    end
  end

  describe "a root refused only for a clock behind its issued time" do
    # The intermediate key was replaced ten minutes ago; the device's clock
    # is an hour behind, so it cannot adopt the new root, and the list the
    # new intermediate key signed does not verify under the old one.
    test "names the clock when the list then fails", %{tmp_dir: dir} do
      f = Fixture.new(dir, root_version: 3, root_expires: Fixture.in_a_year())
      now = DateTime.utc_now()
      old = DateTime.add(now, -7200)
      i2 = TestKeys.new(:p256)
      rk = f.root_key

      v3 =
        Fixture.split_root_payload([rk], [f.intermediate], [], Fixture.in_a_year(), 3,
          issued: DateTime.to_iso8601(DateTime.add(now, -2 * 86_400))
        )
        |> Fixture.sign([rk], :root)

      File.write!(f.root_path, :json.encode(v3))

      v4 =
        Fixture.split_root_payload([rk], [i2], [], Fixture.in_a_year(), 4,
          issued: DateTime.to_iso8601(DateTime.add(now, -600))
        )
        |> Fixture.sign([rk], :root)

      Fixture.serve_root(f, v4)
      Fixture.publish_signing_keys(f, [{f.key, "active"}], version: 2, signers: [i2], issued: old)
      Fixture.publish(f, [], issued: DateTime.to_iso8601(old))

      assert {:ok, _} =
               Check.fetch_batch(Precompiled.TestServer.config(f, home: Path.join(dir, "ok")))

      slow =
        Precompiled.TestServer.config(f,
          home: Path.join(dir, "slow"),
          clock_offset_seconds: -3600
        )

      {result, _out} = quiet(fn -> Check.fetch_batch(slow) end)
      assert {:error, "clock: root issued at " <> rest = why} = result
      assert rest =~ "is in the future"
      assert Trust.clock_refusal?(why)
    end

    test "a refusal the clock does not explain keeps its own reason", %{tmp_dir: dir} do
      f = Fixture.new(dir, root_version: 3, root_expires: Fixture.in_a_year())
      Fixture.publish(f, [])
      config = Precompiled.TestServer.config(f, home: Path.join(dir, "home"))
      stranger = TestKeys.new(:p256)
      Fixture.publish(f, [], signers: [stranger])
      assert {:error, "batch signature invalid"} = Check.fetch_batch(config)
    end
  end
end
