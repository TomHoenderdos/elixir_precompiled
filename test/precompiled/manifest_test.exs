# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.ManifestTest do
  use ExUnit.Case, async: true
  alias Precompiled.Manifest

  @entry %{"ebin" => [], "priv" => [], "build" => %{"elixir" => "1.20.3", "otp" => "29"}}

  # The retired target-keyed shape carried no "format": it is refused,
  # never translated into builds.
  test "a document without format is refused, never read" do
    retired = %{
      "versions" => %{"1.0.0" => %{"pure_elixir" => @entry, "nerves_system_rpi4" => @entry}}
    }

    assert {:fail, "manifest malformed"} = Manifest.normalize(retired)

    assert {:fail, "manifest malformed"} =
             Manifest.normalize(%{"versions" => %{"1.0.0" => %{"builds" => []}}})
  end

  test "a document passes through and keeps its dep_env" do
    doc = %{
      "format" => 2,
      "versions" => %{
        "1.0.0" => %{
          "builds" => [
            Map.put(@entry, "target", "pure_elixir") |> put_in(["build", "dep_env"], "dev")
          ]
        }
      }
    }

    assert {:ok, ^doc} = Manifest.normalize(doc)
  end

  test "a build's manager passes through" do
    entry = put_in(@entry, ["build", "manager"], "rebar3")

    doc = %{
      "format" => 2,
      "versions" => %{"1.0.0" => %{"builds" => [Map.put(entry, "target", "pure_elixir")]}}
    }

    assert {:ok, ^doc} = Manifest.normalize(doc)
  end

  test "any format but 2 is refused" do
    for format <- [1, 3, "2", 2.0, nil] do
      text = "manifest format #{inspect(format)} not supported"
      assert {:fail, ^text} = Manifest.normalize(%{"format" => format, "versions" => %{}})
    end
  end

  test "garbage is refused" do
    assert {:fail, "manifest malformed"} = Manifest.normalize(%{"versions" => "nope"})

    assert {:fail, "manifest malformed"} =
             Manifest.normalize(%{
               "format" => 2,
               "versions" => %{"1.0.0" => %{"builds" => "nope"}}
             })
  end

  test "a build whose build is not a map passes through for Match to judge" do
    doc = %{
      "format" => 2,
      "versions" => %{"1.0.0" => %{"builds" => [%{"target" => "pure_elixir", "build" => "x"}]}}
    }

    assert {:ok, ^doc} = Manifest.normalize(doc)
  end

  test "builds_with_inputs is accepted beside builds, and a non-list refused" do
    ok = %{
      "format" => 2,
      "versions" => %{"1.0.0" => %{"builds" => [], "builds_with_inputs" => []}}
    }

    assert {:ok, ^ok} = Manifest.normalize(ok)

    plain = %{"format" => 2, "versions" => %{"1.0.0" => %{"builds" => []}}}
    assert {:ok, ^plain} = Manifest.normalize(plain)

    bad = put_in(ok, ["versions", "1.0.0", "builds_with_inputs"], %{})
    assert {:fail, "manifest malformed"} = Manifest.normalize(bad)
  end

  # builds_closure (0.7.0) holds world builds. One that is not a list is
  # dropped: the version's other builds still serve.
  test "builds_closure is accepted, and a non-list one dropped" do
    ok = %{
      "format" => 2,
      "versions" => %{"1.0.0" => %{"builds" => [], "builds_closure" => [%{"target" => "x"}]}}
    }

    assert {:ok, ^ok} = Manifest.normalize(ok)

    for bad <- [%{}, "nope", nil, 1] do
      doc = put_in(ok, ["versions", "1.0.0", "builds_closure"], bad)
      assert {:ok, m} = Manifest.normalize(doc)
      assert m["versions"]["1.0.0"] == %{"builds" => []}
    end
  end

  # builds_host_native (#85) holds host-native builds, read only with the
  # host_native opt-in. One that is not a list is dropped: the version's
  # other builds still serve.
  test "builds_host_native is accepted, and a non-list one dropped" do
    ok = %{
      "format" => 2,
      "versions" => %{
        "1.0.0" => %{"builds" => [], "builds_host_native" => [%{"target" => "host_native"}]}
      }
    }

    assert {:ok, ^ok} = Manifest.normalize(ok)

    for bad <- [%{}, "nope", nil, 1] do
      doc = put_in(ok, ["versions", "1.0.0", "builds_host_native"], bad)
      assert {:ok, m} = Manifest.normalize(doc)
      assert m["versions"]["1.0.0"] == %{"builds" => []}
    end
  end

  test "a manifest without builds_closure passes through unchanged" do
    doc = %{
      "format" => 2,
      "versions" => %{"1.0.0" => %{"builds" => [], "builds_with_inputs" => []}}
    }

    assert {:ok, ^doc} = Manifest.normalize(doc)
  end

  # foreign_priv (0.8.0) holds the builds whose compile wrote Kino.JS
  # archives into kino's priv, and kino's own. A malformed one is dropped
  # alone: the version and its other lists still serve.
  test "a well-formed foreign_priv is kept, and a malformed one dropped alone" do
    good = %{
      "builds" => [%{"target" => "pure_elixir"}],
      "builds_closure" => [%{"target" => "pure_elixir"}]
    }

    doc = fn foreign ->
      %{
        "format" => 2,
        "versions" => %{
          "1.0.0" => %{
            "builds" => [],
            "foreign_priv" => foreign,
            "deterministic" => %{"builds" => [], "foreign_priv" => foreign}
          }
        }
      }
    end

    assert {:ok, %{"versions" => %{"1.0.0" => v}}} = Manifest.normalize(doc.(good))
    assert v["foreign_priv"] == good
    assert v["deterministic"]["foreign_priv"] == good

    assert {:ok, %{"versions" => %{"1.0.0" => v}}} =
             Manifest.normalize(doc.(Map.put(good, "builds_closure", "x")))

    assert v["foreign_priv"] == Map.delete(good, "builds_closure")
    assert v["deterministic"]["foreign_priv"] == Map.delete(good, "builds_closure")

    for bad <- ["x", [], %{}, %{"builds" => "x"}, %{"builds" => [], "builds_with_inputs" => "x"}] do
      assert {:ok, %{"versions" => %{"1.0.0" => v}}} = Manifest.normalize(doc.(bad)), inspect(bad)
      refute Map.has_key?(v, "foreign_priv")
      refute Map.has_key?(v["deterministic"], "foreign_priv")
      assert v["builds"] == []
    end
  end
end
