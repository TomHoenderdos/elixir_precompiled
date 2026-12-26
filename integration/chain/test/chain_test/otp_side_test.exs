# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.OtpSideTest do
  use ExUnit.Case, async: true

  alias ChainTest.OtpSide

  test "relation/2 follows OTP's version tree" do
    assert OtpSide.relation("29.1.2", "29.2") == :ancestor
    assert OtpSide.relation("29.2", "29.2") == :same
    assert OtpSide.relation("29.2.1", "29.2") == :descendant
    assert OtpSide.relation("28.5.1", "28.5.0.10") == :undefined
    assert OtpSide.relation("28.5.0.9", "28.5.0.10") == :ancestor
    assert OtpSide.relation("10.0.3", "10.0.9") == :ancestor
    assert OtpSide.relation("x", "29.2") == :undefined
  end

  test "same_side?/3 compares the build's release with the running compiler" do
    before = %{compiler: "10.0.3", otp_full: "29.0.5"}
    fixed = %{compiler: "10.0.9", otp_full: "29.2"}

    assert OtpSide.same_side?("29.1.3", before, "29")
    refute OtpSide.same_side?("29.2", before, "29")
    assert OtpSide.same_side?("29.2", fixed, "29")
    refute OtpSide.same_side?("29.1.3", fixed, "29")
    refute OtpSide.same_side?(nil, before, "29")
    refute OtpSide.same_side?("28.5.0.10", fixed, "29")
  end

  test "same_side?/3 reads the full release when the compiler is unknown" do
    assert OtpSide.same_side?("29.1.3", %{compiler: nil, otp_full: "29.0.5"}, "29")
    refute OtpSide.same_side?("29.1.3", %{compiler: nil, otp_full: nil}, "29")
  end

  test "a major without a boundary takes every build" do
    assert OtpSide.same_side?(nil, %{compiler: nil, otp_full: nil}, "30")
  end
end
