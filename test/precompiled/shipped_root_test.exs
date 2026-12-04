# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.ShippedRootTest do
  use ExUnit.Case, async: false
  alias Precompiled.Fixture, as: F
  alias Precompiled.Trust
  @moduletag :tmp_dir

  @shipped Path.expand("../../priv/precompiled/root.json", __DIR__)
  @portal_roots Path.expand("../fixtures/portal_roots", __DIR__)
  @cap_seconds 400 * 86_400

  setup_all do
    start_supervised!(Precompiled.TestServer)
    :ok
  end

  defp portal_roots() do
    @portal_roots
    |> File.ls!()
    |> Enum.map(&(&1 |> String.replace_suffix(".json", "") |> String.to_integer()))
    |> Enum.sort()
  end

  defp payload(path) do
    path
    |> File.read!()
    |> :json.decode()
    |> Map.fetch!("payload")
    |> Base.url_decode64!(padding: false)
    |> :json.decode()
  end

  test "the copied portal roots are 1..N without a gap" do
    vs = portal_roots()
    assert vs == Enum.to_list(1..length(vs))
  end

  test "the shipped root is the portal's newest committed root, byte for byte" do
    n = List.last(portal_roots())
    assert File.read!(@shipped) == File.read!(Path.join(@portal_roots, "#{n}.json"))
  end

  test "the shipped root verifies under itself and is unexpired", %{tmp_dir: dir} do
    config = %{
      source: "https://example.invalid/api/precompiled",
      except: [],
      root_path: @shipped,
      home: dir
    }

    assert {:ok, %{"version" => _}} = Trust.load_root(config)
  end

  test "every portal root after version 1 has issued and lives at most 400 days" do
    for v <- portal_roots(), v > 1 do
      root = payload(Path.join(@portal_roots, "#{v}.json"))
      {:ok, issued, _} = DateTime.from_iso8601(root["issued"])
      {:ok, expires, _} = DateTime.from_iso8601(root["expires"])
      assert DateTime.diff(expires, issued) in 1..@cap_seconds, "roots/#{v}.json"
    end
  end

  # The portal's chain, folded by this client's own walk.
  test "the client walks the portal's chain from root 1 to the newest", %{tmp_dir: dir} do
    vs = portal_roots()
    envs = Map.new(vs, &{&1, :json.decode(File.read!(Path.join(@portal_roots, "#{&1}.json")))})
    F.serve_roots(%{}, Map.delete(envs, 1))
    F.serve_root(%{}, envs[List.last(vs)])

    config = %{
      source: F.base_url(),
      except: [],
      root_path: Path.join(@portal_roots, "1.json"),
      home: dir,
      fetch_retry_waits_ms: [0, 0]
    }

    {:ok, v1} = Trust.load_root(config)
    assert {:ok, %{"version" => n}} = Trust.update_root(config, v1, &Precompiled.HTTP.get/1)
    assert n == List.last(vs)
  end

  # A release ships a root that lives on for more than 150 days: a month of
  # slack against the six-month re-sign.
  @tag :release
  test "the shipped root expires more than 150 days from now" do
    {:ok, expires, _} = DateTime.from_iso8601(payload(@shipped)["expires"])
    assert DateTime.diff(expires, DateTime.utc_now(), :day) > 150
  end
end
