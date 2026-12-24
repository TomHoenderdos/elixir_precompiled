# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.RelocatedMatchTest do
  # Relocated builds (0.9.0): a version's entries with a `relocation`
  # record, read only after the regular, host-native and foreign builds
  # missed, taken only on OTP 28 or later and with this project's paths its
  # own real paths.
  use ExUnit.Case, async: true

  alias Precompiled.{Match, Relocate}

  @fine {:hex, :fine, "0.2.0", "i", [:mix], [], "hexpm", "FOUTER"}
  @slots %{"deps" => "/home/u/app/deps", "build" => "/home/u/app/_build/dev"}
  # The builder's own three roots, as the portal's worker writes them.
  defp record(kind \\ "binary") do
    1
    |> Relocate.pinned_record()
    |> Map.put("files", [
      %{
        "path" => "ebin/Elixir.Fine.beam",
        "occurrences" => [
          %{
            "chunk" => "LitT",
            "index" => 0,
            "term" => [],
            "kind" => kind,
            "parts" => ["", "deps", "/fine/c_include"]
          }
        ]
      }
    ])
  end

  defp relocated_build(over \\ %{}) do
    Map.merge(
      %{
        "target" => "pure_elixir",
        "ebin" => [
          %{
            "path" => "ebin/Elixir.Fine.beam",
            "sha256" => String.duplicate("b", 64),
            "size" => 1,
            "mode" => 33_188
          },
          %{
            "path" => "ebin/fine.app",
            "sha256" => String.duplicate("c", 64),
            "size" => 1,
            "mode" => 33_188
          }
        ],
        "priv" => [],
        "relocation" => record(),
        "build" => %{
          "elixir" => "1.20.3",
          "otp" => "29",
          "otp_compiler" => "29.0",
          "system_version" => nil,
          "run_id" => "r",
          "image_digest" => "d",
          "deps" => %{},
          "compile_env" => [],
          "package_checksum" => "FOUTER",
          "dep_env" => "prod"
        }
      },
      over
    )
  end

  defp doc(builds), do: %{"format" => 3, "versions" => %{"0.2.0" => %{"builds" => builds}}}

  defp only_relocated(build \\ relocated_build()),
    do: doc([build])

  defp ctx(over \\ %{}) do
    Map.merge(
      %{
        name: "fine",
        version: "0.2.0",
        lock_entry: @fine,
        lock: %{fine: @fine},
        system: {"host", ""},
        elixir: "1.20.3",
        otp: "29",
        otp_full: "29.0",
        dep_env: "prod",
        config: fn _app, _path -> :error end,
        machine_env: fn _ -> nil end,
        elixir_compiler_options: fn -> :undefined end,
        relocate: {:ok, @slots}
      },
      over
    )
    |> Precompiled.Fixture.from_hex()
  end

  test "a relocated build is taken after the other lists missed" do
    assert {:ok, build, "pure_elixir"} = Match.select_reason(only_relocated(), ctx())
    assert build["relocation"] == record()
  end

  test "one with compile_inputs is read too" do
    m =
      doc([
        relocated_build(%{"build" => Map.put(relocated_build()["build"], "compile_inputs", [])})
      ])

    assert {:ok, _, "pure_elixir"} = Match.select_reason(m, ctx())
  end

  test "a regular hit wins" do
    plain = Map.delete(relocated_build(), "relocation")
    m = doc([relocated_build(), plain])
    assert {:ok, ^plain, _} = Match.select_reason(m, ctx())
  end

  test "no slots (a symlinked path, a device, Windows): relocated_paths" do
    assert {:miss, %{code: :relocated_paths}} =
             Match.select_reason(only_relocated(), ctx(%{relocate: nil}))
  end

  test "this project's slots refused: the miss is user_slots/2's own" do
    for code <- [:relocated_paths, :relocated_path_ascii, :relocated_path_spelling] do
      assert {:miss, %{code: ^code}} =
               Match.select_reason(only_relocated(), ctx(%{relocate: {:error, code, ["deps"]}}))
    end
  end

  test "this project's paths outside the envelope of the three roots: relocated_path_envelope" do
    outside = %{@slots | "deps" => "/app/deps"}

    assert {:miss, %{code: :relocated_path_envelope}} =
             Match.select_reason(only_relocated(), ctx(%{relocate: {:ok, outside}}))
  end

  test "OTP before 28 never takes one: relocated_otp" do
    build =
      relocated_build()["build"]
      |> Map.merge(%{"otp" => "27", "otp_compiler" => "27.0"})
      |> then(&Map.put(relocated_build(), "build", &1))

    assert {:miss, %{code: :relocated_otp}} =
             Match.select_reason(only_relocated(build), ctx(%{otp: "27", otp_full: "27.0"}))
  end

  test "a record without the second or third build's roots is refused" do
    for slot <- ["second", "third"] do
      bad = Map.delete(record(), slot)

      assert {:miss, %{code: :relocation_refused}} =
               Match.select_reason(only_relocated(relocated_build(%{"relocation" => bad})), ctx())
    end
  end

  # The client re-review's R1: the client holds the record's roots to the
  # builder's own layout, whatever the portal checked.
  test "a record whose roots are not the builder's is refused" do
    other = Relocate.pinned_record(2)

    for bad <- [
          put_in(record(), ["deps"], "/work/other/deps"),
          put_in(record(), ["second", "deps"], other["second"]["deps"]),
          put_in(record(), ["third"], other["third"]),
          put_in(record(), ["third", "build"], "/Users/Ncc-Relocate 1/b")
        ] do
      assert {:miss, %{code: :relocation_refused, text: text}} =
               Match.select_reason(only_relocated(relocated_build(%{"relocation" => bad})), ctx())

      assert text =~ "the record's roots are not the builder's", inspect(bad)
    end

    assert {:ok, _, _} =
             Match.select_reason(
               only_relocated(relocated_build(%{"relocation" => Map.merge(record(), other)})),
               ctx()
             )
  end

  # The umbrella re-review's Q1: a dependent held only for its dependencies
  # is listed with a `relocation` record that names no file; it is
  # taken as one, its envelope included.
  test "a record with no files to rewrite is taken, inside the envelope only" do
    empty = relocated_build(%{"relocation" => Map.put(record(), "files", [])})
    assert {:ok, ^empty, _} = Match.select_reason(only_relocated(empty), ctx())

    outside = %{@slots | "deps" => "/app/deps"}

    assert {:miss, %{code: :relocated_path_envelope}} =
             Match.select_reason(only_relocated(empty), ctx(%{relocate: {:ok, outside}}))
  end

  # The client re-review's R5: a build slot followed by anything but Mix's
  # layout under a build path.
  test "a record whose build path is followed by another dir is refused" do
    for tail <- [
          "_x/lib/fine/priv",
          "/x/lib/fine/priv",
          "/lib/x/lib/fine/priv",
          "/lib/other/priv"
        ] do
      bad =
        put_in(
          record(),
          ["files", Access.at(0), "occurrences", Access.at(0), "parts"],
          ["", "build", tail]
        )

      assert {:miss, %{code: :relocation_refused, text: text}} =
               Match.select_reason(only_relocated(relocated_build(%{"relocation" => bad})), ctx())

      assert text =~ "a build path followed by"
    end
  end

  # The client re-review's R9: the package's own app dir, with Mix's layout
  # in it, is taken.
  test "a record whose build path is followed by the package's own app dir is taken" do
    ok =
      put_in(
        record(),
        ["files", Access.at(0), "occurrences", Access.at(0), "parts"],
        ["", "build", "/lib/fine/priv/c_include"]
      )

    build = relocated_build(%{"relocation" => ok})
    assert {:ok, ^build, _} = Match.select_reason(only_relocated(build), ctx())
  end

  # The client review's N5: a relocation that is no record makes the entry
  # malformed (Match.kind/1): never read, so never installed as a byte copy.
  test "a relocation that is no object makes the entry malformed, never read" do
    for odd <- [nil, "x", []] do
      bad = relocated_build(%{"relocation" => odd})
      assert {:miss, %{code: :not_built_version}} = Match.select_reason(doc([bad]), ctx())
    end
  end

  test "a record naming a file the entry does not ship is refused" do
    bad = put_in(record(), ["files", Access.at(0), "path"], "ebin/Elixir.Other.beam")

    assert {:miss, %{code: :relocation_refused}} =
             Match.select_reason(only_relocated(relocated_build(%{"relocation" => bad})), ctx())
  end

  test "deterministic mode reads no relocated build" do
    det =
      ctx(%{
        machine_env: fn
          "ERL_COMPILER_OPTIONS" -> "deterministic"
          _ -> nil
        end
      })

    assert {:miss, reason} = Match.select_reason(only_relocated(), det)
    refute reason.code in [:relocated_paths, :relocated_otp, :relocation_refused]

    # Nor one with options (none is written): it has no mode it is read in.
    sibling = put_in(relocated_build(), ["build", "erl_compiler_options"], ["deterministic"])

    for c <- [det, ctx()] do
      assert {:miss, %{code: :not_built_version}} = Match.select_reason(doc([sibling]), c)
    end
  end

  test "files_hash covers the record: another record is another build" do
    plain = Map.delete(relocated_build(), "relocation")
    a = relocated_build()
    b = relocated_build(%{"relocation" => put_in(record(), ["deps"], "/other/deps")})
    assert Match.files_hash(a) != Match.files_hash(plain)
    assert Match.files_hash(a) != Match.files_hash(b)
    assert Match.files_hash(a) == Match.files_hash(relocated_build())
  end
end
