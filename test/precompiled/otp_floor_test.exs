# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.OtpFloorTest do
  # The compiler floor (the OTP security release of 2026-12-09): a build
  # compiled before the fix in its OTP major is not what a compile on a
  # fixed release produces, so it never stands in there.
  use ExUnit.Case, async: true

  alias Precompiled.{OtpFloor, Reason}

  @floors OtpFloor.builtin()

  # Per major: a release below the floor, the floor itself, one above.
  @majors [
    {"27", "27.3.4.20", "27.3.4.21", "27.3.4.22"},
    {"28", "28.5.0.2", "28.5.0.10", "28.5.0.11"},
    {"29", "29.1.3", "29.2", "29.2.1"}
  ]

  test "the shipped floors" do
    assert @floors == %{"27" => "27.3.4.21", "28" => "28.5.0.10", "29" => "29.2"}
  end

  describe "check/4" do
    test "a build below the floor misses only for a user at or above it" do
      for {major, below, at, above} <- @majors,
          {built, built_side} <- [{below, :below}, {at, :at}, {above, :above}],
          {running, user_side} <- [{below, :below}, {at, :at}, {above, :above}] do
        result = OtpFloor.check(built, running, major, @floors)
        label = "built #{built}, running #{running}"

        if built_side == :below and user_side != :below do
          floor = @floors[major]

          assert {:miss, %Reason{code: :toolchain_otp_compiler, args: [^built, ^floor, ^running]}} =
                   result,
                 label
        else
          assert result == :ok, label
        end
      end
    end

    test "the line names the build, the fix and the running release" do
      assert {:miss, %Reason{text: text}} =
               OtpFloor.check("28.5.0.2", "28.5.0.10", "28", @floors)

      assert text ==
               "built on OTP 28.5.0.2, before the compiler fix in 28.5.0.10; running 28.5.0.10"
    end

    test "versions compare part by part, padded with zeros" do
      assert :ok = OtpFloor.check("29.2.0", "29.2", "29", @floors)
      assert :ok = OtpFloor.check("29.2", "29.2.0.0", "29", @floors)
      assert {:miss, _} = OtpFloor.check("29.1.9", "29.2.0", "29", @floors)
      # 28.5.0.9 is older than 28.5.0.10 (integers, not strings).
      assert {:miss, _} = OtpFloor.check("28.5.0.9", "28.5.0.10", "28", @floors)
      assert :ok = OtpFloor.check("28.5.0.10", "28.5.0.9", "28", @floors)
    end

    test "a build that records no compiler release misses for a user at or above the floor" do
      for {major, below, at, above} <- @majors do
        assert {:miss, %Reason{args: ["?", _, ^at]}} = OtpFloor.check(nil, at, major, @floors)
        assert {:miss, _} = OtpFloor.check(nil, above, major, @floors)
        assert {:miss, _} = OtpFloor.check("not.a.version", at, major, @floors)
        assert :ok = OtpFloor.check(nil, below, major, @floors)
      end
    end

    test "a user whose release is unknown takes only builds at or above the floor" do
      for {major, below, at, above} <- @majors, running <- [nil, "garbage"] do
        assert {:miss, %Reason{args: [^below, _, "?"]}} =
                 OtpFloor.check(below, running, major, @floors)

        assert {:miss, _} = OtpFloor.check(nil, running, major, @floors)
        assert :ok = OtpFloor.check(at, running, major, @floors)
        assert :ok = OtpFloor.check(above, running, major, @floors)
      end
    end

    test "a running release of another major than the user's is not read as below the floor" do
      assert {:miss, _} = OtpFloor.check("29.1.3", "28.0", "29", @floors)
    end

    test "a build of another major never counts as at the floor" do
      assert {:miss, _} = OtpFloor.check("30.0", "29.2", "29", @floors)
    end

    test "a major without a floor is not checked" do
      assert :ok = OtpFloor.check("26.2.5", "26.2.5.9", "26", @floors)
      assert :ok = OtpFloor.check(nil, nil, "30", @floors)
    end

    # The major alone is read as its first release (a seam for tests that
    # name only the major): below every floor.
    test "a bare major as the running release is below the floor" do
      assert :ok = OtpFloor.check(nil, "29", "29", @floors)
    end
  end

  describe "floors/1: the batch's signed otp_compiler_floors" do
    test "none, or not a map, is the shipped table" do
      assert OtpFloor.floors(nil) == @floors
      assert OtpFloor.floors(["28", "28.5.0.12"]) == @floors
      assert OtpFloor.floors("28.5.0.12") == @floors
    end

    test "raises a floor" do
      assert OtpFloor.floors(%{"28" => "28.5.0.12"}) == %{@floors | "28" => "28.5.0.12"}
      assert OtpFloor.floors(%{"29" => "29.2.1"})["29"] == "29.2.1"
    end

    test "never lowers one" do
      assert OtpFloor.floors(%{"28" => "28.5.0.9", "29" => "29.1.3", "27" => "27.3"}) == @floors
      # Equal under padding: the shipped spelling is kept.
      assert OtpFloor.floors(%{"29" => "29.2.0"})["29"] == "29.2"
    end

    test "adds a floor for a major the client ships none for" do
      assert OtpFloor.floors(%{"30" => "30.1"})["30"] == "30.1"
    end

    test "ignores malformed entries and keeps the well-formed ones" do
      batch = %{
        "28" => "28.5.0.12",
        "29" => 29.3,
        "27" => "27.x",
        "26x" => "26.3",
        "31" => "30.9",
        "32" => "",
        "33" => "33..1",
        "34" => String.duplicate("34.", 40) <> "1",
        "35" => ["35.1"],
        30 => "30.2"
      }

      assert OtpFloor.floors(batch) == %{@floors | "28" => "28.5.0.12"}
    end

    test "a raised floor is the one check/4 applies" do
      floors = OtpFloor.floors(%{"28" => "28.5.0.12"})

      assert {:miss, %Reason{args: ["28.5.0.10", "28.5.0.12", "28.5.0.12"]}} =
               OtpFloor.check("28.5.0.10", "28.5.0.12", "28", floors)

      assert :ok = OtpFloor.check("28.5.0.10", "28.5.0.11", "28", floors)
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

  test "running/0 reads this VM's release" do
    running = OtpFloor.running()
    assert is_binary(running)
    assert String.starts_with?(running, System.otp_release() <> ".")
  end
end
