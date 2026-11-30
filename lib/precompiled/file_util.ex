# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.FileUtil do
  @moduledoc false
  # Writes that two runs sharing one home can make at the same time: every
  # writer has its own temp name, and the rename is the only shared step.
  # Neither function sets a mode: files and dirs get what the process
  # umask allows, as Mix's own writes do.

  @spec write_atomic(Path.t(), iodata()) :: :ok | {:error, term()}
  def write_atomic(path, data) do
    tmp = "#{path}.tmp-#{System.pid()}-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, data),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, _} = error ->
        _ = File.rm(tmp)
        error
    end
  end

  @doc false
  # The bytes of the regular file `lstat` describes (the caller's lstat of
  # `path`), at most `max` of them, and its mtime: opened, and used only
  # when the open handle is that same file (inode and device), so a link
  # or another file swapped in after the lstat is never read
  # ({:fail, why}). The read stops at max + 1 bytes, whatever the file has
  # grown to since (:absent), and a file that cannot be opened is :absent.
  #
  # Not closed: a regular file swapped for a FIFO between the lstat and
  # the open blocks the open until a writer comes (Erlang has neither
  # O_NONBLOCK nor O_NOFOLLOW for files). It needs someone who can already
  # write the caller's own dir; a swap to a symlink or another file is
  # caught by the inode check after the open, unless the new file reuses
  # the removed one's inode number (Linux does): then the bytes read are
  # the new file's, and only the caller's sha256 check refuses them.
  @spec read_regular(Path.t(), File.Stat.t(), non_neg_integer()) ::
          {:ok, binary(), integer()} | :absent | {:fail, String.t()}
  def read_regular(path, lstat, max) do
    case :file.open(String.to_charlist(path), [:read, :raw, :binary]) do
      {:ok, fd} ->
        try do
          read_open(fd, path, lstat, max)
        after
          :file.close(fd)
        end

      {:error, _} ->
        :absent
    end
  end

  defp read_open(fd, path, lstat, max) do
    with {:ok, info} <- :file.read_file_info(fd, time: :posix),
         %File.Stat{type: :regular} = stat <- File.Stat.from_record(info),
         true <- {stat.inode, stat.major_device} == {lstat.inode, lstat.major_device},
         {:ok, bytes} when byte_size(bytes) <= max <- read_capped(fd, max + 1, []) do
      {:ok, bytes, stat.mtime}
    else
      {:ok, _too_long} -> :absent
      {:error, _} -> :absent
      _ -> {:fail, "cache refused (#{path} changed while being read)"}
    end
  end

  defp read_capped(fd, left, acc) when left > 0 do
    case :file.read(fd, left) do
      {:ok, data} -> read_capped(fd, left - byte_size(data), [acc | data])
      :eof -> {:ok, IO.iodata_to_binary(acc)}
      {:error, _} = error -> error
    end
  end

  defp read_capped(_fd, _left, acc), do: {:ok, IO.iodata_to_binary(acc)}

  @doc false
  # Sets a cache entry's access and modification times to now, so the
  # cache gc evicts by last use. Unlike File.touch/1 it never creates the
  # file: an entry another run evicted meanwhile stays gone. Any failure
  # (a read-only home) is ignored. It follows a link: Erlang has no
  # lutimes, so a swap to a link right after the caller's lstat (by
  # someone who can already write the cache) changes the link target's
  # times only, never its content.
  @spec mark_used(Path.t()) :: :ok
  def mark_used(path) do
    t = System.os_time(:second)
    u = :undefined
    info = {:file_info, u, u, u, t, t, u, u, u, u, u, u, u, u}
    _ = :file.write_file_info(String.to_charlist(path), info, [{:time, :posix}])
    :ok
  rescue
    _ -> :ok
  end

  @doc false
  # What is at `path`, following links as the reader of a config file
  # does: :absent only when the OS says nothing is there (enoent, or a
  # path through a file); :unknown when it cannot tell (no search
  # permission on a dir on the way, say), which a caller must not take
  # for absent.
  @spec presence(Path.t()) :: :regular | :other | :absent | :unknown
  def presence(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular}} -> :regular
      {:ok, _} -> :other
      {:error, why} when why in [:enoent, :enotdir] -> :absent
      {:error, _} -> :unknown
    end
  end

  @spec writable_dir?(Path.t()) :: boolean()
  def writable_dir?(dir) do
    probe = Path.join(dir, ".probe-#{System.pid()}-#{System.unique_integer([:positive])}")

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(probe, "") do
      _ = File.rm(probe)
      true
    else
      _ -> false
    end
  end
end
