# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.Documents do
  @moduledoc false
  # The store's document cache, DIR/.documents (Store.documents_dir/1):
  # the documents a network install fetches by sha256 (each manifest, and
  # the batch's systems table), one file per document, named by that
  # sha256, so a later call reads them from the store instead of
  # downloading them again. Nothing that is not named by a sha256 goes in:
  # never the batch or the root, which change under one name.
  #
  # Trust. A copy is used only when its bytes hash to the sha256 the call
  # asks for, the one the verified batch (or the verified document that
  # names it) gives: the check a download gets, so a copy is byte for byte
  # what a fresh fetch would return. Only a regular file under a 64-hex
  # name is read, by lstat, so a link is never followed. Anything else
  # under that name, a copy that does not hash right and one that cannot
  # be read are removed, and the caller fetches the document.
  #
  # Writes. A call queues what it verified (put/3) and writes it once its
  # install's own work is done (flush/1), so the documents a call fetches
  # never take room its own staging needs. Those earlier calls kept can:
  # the cache counts apart from the store's max_bytes, so the store takes
  # up to max_bytes plus this bound. A staging that finds the disk full
  # empties the cache (free/2) and tries once more. Each copy is written
  # and synced under a fresh temporary name in this dir, then renamed into
  # place: a reader finds a whole copy or none. Every call that writes
  # runs under the store's lock.
  #
  # Bound. At most max_bytes of copies, a bound of its own beside the
  # store's max_bytes: the least recently used copies (mtime, set on every
  # hit) go first, and a document larger than the bound is not kept. A dry
  # run reads only: it neither queues, removes nor marks anything. No Mix,
  # no Hex.

  alias Precompiled.Device.Store
  alias Precompiled.FileUtil

  @name ~r/\A[0-9a-f]{64}\z/
  @tmp ".tmp."
  @stale_after 3600

  @type t :: %{
          dir: Path.t(),
          max_bytes: pos_integer(),
          write?: boolean(),
          pending: :ets.tid() | nil
        }

  @doc false
  # The cache one call uses, or nil: a bound of 0 (which empties it), a
  # dry run with no cache dir, or a cache dir that is not a plain
  # directory. A call that writes creates the dir and first trims it to
  # the bound, which may be smaller than the last call's. Never raises: a
  # cache that cannot be opened costs downloads, never the install.
  @spec open(Path.t(), non_neg_integer(), boolean()) :: t() | nil
  def open(dir, max_bytes, write?) do
    opened(dir, max_bytes, write?)
  rescue
    _ -> nil
  end

  defp opened(dir, 0, true) do
    if dir?(dir), do: trim(dir, 0, nil)
    nil
  end

  defp opened(_dir, 0, false), do: nil

  defp opened(dir, max_bytes, true) do
    if dir?(dir) or mkdir(dir) do
      trim(dir, max_bytes, nil)
      pending = :ets.new(__MODULE__, [:set, :public])
      %{dir: dir, max_bytes: max_bytes, write?: true, pending: pending}
    end
  end

  defp opened(dir, max_bytes, false) do
    if dir?(dir), do: %{dir: dir, max_bytes: max_bytes, write?: false, pending: nil}
  end

  defp dir?(dir), do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(dir))

  defp mkdir(dir), do: File.mkdir(dir) == :ok and dir?(dir)

  @doc false
  # The bytes of the document named `sha`, when a copy holds exactly
  # them, at most `max` of them (the caller's bound for that kind of
  # document); else :absent, after removing whatever was there.
  @spec read(t() | nil, term(), non_neg_integer()) :: {:ok, binary()} | :absent
  def read(%{dir: dir} = cache, sha, max) when is_binary(sha) do
    if name?(sha), do: read_copy(cache, Path.join(dir, sha), sha, max), else: :absent
  end

  def read(_cache, _sha, _max), do: :absent

  defp read_copy(cache, path, sha, max) do
    case File.lstat(path, time: :posix) do
      {:error, :enoent} -> :absent
      {:ok, stat} -> read_seen(cache, path, sha, max, stat)
      {:error, _} -> refused(cache, path)
    end
  end

  @doc false
  # The copy at `path` as its lstat `seen` describes it: read through
  # FileUtil.read_regular/3, so only that file and no other is read, at
  # most `max` bytes, and a link swapped in after the lstat is neither
  # followed nor read. Anything else under the name is removed (a dry run
  # only refuses it).
  @spec read_seen(t(), Path.t(), String.t(), non_neg_integer(), File.Stat.t()) ::
          {:ok, binary()} | :absent
  def read_seen(cache, path, sha, max, seen) do
    with %File.Stat{type: :regular, size: size} when size <= max <- seen,
         {:ok, bytes, _mtime} <- FileUtil.read_regular(path, seen, max),
         ^sha <- sha256(bytes) do
      if cache.write?, do: FileUtil.mark_used(path)
      {:ok, bytes}
    else
      _ -> refused(cache, path)
    end
  end

  defp refused(%{write?: true}, path) do
    drop(path)
    :absent
  end

  defp refused(_cache, _path), do: :absent

  @doc false
  # Queues `bytes` to be kept as the document `sha`, only when they hash
  # to it and fit the bound together with what the call already queued.
  @spec put(t() | nil, String.t(), binary()) :: :ok
  def put(%{write?: true, pending: pending, max_bytes: max}, sha, bytes)
      when is_binary(sha) and is_binary(bytes) do
    size = byte_size(bytes)

    if name?(sha) and not :ets.member(pending, sha) and queued(pending) + size <= max and
         sha256(bytes) == sha do
      :ets.insert(pending, {sha, System.unique_integer([:monotonic]), bytes})
      :ets.update_counter(pending, :bytes, size, {:bytes, 0})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def put(_cache, _sha, _bytes), do: :ok

  defp queued(pending) do
    case :ets.lookup(pending, :bytes) do
      [{:bytes, n}] -> n
      [] -> 0
    end
  end

  @doc false
  # Writes what the call queued, in the order it was fetched, making room
  # under the bound for each. A copy that cannot be written (a full disk)
  # costs only the next call a download: the rest are not tried. Never
  # raises.
  @spec flush(t() | nil) :: :ok
  def flush(%{write?: true, pending: pending} = cache) do
    pending
    |> :ets.tab2list()
    |> Enum.flat_map(fn
      {sha, at, bytes} -> [{at, sha, bytes}]
      _counter -> []
    end)
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn {_at, sha, bytes}, :ok ->
      case write(cache, sha, bytes) do
        :ok -> {:cont, :ok}
        _error -> {:halt, :ok}
      end
    end)
  rescue
    _ -> :ok
  after
    _ = safe_delete(pending)
  end

  def flush(_cache), do: :ok

  defp safe_delete(table) do
    :ets.delete(table)
  rescue
    ArgumentError -> true
  end

  defp write(%{dir: dir, max_bytes: max}, sha, bytes) do
    tmp = Path.join(dir, temp_name())
    trim(dir, max - byte_size(bytes), sha)

    with :ok <- Store.write_file(tmp, bytes),
         :ok <- File.rename(tmp, Path.join(dir, sha)) do
      :ok
    else
      error ->
        _ = File.rm(tmp)
        error
    end
  end

  # Removes the least recently used copies until the rest take at most
  # `allowed` bytes; `except` is the copy about to be replaced.
  defp trim(dir, allowed, except) do
    copies = for c <- copies(dir), c.name != except, do: c
    total = Enum.sum(for c <- copies, do: c.size)

    _left =
      copies
      |> Enum.sort_by(&{&1.mtime, &1.name})
      |> Enum.reduce_while(total, fn c, left ->
        if left > allowed do
          _ = File.rm(c.path)
          {:cont, left - c.size}
        else
          {:halt, left}
        end
      end)

    :ok
  end

  # Every regular file under a 64-hex name.
  defp copies(dir) do
    for name <- ls(dir),
        name?(name),
        path = Path.join(dir, name),
        {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} <-
          [File.lstat(path, time: :posix)],
        do: %{name: name, path: path, size: size, mtime: mtime}
  end

  @doc false
  # Frees what the cache takes on disk, for a staging that ran out of
  # space: removes every copy (Store's dir, whether or not this call
  # opened the cache) and forgets what the call queued, so it keeps
  # nothing either. The bytes freed.
  @spec free(t() | nil, Path.t()) :: non_neg_integer()
  def free(cache, dir) do
    forget(cache)
    {_copies, bytes} = clean(dir)
    bytes
  rescue
    _ -> 0
  end

  defp forget(%{pending: pending}) when pending != nil, do: :ets.delete_all_objects(pending)
  defp forget(_cache), do: true

  @doc false
  # Run by Store.sweep/1 at the start of every call, under the lock:
  # removes every name in the cache dir but a regular file under a 64-hex
  # name and a temporary file younger than an hour (another VM's write,
  # as Store keeps fresh staging). Copies are not hashed here: a wrong one
  # goes when it is read. Never raises.
  @spec sweep(Path.t()) :: :ok
  def sweep(dir) do
    cutoff = System.os_time(:second) - @stale_after

    for name <- ls(dir), path = Path.join(dir, name) do
      case {name?(name), File.lstat(path, time: :posix)} do
        {true, {:ok, %File.Stat{type: :regular}}} ->
          :ok

        {false, {:ok, %File.Stat{type: :regular, mtime: m}}} when m >= cutoff ->
          keep_tmp(name, path)

        {_, {:ok, _}} ->
          drop(path)

        _ ->
          :ok
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  defp keep_tmp(@tmp <> _, _path), do: :ok
  defp keep_tmp(_name, path), do: drop(path)

  @doc false
  # Removes the cache dir and everything in it (a link in its place is
  # removed as a link): how many copies it held, and the bytes freed.
  @spec clean(Path.t()) :: {non_neg_integer(), non_neg_integer()}
  def clean(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        result = {length(copies(dir)), bytes(dir)}
        File.rm_rf(dir)
        result

      {:ok, _} ->
        _ = File.rm(dir)
        {0, 0}

      _ ->
        {0, 0}
    end
  end

  defp bytes(dir) do
    for name <- ls(dir),
        {:ok, %File.Stat{type: :regular, size: size}} <- [File.lstat(Path.join(dir, name))],
        reduce: 0,
        do: (acc -> acc + size)
  end

  # Whatever is under a name: a dir with what is in it, anything else
  # (a link included) as itself.
  defp drop(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> File.rm_rf(path)
      _ -> File.rm(path)
    end

    :ok
  end

  defp name?(name), do: Regex.match?(@name, name)

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      _ -> []
    end
  end

  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  @doc false
  # A temporary file's name: 128 random bits, so nobody can plant a link
  # under the name before the write; Store.write_file/2 creates the file
  # only when nothing is there anyway.
  @spec temp_name() :: String.t()
  def temp_name(), do: @tmp <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
end
