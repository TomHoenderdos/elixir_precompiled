# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.FileUtilTest do
  use ExUnit.Case, async: true
  alias Precompiled.FileUtil
  @moduletag :tmp_dir

  test "write_atomic writes through a unique temp file", %{tmp_dir: dir} do
    path = Path.join([dir, "sub", "state"])
    assert FileUtil.write_atomic(path, "7") == :ok
    assert File.read!(path) == "7"
    assert Path.wildcard(path <> ".tmp-*") == []
  end

  test "concurrent writers to one path never fail each other", %{tmp_dir: dir} do
    path = Path.join(dir, "state")

    results =
      1..50
      |> Task.async_stream(&FileUtil.write_atomic(path, Integer.to_string(&1)),
        max_concurrency: 50
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.all?(results, &(&1 == :ok))
    assert {n, ""} = Integer.parse(File.read!(path))
    assert n in 1..50
  end

  test "write_atomic reports an unwritable dir instead of raising", %{tmp_dir: dir} do
    blocker = Path.join(dir, "file")
    File.write!(blocker, "")
    assert {:error, _} = FileUtil.write_atomic(Path.join(blocker, "state"), "1")
  end

  test "writable_dir? creates the dir and leaves no probe behind", %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    assert FileUtil.writable_dir?(home)
    assert File.ls!(home) == []
    blocker = Path.join(dir, "file")
    File.write!(blocker, "")
    refute FileUtil.writable_dir?(Path.join(blocker, "home"))
  end

  describe "read_regular/3" do
    test "reads the file the lstat saw, at most max bytes", %{tmp_dir: dir} do
      path = Path.join(dir, "doc")
      File.write!(path, "abcd")
      stat = File.lstat!(path, time: :posix)
      assert {:ok, "abcd", mtime} = FileUtil.read_regular(path, stat, 4)
      assert mtime == stat.mtime
      assert FileUtil.read_regular(path, stat, 3) == :absent
    end

    test "a file that grew past max after the lstat is not read whole", %{tmp_dir: dir} do
      path = Path.join(dir, "doc")
      File.write!(path, "ab")
      stat = File.lstat!(path, time: :posix)
      File.write!(path, :binary.copy("x", 1000), [:append])
      assert FileUtil.read_regular(path, stat, 10) == :absent
    end

    test "a link or another file swapped in after the lstat is refused, never read", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "doc")
      File.write!(path, "signed")
      stat = File.lstat!(path, time: :posix)
      # Keep the original inode allocated: on Linux a file created after the
      # original is removed may otherwise get its inode number back, and the
      # inode check cannot tell the two apart (the caller's sha256 check can).
      File.ln!(path, Path.join(dir, "keep"))
      big = Path.join(dir, "big")
      File.write!(big, :binary.copy("x", 1000))
      File.rm!(path)
      File.ln_s!(big, path)
      assert {:fail, _} = FileUtil.read_regular(path, stat, 2000)

      File.rm!(path)
      File.write!(path, "other")
      assert {:fail, _} = FileUtil.read_regular(path, stat, 2000)
    end

    test "a file that is gone is absent", %{tmp_dir: dir} do
      path = Path.join(dir, "doc")
      File.write!(path, "x")
      stat = File.lstat!(path, time: :posix)
      File.rm!(path)
      assert FileUtil.read_regular(path, stat, 10) == :absent
    end
  end

  test "mark_used sets the times of an existing file and never creates one", %{tmp_dir: dir} do
    path = Path.join(dir, "entry")
    assert FileUtil.mark_used(path) == :ok
    refute File.exists?(path)
    File.write!(path, "x")
    File.touch!(path, 1)
    assert FileUtil.mark_used(path) == :ok
    assert File.stat!(path, time: :posix).mtime > 1
  end
end
