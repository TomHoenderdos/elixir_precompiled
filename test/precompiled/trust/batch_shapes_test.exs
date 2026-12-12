# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Trust.BatchShapesTest do
  # The portal's batch shape fixture, byte for byte: the portal refuses to
  # sign every invalid shape; the client must agree on the core fields.
  use ExUnit.Case, async: false
  alias Precompiled.Fixture, as: F
  alias Precompiled.Trust
  alias Precompiled.Trust.SigningKeys

  @moduletag :tmp_dir

  @shapes Path.expand("../../fixtures/batch_shapes.json", __DIR__)
          |> File.read!()
          |> :json.decode()

  # Fields the client reads leniently where the portal refuses: a dropped
  # origin, an ignored table, a manifest map checked per dependency later.
  @lenient ~w(content systems release_index otp_compiler_floors)

  setup %{tmp_dir: dir} do
    f = F.new(dir)
    config = %{source: F.base_url(), root_path: f.root_path, fetch_retry_waits_ms: [0, 0]}
    {:ok, root} = Trust.load_root(Map.put(config, :home, Path.join(dir, "probe")))
    {:ok, list} = SigningKeys.verify_signed(F.get(:signing_keys), root)
    %{f: f, config: config, root: root, list: list, dir: dir}
  end

  # Every shape is issued 2027-01-01T00:00:00Z and lives a day.
  @now ~U[2027-01-01 01:00:00Z]

  # The doc signed by the fixture's signing key, judged at @now in a fresh home.
  defp judge(doc, c) do
    env = doc |> :json.encode() |> F.sign([c.f.key], :batch) |> :json.encode()
    now = @now

    config =
      Map.merge(c.config, %{
        home: Path.join(c.dir, "home-#{System.unique_integer([:positive])}"),
        clock_offset_seconds: DateTime.diff(now, DateTime.utc_now(), :second)
      })

    Trust.fetch_batch_cached(config, c.root, c.list, fn _url, _etag ->
      {:ok, IO.iodata_to_binary(env), nil}
    end)
  end

  defp lenient?(%{"why" => why, "doc" => doc}),
    do:
      why in @lenient or (why == "sequence" and doc["sequence"] == 0) or
        (why == "manifests" and is_map(doc["manifests"]))

  test "every valid shape is accepted, its sequence and manifests read", c do
    for doc <- @shapes["valid"] do
      assert {:ok, batch} = judge(doc, c), inspect(doc)
      assert batch.sequence == doc["sequence"]
      assert batch.manifests == doc["manifests"]
    end
  end

  test "every invalid shape of a core field is refused", c do
    core = Enum.reject(@shapes["invalid"], &lenient?/1)
    assert length(core) >= 6

    for %{"why" => why, "doc" => doc} <- core do
      assert {:error, reason} = judge(doc, c), why
      # The shape's own refusal, never a clock or signature one.
      assert reason == "batch malformed" or reason =~ "before the single manifest format",
             "#{why}: #{reason}"
    end
  end

  test "every invalid shape is either a core field or a known lenient one" do
    whys = @shapes["invalid"] |> Enum.map(& &1["why"]) |> Enum.uniq() |> Enum.sort()

    assert whys ==
             Enum.sort(~w(version sequence manifests manifests_v2 issued expires) ++ @lenient)
  end
end
