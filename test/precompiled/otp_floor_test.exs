# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.OtpFloorTest do
  # The compiler boundaries (the OTP security release of 2026-12-09): a
  # build stands in only for a compile on the same side of every boundary
  # of its major, both ways.
  use ExUnit.Case, async: true

  alias Precompiled.{OtpFloor, Reason}

  @floors OtpFloor.builtin()

  # Per major: a release below the boundary, the boundary, one above; and
  # the compiler application's version below, at and above it.
  @majors [
    {"27", {"27.3.4.20", "27.3.4.21", "27.3.4.22"}, {"8.6.1.8", "8.6.1.9", "8.6.1.10"}},
    {"28", {"28.5.0.2", "28.5.0.10", "28.5.0.11"}, {"9.0.6.4", "9.0.6.5", "9.0.6.6"}},
    {"29", {"29.1.3", "29.2", "29.2.1"}, {"10.0.8", "10.0.9", "10.0.10"}}
  ]

  defp otp(v), do: %{otp: v, compiler: nil}

  test "the shipped boundaries" do
    assert @floors == %{
             "27" => [%{otp: "27.3.4.21", compiler: "8.6.1.9"}],
             "28" => [%{otp: "28.5.0.10", compiler: "9.0.6.5"}],
             "29" => [%{otp: "29.2", compiler: "10.0.9"}]
           }
  end

  describe "check/4" do
    test "a build passes only on the same side as the user, both ways" do
      for {major, {below, at, above}, _} <- @majors,
          {built, b} <- [{below, :before}, {at, :with}, {above, :with}],
          {running, u} <- [{below, :before}, {at, :with}, {above, :with}] do
        result = OtpFloor.check(built, otp(running), major, @floors)
        label = "built #{built}, running #{running}"

        if b == u do
          assert result == :ok, label
        else
          assert {:miss, %Reason{code: :toolchain_otp_compiler}} = result, label
        end
      end
    end

    test "the user's side is read from the compiler application where known" do
      for {major, {below, at, _}, {c_below, c_at, c_above}} <- @majors do
        # The release says before, the compiler says with: the compiler
        # decides (a patched install).
        assert {:miss, _} = OtpFloor.check(below, %{otp: below, compiler: c_at}, major, @floors)
        assert :ok = OtpFloor.check(at, %{otp: below, compiler: c_at}, major, @floors)
        assert :ok = OtpFloor.check(at, %{otp: nil, compiler: c_above}, major, @floors)
        assert :ok = OtpFloor.check(below, %{otp: at, compiler: c_below}, major, @floors)
      end
    end

    test "the lines name both sides" do
      assert {:miss, %Reason{text: text}} =
               OtpFloor.check("28.5.0.2", otp("28.5.0.10"), "28", @floors)

      assert text ==
               "built on OTP 28.5.0.2, before the compiler fix in 28.5.0.10; running 28.5.0.10, with it"

      assert {:miss, %Reason{text: text, args: args}} =
               OtpFloor.check("29.2", otp("29.1.3"), "29", @floors)

      assert text == "built on OTP 29.2, with the compiler fix in 29.2; running 29.1.3, before it"
      assert args == ["29.2", "with", "29.2", "29.1.3", "before"]

      # An unknown side reads as words on the line; the report's args keep
      # "?", a name-or-version token.
      assert {:miss, %Reason{text: text, args: args}} =
               OtpFloor.check(nil, %{otp: nil, compiler: "10.0.9"}, "29", @floors)

      assert text ==
               "built on OTP ?, not known whether with or before the compiler fix in 29.2; running compiler-10.0.9, with it"

      assert args == ["?", "?", "29.2", "compiler-10.0.9", "with"]
    end

    test "versions compare part by part, padded with zeros" do
      assert :ok = OtpFloor.check("29.2.0", otp("29.2"), "29", @floors)
      assert :ok = OtpFloor.check("29.2", otp("29.2.0.0"), "29", @floors)
      assert {:miss, _} = OtpFloor.check("29.1.9", otp("29.2.0"), "29", @floors)
      # 28.5.0.9 is older than 28.5.0.10 (integers, not strings).
      assert {:miss, _} = OtpFloor.check("28.5.0.9", otp("28.5.0.10"), "28", @floors)
      assert {:miss, _} = OtpFloor.check("28.5.0.10", otp("28.5.0.9"), "28", @floors)
      assert :ok = OtpFloor.check("28.5.0.9", otp("28.5.0.3"), "28", @floors)
    end

    test "an unknown side is on neither: a build without a record, or an unknown user, misses" do
      for {major, {below, at, _}, _} <- @majors,
          unknown <- [nil, "garbage", "29.2-rc1", " 29.2"] do
        for running <- [below, at] do
          assert {:miss, %Reason{args: ["?" | _]}} =
                   OtpFloor.check(unknown, otp(running), major, @floors)
        end

        for built <- [below, at] do
          assert {:miss, _} =
                   OtpFloor.check(built, %{otp: unknown, compiler: nil}, major, @floors)

          assert {:miss, _} = OtpFloor.check(built, %{}, major, @floors)
        end
      end
    end

    test "a release of another major is unknown" do
      assert {:miss, _} = OtpFloor.check("29.1.3", otp("28.0"), "29", @floors)
      assert {:miss, _} = OtpFloor.check("30.0", otp("29.2"), "29", @floors)
    end

    test "a major without a boundary is not checked" do
      assert :ok = OtpFloor.check("26.2.5", otp("26.2.5.9"), "26", @floors)
      assert :ok = OtpFloor.check(nil, %{otp: nil, compiler: nil}, "30", @floors)
    end
  end

  describe "floors/1: the batch's signed otp_compiler_floors" do
    test "none, or not a map, is the shipped table" do
      assert OtpFloor.floors(nil) == @floors
      assert OtpFloor.floors(["28", "28.5.0.12"]) == @floors
      assert OtpFloor.floors("28.5.0.12") == @floors
    end

    test "adds a boundary above the shipped one, which stays" do
      assert OtpFloor.floors(%{"28" => "28.5.0.12"})["28"] == [
               %{otp: "28.5.0.10", compiler: "9.0.6.5"},
               %{otp: "28.5.0.12", compiler: nil}
             ]
    end

    test "never one at or below a boundary the major has" do
      for lower <- [
            %{"28" => "28.5.0.9"},
            %{"29" => "29.1.3"},
            %{"27" => "27.3"},
            %{"29" => "29.2.0"}
          ] do
        assert OtpFloor.floors(lower) == @floors, inspect(lower)
      end
    end

    test "adds a boundary for a major the client ships none for" do
      assert OtpFloor.floors(%{"30" => "30.1"})["30"] == [%{otp: "30.1", compiler: nil}]
    end

    test "ignores malformed entries and keeps the well-formed ones" do
      batch = %{
        "28" => "28.5.0.12",
        "29" => 29.3,
        "27" => "27.x",
        "26x" => "26.3",
        "029" => "029.1",
        "31" => "30.9",
        "32" => "",
        "33" => "33..1",
        "34" => String.duplicate("34.", 40) <> "1",
        "35" => ["35.x"],
        30 => "30.2"
      }

      assert OtpFloor.floors(batch) ==
               Map.update!(@floors, "28", &(&1 ++ [%{otp: "28.5.0.12", compiler: nil}]))
    end

    # The review's F1: a raised boundary used to replace the shipped one, so
    # a user between the two read as below and took pre-fix builds again.
    test "a raised boundary never reopens the shipped one" do
      floors = OtpFloor.floors(%{"29" => "29.3"})

      for built <- ["29.1", "29.1.3", nil] do
        assert {:miss, %Reason{args: [_, _, "29.2", "29.2.5", "with"]}} =
                 OtpFloor.check(built, otp("29.2.5"), "29", floors)
      end

      assert {:miss, _} =
               OtpFloor.check(
                 "28.3",
                 otp("28.5.0.10"),
                 "28",
                 OtpFloor.floors(%{"28" => "28.9999"})
               )

      assert {:miss, _} =
               OtpFloor.check(
                 nil,
                 otp("29.2"),
                 "29",
                 OtpFloor.floors(%{"29" => "29.9999.999999"})
               )

      # Between the two boundaries: a build between them, only.
      assert :ok = OtpFloor.check("29.2.1", otp("29.2.5"), "29", floors)
      # Past both: a build past both.
      assert {:miss, %Reason{args: ["29.2.1", "before", "29.3", "29.3", "with"]}} =
               OtpFloor.check("29.2.1", otp("29.3"), "29", floors)

      assert :ok = OtpFloor.check("29.3", otp("29.3.1"), "29", floors)
      # Before both: a build before both.
      assert :ok = OtpFloor.check("29.1.3", otp("29.1"), "29", floors)
      assert {:miss, _} = OtpFloor.check("29.2.1", otp("29.1"), "29", floors)
    end

    test "a batch boundary reads the user's release, not the compiler" do
      floors = OtpFloor.floors(%{"29" => "29.3"})
      assert {:miss, _} = OtpFloor.check("29.3", %{otp: nil, compiler: "10.0.12"}, "29", floors)
      assert :ok = OtpFloor.check("29.3", %{otp: "29.3", compiler: "10.0.12"}, "29", floors)
    end
  end

  describe "built/1: the release that compiled a build" do
    test "otp_compiler, where recorded" do
      assert OtpFloor.built(%{"target" => "pure_elixir", "build" => %{"otp_compiler" => "29.2"}}) ==
               "29.2"
    end

    test "a host-native build's otp_full, its builder's own release" do
      assert OtpFloor.built(%{"target" => "host_native", "build" => %{"otp_full" => "29.2"}}) ==
               "29.2"
    end

    # A system build's otp_full is the Nerves system's release, not the
    # release whose compiler built its beams.
    test "never a system build's otp_full" do
      assert OtpFloor.built(%{
               "target" => "nerves_system_rpi4",
               "build" => %{"otp_full" => "29.2"}
             }) == nil

      assert OtpFloor.built(%{"target" => "pure_elixir", "build" => %{}}) == nil
      assert OtpFloor.built(%{"target" => "pure_elixir"}) == nil
    end
  end

  test "the reason code is the last of the shared table" do
    assert List.last(Reason.codes()) == :toolchain_otp_compiler
  end

  # The review's F3 and F9: the VM-reading boundary itself, with fixed
  # file contents in place of this VM's.
  describe "running_otp/1 and running_compiler/1" do
    test "reads releases/<major>/OTP_VERSION of this VM" do
      major = System.otp_release()

      read = fn path ->
        assert path ==
                 Path.join([to_string(:code.root_dir()), "releases", major, "OTP_VERSION"])

        {:ok, "29.2\n"}
      end

      assert OtpFloor.running_otp(read) == "29.2"
      assert OtpFloor.running_otp(fn _ -> {:ok, "28.5.0.10\n\n"} end) == "28.5.0.10"
    end

    test "a patched release (**) is unknown, as is one that cannot be read or parsed" do
      assert OtpFloor.running_otp(fn _ -> {:ok, "29.1**\n"} end) == nil
      assert OtpFloor.running_otp(fn _ -> {:ok, "29.1.3 **\n"} end) == nil
      assert OtpFloor.running_otp(fn _ -> {:error, :enoent} end) == nil
      assert OtpFloor.running_otp(fn _ -> {:ok, "garbage\n"} end) == nil
      assert OtpFloor.running_otp(fn _ -> {:ok, ""} end) == nil
    end

    test "a patched install is judged by its compiler application" do
      running = %{
        otp: OtpFloor.running_otp(fn _ -> {:ok, "29.1**\n"} end),
        compiler: OtpFloor.running_compiler(fn -> ~c"10.0.9" end)
      }

      assert {:miss, _} = OtpFloor.check("29.1", running, "29", @floors)
      assert :ok = OtpFloor.check("29.2", running, "29", @floors)
    end

    test "the compiler application's version" do
      assert OtpFloor.running_compiler(fn -> ~c"10.0.9" end) == "10.0.9"
      assert OtpFloor.running_compiler(fn -> "9.0.6.5" end) == "9.0.6.5"
      assert OtpFloor.running_compiler(fn -> nil end) == nil
      assert OtpFloor.running_compiler(fn -> ~c"x" end) == nil
    end

    test "on this VM" do
      %{otp: otp, compiler: compiler} = OtpFloor.running()
      assert String.starts_with?(otp, System.otp_release() <> ".")
      assert compiler == to_string(Application.spec(:compiler, :vsn))
    end
  end

  # Fix round 2. Every release of OTP 27, 28 and 29 and its compiler
  # application's version, from erlang/otp's otp_versions.table (fetched
  # 2026-12-10, its top line OTP-29.2). The three fixed releases, and only
  # they, ship the fix.
  @releases [
    {"29.2", "10.0.9"},
    {"29.1.3", "10.0.8"},
    {"29.1.2", "10.0.7"},
    {"29.1.1", "10.0.6"},
    {"29.1", "10.0.5"},
    {"29.0.6", "10.0.4"},
    {"29.0.5", "10.0.3"},
    {"29.0.4", "10.0.3"},
    {"29.0.3", "10.0.2"},
    {"29.0.2", "10.0.1"},
    {"29.0.1", "10.0.1"},
    {"29.0", "10.0"},
    {"28.5.0.10", "9.0.6.5"},
    {"28.5.0.9", "9.0.6.4"},
    {"28.5.0.8", "9.0.6.4"},
    {"28.5.0.7", "9.0.6.3"},
    {"28.5.0.6", "9.0.6.2"},
    {"28.5.0.5", "9.0.6.1"},
    {"28.5.0.4", "9.0.6.1"},
    {"28.5.0.3", "9.0.6.1"},
    {"28.5.0.2", "9.0.6.1"},
    {"28.5.0.1", "9.0.6.1"},
    {"28.5", "9.0.6"},
    {"28.4.3", "9.0.6"},
    {"28.4.2", "9.0.6"},
    {"28.4.1", "9.0.5"},
    {"28.4", "9.0.5"},
    {"28.3.3", "9.0.4"},
    {"28.3.2", "9.0.4"},
    {"28.3.1", "9.0.4"},
    {"28.3", "9.0.4"},
    {"28.2", "9.0.3"},
    {"28.1.1", "9.0.2"},
    {"28.1", "9.0.2"},
    {"28.0.4", "9.0.1"},
    {"28.0.3", "9.0.1"},
    {"28.0.2", "9.0.1"},
    {"28.0.1", "9.0"},
    {"28.0", "9.0"},
    {"27.3.4.21", "8.6.1.9"},
    {"27.3.4.20", "8.6.1.8"},
    {"27.3.4.19", "8.6.1.8"},
    {"27.3.4.18", "8.6.1.7"},
    {"27.3.4.17", "8.6.1.6"},
    {"27.3.4.16", "8.6.1.5"},
    {"27.3.4.15", "8.6.1.5"},
    {"27.3.4.14", "8.6.1.5"},
    {"27.3.4.13", "8.6.1.5"},
    {"27.3.4.12", "8.6.1.5"},
    {"27.3.4.11", "8.6.1.4"},
    {"27.3.4.10", "8.6.1.4"},
    {"27.3.4.9", "8.6.1.3"},
    {"27.3.4.8", "8.6.1.3"},
    {"27.3.4.7", "8.6.1.3"},
    {"27.3.4.6", "8.6.1.2"},
    {"27.3.4.5", "8.6.1.2"},
    {"27.3.4.4", "8.6.1.2"},
    {"27.3.4.3", "8.6.1.2"},
    {"27.3.4.2", "8.6.1.1"},
    {"27.3.4.1", "8.6.1"},
    {"27.3.4", "8.6.1"},
    {"27.3.3", "8.6.1"},
    {"27.3.2", "8.6.1"},
    {"27.3.1", "8.6"},
    {"27.3", "8.6"},
    {"27.2.4", "8.5.5"},
    {"27.2.3", "8.5.5"},
    {"27.2.2", "8.5.5"},
    {"27.2.1", "8.5.4"},
    {"27.2", "8.5.4"},
    {"27.1.3", "8.5.3"},
    {"27.1.2", "8.5.2"},
    {"27.1.1", "8.5.2"},
    {"27.1", "8.5.2"},
    {"27.0.1", "8.5.1"},
    {"27.0", "8.5"}
  ]

  @fixed %{"29.2" => "10.0.9", "28.5.0.10" => "9.0.6.5", "27.3.4.21" => "8.6.1.9"}

  describe "the side of every published release (otp_versions.table)" do
    test "the shipped compiler versions are those the fixed releases ship" do
      for {major, [%{otp: otp, compiler: compiler}]} <- @floors do
        assert List.keyfind(@releases, otp, 0) == {otp, compiler}, major
        assert @fixed[otp] == compiler
      end
    end

    test "only the fixed releases are with the fix, by release and by compiler" do
      for {release, compiler} <- @releases do
        [major | _] = String.split(release, ".")
        fixed? = Map.has_key?(@fixed, release)

        for running <- [otp(release), %{otp: nil, compiler: compiler}] do
          # A build from that same release passes; one from the other side
          # misses.
          assert :ok = OtpFloor.check(release, running, major, @floors),
                 "#{release} #{inspect(running)}"

          other = if fixed?, do: "#{major}.0", else: hd(@floors[major]).otp

          assert {:miss, _} = OtpFloor.check(other, running, major, @floors),
                 "#{release} #{inspect(running)}"
        end
      end
    end
  end

  # OTP's version tree, not number order (the review's R2): a release on
  # another branch than the fix's is unknown, never with it.
  describe "relation/2 (OTP's versions:compare/2)" do
    test "the examples of OTP's Versions guide, against 35.3.0.2.2" do
      for {v, expected} <- [
            {"35.2.7", :ancestor},
            {"35.3", :ancestor},
            {"35.3.1", :undefined},
            {"35.3.0.1", :ancestor},
            {"35.3.0.2", :ancestor},
            {"35.3.0.3", :undefined},
            {"35.3.0.4", :undefined},
            {"35.3.0.2.1", :ancestor},
            {"35.3.0.2.2", :same},
            {"35.3.0.2.3", :descendant},
            {"35.3.0.2.4", :descendant},
            {"35.3.0.2.3.1", :descendant}
          ] do
        assert OtpFloor.relation(v, "35.3.0.2.2") == expected, v
      end
    end

    test "omitted zeros of a normal version" do
      assert OtpFloor.relation("29.2", "29.2.0") == :same
      assert OtpFloor.relation("28.5", "28.5.0.10") == :ancestor
      assert OtpFloor.relation("29.10", "29.2") == :descendant
      assert OtpFloor.relation("28.5.0.9", "28.5.0.10") == :ancestor
    end

    test "a later release on another branch is unknown, both as release and as compiler" do
      for {release, major} <- [{"28.5.1", "28"}, {"28.6", "28"}, {"27.3.5", "27"}, {"27.4", "27"}] do
        assert {:miss, %Reason{args: [_, _, _, _, "?"]}} =
                 OtpFloor.check(hd(@floors[major]).otp, otp(release), major, @floors),
               release

        assert {:miss, %Reason{args: [_, "?" | _]}} =
                 OtpFloor.check(release, otp(hd(@floors[major]).otp), major, @floors)
      end

      for {compiler, major} <- [{"9.0.7", "28"}, {"9.1", "28"}, {"8.6.2", "27"}, {"8.7", "27"}] do
        assert {:miss, %Reason{args: [_, _, _, _, "?"]}} =
                 OtpFloor.check(
                   hd(@floors[major]).otp,
                   %{otp: nil, compiler: compiler},
                   major,
                   @floors
                 ),
               compiler
      end
    end

    test "a later release on the fix's own line is with it" do
      for {release, major} <- [
            {"29.2.1", "29"},
            {"29.3", "29"},
            {"29.2.0.1", "29"},
            {"28.5.0.11", "28"},
            {"28.5.0.10.1", "28"},
            {"27.3.4.22", "27"}
          ] do
        assert :ok = OtpFloor.check(release, otp(release), major, @floors), release
        assert {:miss, _} = OtpFloor.check(release, otp("#{major}.0"), major, @floors)
      end

      for {compiler, major} <- [
            {"10.0.10", "29"},
            {"10.1", "29"},
            {"9.0.6.6", "28"},
            {"8.6.1.10", "27"}
          ] do
        assert :ok =
                 OtpFloor.check(
                   hd(@floors[major]).otp,
                   %{otp: nil, compiler: compiler},
                   major,
                   @floors
                 ),
               compiler
      end
    end
  end

  # The review's R3: a batch boundary may name its compiler, so a machine
  # whose release is unknown (a device, a patched install) can place
  # itself.
  describe "batch boundaries with a compiler" do
    test "an entry {otp, compiler} is judged by the compiler where known" do
      floors = OtpFloor.floors(%{"29" => %{"otp" => "29.3", "compiler" => "10.1"}})
      assert List.last(floors["29"]) == %{otp: "29.3", compiler: "10.1"}

      assert :ok = OtpFloor.check("29.3", %{otp: nil, compiler: "10.1.2"}, "29", floors)

      assert {:miss, %Reason{args: ["29.2.1", "before", "29.3", "compiler-10.1", "with"]}} =
               OtpFloor.check("29.2.1", %{otp: nil, compiler: "10.1"}, "29", floors)
    end

    test "an entry without a compiler decides by the release only" do
      floors = OtpFloor.floors(%{"29" => "29.3"})
      assert OtpFloor.floors(%{"29" => %{"otp" => "29.3", "compiler" => :null}}) == floors

      assert {:miss, %Reason{args: [_, _, "29.3", "?", "?"]}} =
               OtpFloor.check("29.3", %{otp: nil, compiler: "10.1.2"}, "29", floors)

      assert :ok = OtpFloor.check("29.3", %{otp: "29.3", compiler: "10.1.2"}, "29", floors)
    end

    test "a list of entries, and one on another branch, are added; an ancestor is not" do
      floors =
        OtpFloor.floors(%{
          "28" => [
            %{"otp" => "28.5.0.12", "compiler" => "9.0.6.7"},
            "28.6",
            "28.5.0.3",
            %{"otp" => "28.7", "compiler" => "x"},
            %{"compiler" => "9.1"}
          ]
        })

      assert floors["28"] == [
               %{otp: "28.5.0.10", compiler: "9.0.6.5"},
               %{otp: "28.5.0.12", compiler: "9.0.6.7"},
               %{otp: "28.6", compiler: nil}
             ]
    end

    test "to_json/1 round-trips through floors/1" do
      floors =
        OtpFloor.floors(%{"29" => %{"otp" => "29.3", "compiler" => "10.1"}, "28" => "28.6"})

      json =
        floors |> OtpFloor.to_json() |> :json.encode() |> IO.iodata_to_binary() |> :json.decode()

      assert OtpFloor.floors(json) == floors
    end
  end

  # The review's R4 and R5.
  describe "what decided the user's side" do
    test "the line names the compiler where it decided" do
      assert {:miss, %Reason{text: text}} =
               OtpFloor.check("29.1.3", %{otp: "29.0.1", compiler: "10.0.9"}, "29", @floors)

      assert text ==
               "built on OTP 29.1.3, before the compiler fix in 29.2; running compiler-10.0.9, with it"
    end

    test "a compiler of another series is unknown, never the release" do
      for compiler <- ["11.0", "9.0.6.5"], built <- ["29.1", "29.2"] do
        assert {:miss, %Reason{args: [_, _, _, "compiler-" <> _, "?"]}} =
                 OtpFloor.check(built, %{otp: "29.1", compiler: compiler}, "29", @floors)
      end
    end
  end
end
