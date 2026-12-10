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
    {"28", {"28.5.0.2", "28.5.0.10", "28.5.0.11"}, {"9.0.6.4", "9.0.6.5", "9.0.7"}},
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

    test "a compiler of another series is not read; the release decides" do
      assert :ok = OtpFloor.check("29.2", %{otp: "29.2", compiler: "9.0.6.5"}, "29", @floors)
      assert {:miss, _} = OtpFloor.check("29.2", %{otp: nil, compiler: "9.9"}, "29", @floors)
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

      assert {:miss, %Reason{text: text}} =
               OtpFloor.check(nil, %{otp: nil, compiler: "10.0.9"}, "29", @floors)

      assert text ==
               "built on OTP ?, ? the compiler fix in 29.2; running compiler-10.0.9, with it"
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
        "35" => ["35.1"],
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
end
