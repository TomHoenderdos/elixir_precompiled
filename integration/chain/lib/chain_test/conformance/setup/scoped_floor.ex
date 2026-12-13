# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Conformance.Setup.ScopedFloor do
  @moduledoc """
  T13: the client's sequence floor far above the snapshot's, set by the
  test signing key `s1`, as a client that once verified a batch a stolen
  key signed at a huge sequence would have left it: `state` holds 10^12
  and `state_keys` the keyid of `s1`. The floor binds while one of its keys
  is a usable signing key of the list in use. Only with a test root; args:

    * `keys` - optional, the signing keys that set the floor
      (`ChainTest.TestKey.signer_names/0`; default `[:s1]`; R28-floor:
      `[:s1, :s2]`, a dual-signed batch).
    * `issued_after` - optional, seconds: the client's one-file floor
      (`batch_floor`) instead, whose newest `issued` seen is the snapshot
      batch's `issued` plus this many seconds (T26).
  """
  @behaviour ChainTest.Conformance.Setup

  alias ChainTest.Conformance.Setup
  alias ChainTest.{Snapshot, TestKey}

  @floor 1_000_000_000_000

  @doc "Only for a case pinned to a test root."
  @spec test_root_only?() :: true
  def test_root_only?(), do: true

  @impl true
  def valid_args?(args) when is_map(args) do
    Enum.all?(args, fn
      {:keys, [_ | _] = keys} -> Enum.all?(keys, &(&1 in TestKey.signer_names()))
      {:issued_after, s} -> is_integer(s)
      _ -> false
    end)
  end

  def valid_args?(_args), do: false

  @impl true
  def setup(home, %{case: ctx} = snap, args) do
    test = TestKey.test!(snap)
    keys = args |> Map.get(:keys, [:s1]) |> Enum.map(&TestKey.keyid(test, &1)) |> Enum.uniq()

    with {:ok, dir} <- Setup.state_dir(home, ctx.source, ctx.root) do
      File.mkdir_p!(dir)
      write(dir, Enum.sort(keys), snap, Map.get(args, :issued_after))
    end
  end

  defp write(dir, keys, _snap, nil) do
    File.write!(Path.join(dir, "state"), Integer.to_string(@floor))
    File.write!(Path.join(dir, "state_keys"), Enum.join(keys, "\n"))
    :ok
  end

  defp write(dir, keys, snap, seconds) do
    with {:ok, issued} <- Snapshot.issued(snap) do
      newest = issued |> DateTime.add(seconds, :second) |> DateTime.to_iso8601()
      floor = %{"sequence" => @floor, "keys" => keys, "issued" => newest}
      File.write!(Path.join(dir, "batch_floor"), JSON.encode!(floor))
      :ok
    end
  end
end
