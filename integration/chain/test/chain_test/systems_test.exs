# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.SystemsTest do
  use ExUnit.Case, async: true

  alias ChainTest.Systems

  @t "nerves_system_rpi4"
  @tc %{"package" => "nerves_toolchain_aarch64_nerves_linux_gnu", "version" => "15.3.1"}
  @table %{
    @t => %{
      "2.2.1" => %{
        "otp" => "29.1.2",
        "toolchain" => %{"package" => @tc["package"], "series" => "15.3"},
        "libs" => %{"libc.so.6" => ["GLIBC_2.17", "GLIBC_2.34"]}
      }
    }
  }

  defp build(fields) do
    b =
      Map.merge(
        %{
          "native" => true,
          "portable" => true,
          "toolchain" => @tc,
          "otp_full" => "29.1.2",
          "elf" => %{"needs" => %{"libc.so.6" => ["GLIBC_2.17"]}}
        },
        fields
      )

    %{"target" => @t, "build" => b}
  end

  test "a build without native code stands in for another release" do
    assert Systems.cross_release?(build(%{"native" => false}), @t, "2.2.1", nil)
  end

  test "a portable native build stands in when the release provides what it needs" do
    assert Systems.cross_release?(build(%{}), @t, "2.2.1", @table)
    assert Systems.cross_release?(build(%{"otp_full" => "29.1.1"}), @t, "2.2.1", @table)
  end

  test "a native build stands in for nothing else" do
    refute Systems.cross_release?(build(%{"portable" => nil}), @t, "2.2.1", @table)
    refute Systems.cross_release?(build(%{}), @t, "2.2.1", nil)
    refute Systems.cross_release?(build(%{}), @t, "2.2.0", @table)
    refute Systems.cross_release?(build(%{"otp_full" => "29.1.3"}), @t, "2.2.1", @table)

    refute Systems.cross_release?(
             build(%{"toolchain" => %{@tc | "version" => "14.2.0"}}),
             @t,
             "2.2.1",
             @table
           )

    refute Systems.cross_release?(build(%{"elf" => nil}), @t, "2.2.1", @table)

    refute Systems.cross_release?(
             build(%{"elf" => %{"needs" => %{"libc.so.6" => ["GLIBC_2.38"]}}}),
             @t,
             "2.2.1",
             @table
           )

    refute Systems.cross_release?(
             build(%{"elf" => %{"needs" => %{"libssl.so.3" => []}}}),
             @t,
             "2.2.1",
             @table
           )
  end

  test "decode/2 keeps only bytes that hash to the name and have the shape" do
    bytes = JSON.encode!(%{"format" => 1, "systems" => @table})
    sha = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    assert Systems.decode(bytes, sha) == @table
    assert Systems.decode(bytes, String.duplicate("0", 64)) == nil
    other = ~s({"format":2,"systems":{}})
    assert Systems.decode(other, Base.encode16(:crypto.hash(:sha256, other), case: :lower)) == nil
  end
end
