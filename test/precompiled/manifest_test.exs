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
      "format" => 3,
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
      "format" => 3,
      "versions" => %{"1.0.0" => %{"builds" => [Map.put(entry, "target", "pure_elixir")]}}
    }

    assert {:ok, ^doc} = Manifest.normalize(doc)
  end

  # Format 2 (a version's builds under several lists) is the shape before
  # 1.0.0: refused whole, as any other format, never read.
  test "any format but 3 is refused" do
    for format <- [1, 2, 4, "3", 3.0, nil] do
      text = "manifest format #{inspect(format)} not supported"
      assert {:fail, ^text} = Manifest.normalize(%{"format" => format, "versions" => %{}})
    end

    v2 = %{"format" => 2, "versions" => %{"1.0.0" => %{"builds" => []}}}
    assert {:fail, "manifest format 2 not supported"} = Manifest.normalize(v2)
  end

  test "garbage is refused" do
    assert {:fail, "manifest malformed"} = Manifest.normalize(%{"versions" => "nope"})
    assert {:fail, "manifest malformed"} = Manifest.normalize(%{"format" => 3})

    for version <- [%{"builds" => "nope"}, %{"builds" => nil}, %{}, [], "x"] do
      assert {:fail, "manifest malformed"} =
               Manifest.normalize(%{"format" => 3, "versions" => %{"1.0.0" => version}}),
             inspect(version)
    end
  end

  test "an empty build list is a version with nothing built" do
    doc = %{"format" => 3, "versions" => %{"1.0.0" => %{"builds" => []}}}
    assert {:ok, ^doc} = Manifest.normalize(doc)
  end

  # Match judges each entry (Match.kind/1 and the rules): an odd entry is a
  # miss for that build, never a refusal of the document.
  test "an entry whose build is not a map passes through for Match to judge" do
    doc = %{
      "format" => 3,
      "versions" => %{"1.0.0" => %{"builds" => [%{"target" => "pure_elixir", "build" => "x"}]}}
    }

    assert {:ok, ^doc} = Manifest.normalize(doc)
  end

  test "a version's other keys are left alone and never read" do
    doc = %{
      "format" => 3,
      "versions" => %{"1.0.0" => %{"builds" => [], "builds_closure" => "x"}}
    }

    assert {:ok, ^doc} = Manifest.normalize(doc)
  end
end
