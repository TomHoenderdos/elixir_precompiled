# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.ShippedRootTest do
  use ExUnit.Case, async: false
  alias Precompiled.Fixture, as: F
  alias Precompiled.Trust
  @moduletag :tmp_dir
  # Tests tagged :shipped_root need the shipped root to verify under this
  # client's rules: excluded while priv/precompiled/root.json is not yet a
  # tiered root (test_helper.exs).

  @shipped Path.expand("../../priv/precompiled/root.json", __DIR__)
  @portal_roots Path.expand("../fixtures/portal_roots", __DIR__)
  @cap_seconds 400 * 86_400

  setup_all do
    start_supervised!(Precompiled.TestServer)
    :ok
  end

  defp portal_roots(dir \\ @portal_roots) do
    dir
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

  # :ok when `shipped` is byte for byte one of the roots in `roots_dir`, and
  # this client's own walk, served those roots, goes from it to the newest.
  defp check_shipped(shipped, roots_dir, tmp) do
    vs = portal_roots(roots_dir)
    bytes = Map.new(vs, &{&1, File.read!(Path.join(roots_dir, "#{&1}.json"))})

    case Enum.find(vs, &(bytes[&1] == File.read!(shipped))) do
      nil ->
        {:error, "not a committed root"}

      from ->
        newest = List.last(vs)
        envs = Map.new(vs, &{&1, :json.decode(bytes[&1])})
        F.serve_roots(%{}, Map.drop(envs, Enum.to_list(1..from)))
        F.serve_root(%{}, envs[newest])

        config = %{
          source: F.base_url(),
          except: [],
          root_path: shipped,
          home: Path.join(tmp, "walk-#{from}"),
          fetch_retry_waits_ms: [0, 0]
        }

        with {:ok, root} <- Trust.load_root(config),
             {:ok, %{"version" => ^newest}} <-
               Trust.update_root(config, root, &Precompiled.HTTP.get/1) do
          :ok
        else
          other -> {:error, "walk from root #{from} did not reach #{newest}: #{inspect(other)}"}
        end
    end
  end

  test "the copied portal roots are 1..N without a gap" do
    vs = portal_roots()
    assert vs == Enum.to_list(1..length(vs))
  end

  # Any committed root may be shipped: a portal re-sign needs no client
  # release, only a copy of the new root here. The release check below keeps
  # the shipped root fresh.
  @tag :shipped_root
  test "the shipped root is a committed root, and the client walks from it to the newest", %{
    tmp_dir: dir
  } do
    assert :ok == check_shipped(@shipped, @portal_roots, dir)
  end

  @tag :shipped_root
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
  @tag :shipped_root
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

  # The check itself, on a chain of its own: an older committed root may be
  # shipped (the client walks from it); a root the portal never committed
  # may not.
  test "the shipped-root check takes any committed root and refuses any other", %{
    tmp_dir: dir
  } do
    key = fn ->
      {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
      %{keyid: F.sha(pub), public: pub, private: priv}
    end

    [k1, k2, k3] = [key.(), key.(), key.()]
    roots = Path.join(dir, "roots")
    File.mkdir_p!(roots)
    v1 = F.sign(F.root_payload(k1.keyid, k1.public, F.in_a_year(), 1), [k1], :root)
    v2 = F.sign(F.root_payload(k2.keyid, k2.public, F.in_a_year(), 2), [k1, k2], :root)
    File.write!(Path.join(roots, "1.json"), :json.encode(v1))
    File.write!(Path.join(roots, "2.json"), :json.encode(v2))

    for v <- [1, 2],
        do: assert(:ok == check_shipped(Path.join(roots, "#{v}.json"), roots, dir), "v#{v}")

    stranger = Path.join(dir, "stranger.json")

    File.write!(
      stranger,
      :json.encode(F.sign(F.root_payload(k3.keyid, k3.public, F.in_a_year(), 1), [k3], :root))
    )

    assert {:error, "not a committed root"} = check_shipped(stranger, roots, dir)
  end

  # A release ships a root that lives on for more than 150 days: a month of
  # slack against the six-month re-sign.
  @tag :release
  test "the shipped root expires more than 150 days from now" do
    {:ok, expires, _} = DateTime.from_iso8601(payload(@shipped)["expires"])
    assert DateTime.diff(expires, DateTime.utc_now(), :day) > 150
  end
end
