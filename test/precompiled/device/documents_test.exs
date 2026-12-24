# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.DocumentsTest do
  use ExUnit.Case, async: true
  alias Precompiled.Device.Documents
  alias Precompiled.Device.Store

  @moduletag :tmp_dir
  @max 1_048_576

  setup %{tmp_dir: dir} do
    :ok = Store.ensure_root(dir)
    %{docs: Store.documents_dir(dir)}
  end

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  # A copy on disk as a call long ago left it.
  defp seed(docs, bytes, mtime \\ System.os_time(:second) - 600) do
    File.mkdir_p!(docs)
    path = Path.join(docs, sha(bytes))
    File.write!(path, bytes)
    File.touch!(path, mtime)
    sha(bytes)
  end

  defp mtime(path), do: File.lstat!(path, time: :posix).mtime

  describe "read and write" do
    test "a document a call verified is kept under its sha256 and read back", %{docs: docs} do
      bytes = ~s({"format":3})
      cache = Documents.open(docs, @max, true)
      assert :ok = Documents.put(cache, sha(bytes), bytes)
      assert :ok = Documents.flush(cache)

      assert File.ls!(docs) == [sha(bytes)]
      assert File.read!(Path.join(docs, sha(bytes))) == bytes

      assert {:ok, ^bytes} =
               docs |> Documents.open(@max, true) |> Documents.read(sha(bytes), @max)
    end

    test "nothing is written before the call's flush", %{docs: docs} do
      bytes = "manifest"
      cache = Documents.open(docs, @max, true)
      :ok = Documents.put(cache, sha(bytes), bytes)
      assert File.ls!(docs) == []
      assert Documents.read(cache, sha(bytes), @max) == :absent
    end

    test "bytes that do not hash to their name are never kept", %{docs: docs} do
      cache = Documents.open(docs, @max, true)
      :ok = Documents.put(cache, sha("the signed bytes"), "other bytes")
      :ok = Documents.put(cache, "not-a-sha", "not-a-sha")
      :ok = Documents.flush(cache)
      assert File.ls!(docs) == []
    end

    test "no copy is absent", %{docs: docs} do
      cache = Documents.open(docs, @max, true)
      assert Documents.read(cache, sha("never fetched"), @max) == :absent
      assert Documents.read(nil, sha("never fetched"), @max) == :absent
    end

    test "a copy whose bytes do not hash to its name is removed and absent", %{docs: docs} do
      name = sha("the signed manifest")
      File.mkdir_p!(docs)
      File.write!(Path.join(docs, name), ~s({"format":3,"versions":{"6.6.6":{}}}))
      cache = Documents.open(docs, @max, true)

      assert Documents.read(cache, name, @max) == :absent
      refute File.exists?(Path.join(docs, name))
    end

    test "a copy larger than the caller's bound is removed and absent", %{docs: docs} do
      bytes = :binary.copy("x", 100)
      name = seed(docs, bytes)
      cache = Documents.open(docs, @max, true)

      assert Documents.read(cache, name, 99) == :absent
      refute File.exists?(Path.join(docs, name))
    end

    test "a link or a directory under the name is removed, never followed", %{
      docs: docs,
      tmp_dir: dir
    } do
      bytes = "the signed bytes"
      elsewhere = Path.join(dir, "elsewhere")
      File.write!(elsewhere, bytes)
      File.mkdir_p!(docs)
      File.ln_s!(elsewhere, Path.join(docs, sha(bytes)))
      File.mkdir_p!(Path.join([docs, sha("a dir"), "deep"]))
      cache = Documents.open(docs, @max, true)

      assert Documents.read(cache, sha(bytes), @max) == :absent
      assert Documents.read(cache, sha("a dir"), @max) == :absent
      assert File.ls!(docs) == []
      assert File.read!(elsewhere) == bytes
    end

    test "a link swapped in after the lstat is never read, even to the right bytes", %{
      docs: docs,
      tmp_dir: dir
    } do
      name = seed(docs, "the signed bytes")
      path = Path.join(docs, name)
      seen = File.lstat!(path, time: :posix)
      elsewhere = Path.join(dir, "elsewhere")
      File.write!(elsewhere, "the signed bytes")
      File.rm!(path)
      File.ln_s!(elsewhere, path)
      cache = Documents.open(docs, @max, true)

      assert Documents.read_seen(cache, path, name, @max, seen) == :absent
      assert {:error, :enoent} = File.lstat(path)
      assert File.read!(elsewhere) == "the signed bytes"
    end

    test "only a 64-hex name is read", %{docs: docs} do
      bytes = "doc"
      name = seed(docs, bytes)
      cache = Documents.open(docs, @max, true)

      for bad <- [String.upcase(name), name <> ".json", "../" <> name, "", nil] do
        assert Documents.read(cache, bad, @max) == :absent
      end

      assert {:ok, ^bytes} = Documents.read(cache, name, @max)
    end

    test "a hit marks the copy as used", %{docs: docs} do
      name = seed(docs, "doc", System.os_time(:second) - 86_400)
      cache = Documents.open(docs, @max, true)
      assert {:ok, "doc"} = Documents.read(cache, name, @max)
      assert mtime(Path.join(docs, name)) >= System.os_time(:second) - 5
    end

    test "a temp file's name cannot be guessed: 128 random bits, not a pid and a counter" do
      names = for _ <- 1..50, do: Documents.temp_name()
      assert Enum.all?(names, &(&1 =~ ~r/\A\.tmp\.[0-9a-f]{32}\z/))
      assert length(Enum.uniq(names)) == 50
    end

    test "the same document put twice is written once", %{docs: docs} do
      cache = Documents.open(docs, @max, true)
      :ok = Documents.put(cache, sha("doc"), "doc")
      :ok = Documents.put(cache, sha("doc"), "doc")
      :ok = Documents.flush(cache)
      assert File.ls!(docs) == [sha("doc")]
    end
  end

  describe "a dry run" do
    test "reads verified copies and changes nothing", %{docs: docs} do
      old = System.os_time(:second) - 86_400
      good = seed(docs, "good", old)
      bad = sha("signed")
      File.write!(Path.join(docs, bad), "tampered")
      cache = Documents.open(docs, @max, false)

      assert {:ok, "good"} = Documents.read(cache, good, @max)
      assert Documents.read(cache, bad, @max) == :absent
      :ok = Documents.put(cache, sha("new"), "new")
      :ok = Documents.flush(cache)

      assert Enum.sort(File.ls!(docs)) == Enum.sort([good, bad])
      assert mtime(Path.join(docs, good)) == old
      assert File.read!(Path.join(docs, bad)) == "tampered"
    end

    test "creates no cache dir", %{docs: docs} do
      assert Documents.open(docs, @max, false) == nil
      refute File.exists?(docs)
    end
  end

  describe "the bound" do
    test "the least recently used copies go first", %{docs: docs} do
      now = System.os_time(:second)
      a = seed(docs, "aaaa", now - 300)
      b = seed(docs, "bbbb", now - 200)
      c = seed(docs, "cccc", now - 100)
      cache = Documents.open(docs, 12, true)
      :ok = Documents.put(cache, sha("dddd"), "dddd")
      :ok = Documents.flush(cache)
      assert Enum.sort(File.ls!(docs)) == Enum.sort([b, c, sha("dddd")])

      File.touch!(Path.join(docs, b), now - 50)
      cache = Documents.open(docs, 12, true)
      :ok = Documents.put(cache, sha("eeee"), "eeee")
      :ok = Documents.flush(cache)
      assert Enum.sort(File.ls!(docs)) == Enum.sort([b, sha("dddd"), sha("eeee")])
      refute File.exists?(Path.join(docs, a))
    end

    test "a document larger than the bound is not kept", %{docs: docs} do
      cache = Documents.open(docs, 10, true)
      :ok = Documents.put(cache, sha("eleven char"), "eleven char")
      :ok = Documents.flush(cache)
      assert File.ls!(docs) == []
    end

    test "a call queues at most the bound", %{docs: docs} do
      cache = Documents.open(docs, 8, true)
      :ok = Documents.put(cache, sha("aaaa"), "aaaa")
      :ok = Documents.put(cache, sha("bbbb"), "bbbb")
      :ok = Documents.put(cache, sha("cccc"), "cccc")
      :ok = Documents.flush(cache)
      assert Enum.sort(File.ls!(docs)) == Enum.sort([sha("aaaa"), sha("bbbb")])
    end

    test "a smaller bound trims the cache when a call opens it; 0 empties it", %{docs: docs} do
      now = System.os_time(:second)
      _a = seed(docs, "aaaa", now - 300)
      b = seed(docs, "bbbb", now - 200)
      assert %{} = Documents.open(docs, 4, true)
      assert File.ls!(docs) == [b]

      assert Documents.open(docs, 0, true) == nil
      assert File.ls!(docs) == []
    end
  end

  describe "free/2, for a full disk" do
    test "removes every copy, says how many bytes, and the call keeps none", %{docs: docs} do
      seed(docs, "aaaa")
      seed(docs, "bbbbbb")
      cache = Documents.open(docs, @max, true)
      :ok = Documents.put(cache, sha("queued"), "queued")

      assert Documents.free(cache, docs) == 10
      refute File.exists?(docs)
      # Even with the dir back, what the call queued is not written.
      File.mkdir_p!(docs)
      :ok = Documents.flush(cache)
      assert File.ls!(docs) == []
    end

    test "frees a cache this call did not open, and nothing when there is none", %{docs: docs} do
      seed(docs, "aaaa")
      assert Documents.free(nil, docs) == 4
      assert Documents.free(nil, docs) == 0
    end
  end

  describe "sweep and clean" do
    test "the sweep removes wrong names and stale temp files, and keeps the copies", %{
      docs: docs,
      tmp_dir: dir
    } do
      good = seed(docs, "good")
      # The sweep does not hash: a wrong copy under a right name goes on read.
      unread = sha("signed")
      File.write!(Path.join(docs, unread), "wrong")
      File.write!(Path.join(docs, String.upcase(sha("x"))), "x")
      File.write!(Path.join(docs, sha("y") <> ".json"), "y")
      File.write!(Path.join(docs, "notes.txt"), "z")
      File.mkdir_p!(Path.join(docs, sha("dir")))
      File.ln_s!(Path.join(dir, "elsewhere"), Path.join(docs, sha("link")))
      stale = Path.join(docs, ".tmp.1-2")
      File.write!(stale, "half")
      File.touch!(stale, System.os_time(:second) - 7200)
      fresh = Path.join(docs, ".tmp.1-3")
      File.write!(fresh, "another VM's write")

      assert :ok = Documents.sweep(docs)
      assert Enum.sort(File.ls!(docs)) == Enum.sort([good, unread, ".tmp.1-3"])
    end

    test "the sweep never raises", %{docs: docs} do
      assert :ok = Documents.sweep(Path.join(docs, "missing"))
    end

    test "clean removes every copy and says how many and how big", %{docs: docs} do
      seed(docs, "aaaa")
      seed(docs, "bbbbbb")
      File.write!(Path.join(docs, "junk"), "j")
      assert Documents.clean(docs) == {2, 11}
      refute File.exists?(docs)
      assert Documents.clean(docs) == {0, 0}
    end

    test "clean removes a link in the cache's place, not what it points to", %{
      docs: docs,
      tmp_dir: dir
    } do
      elsewhere = Path.join(dir, "elsewhere")
      File.mkdir_p!(elsewhere)
      File.write!(Path.join(elsewhere, sha("x")), "x")
      File.ln_s!(elsewhere, docs)
      assert Documents.clean(docs) == {0, 0}
      assert {:error, :enoent} = File.lstat(docs)
      assert File.regular?(Path.join(elsewhere, sha("x")))
    end

    test "a cache dir that is a link is not used", %{docs: docs, tmp_dir: dir} do
      elsewhere = Path.join(dir, "elsewhere")
      File.mkdir_p!(elsewhere)
      File.write!(Path.join(elsewhere, sha("x")), "x")
      File.ln_s!(elsewhere, docs)
      assert Documents.open(docs, @max, true) == nil
      assert Documents.open(docs, @max, false) == nil
    end
  end
end
