# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Conformance.Setup.StoredList do
  @moduledoc """
  A warm home: the client's state as a run against a mirror serving the
  test signing key list `list` (`ChainTest.TestKey.list_names/0`) would
  have left it, in the state dir of the case's source and root:
  `signing_keys.json` holding that list's bytes. With `signers` (keys of
  `ChainTest.TestKey.signer_names/0`), that run also accepted the
  snapshot's batch signed by them: `state` holds the snapshot's sequence
  and `state_keys` their keyids, sorted, one per line. Only with a test
  root.
  """
  @behaviour ChainTest.Conformance.Setup

  alias ChainTest.Conformance.Setup
  alias ChainTest.TestKey

  @doc "Only for a case pinned to a test root."
  @spec test_root_only?() :: true
  def test_root_only?(), do: true

  @impl true
  def valid_args?(%{list: name} = args) do
    Enum.all?(Map.keys(args), &(&1 in [:list, :signers])) and name in TestKey.list_names() and
      case Map.get(args, :signers) do
        nil -> true
        [_ | _] = s -> Enum.all?(s, &(&1 in TestKey.signer_names()))
        _ -> false
      end
  end

  def valid_args?(_args), do: false

  @impl true
  def setup(home, %{case: ctx} = snap, %{list: name} = args) do
    test = TestKey.test!(snap)

    with {:ok, dir} <- Setup.state_dir(home, ctx.source, ctx.root) do
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "signing_keys.json"), TestKey.list!(test, name))

      case Map.get(args, :signers) do
        nil ->
          :ok

        signers ->
          keys = signers |> Enum.map(&TestKey.keyid(test, &1)) |> Enum.uniq() |> Enum.sort()
          File.write!(Path.join(dir, "state"), Integer.to_string(snap.sequence))
          File.write!(Path.join(dir, "state_keys"), Enum.join(keys, "\n"))
          :ok
      end
    end
  end
end
