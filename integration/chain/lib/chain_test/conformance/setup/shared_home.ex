# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Conformance.Setup.SharedHome do
  @moduledoc """
  R29: the state another client release, one that ships another test root,
  left in a home it shares with the case's client: `roots.json` holding the
  named test roots (`ChainTest.TestKey.root_chain_names/0`), in order, and
  `root_version` the highest version among them, in the state dir of the
  case's source and root. Two releases share it when their shipped roots'
  smallest root key id is the same (`ChainTest.Conformance.Setup.state_dir/3`).
  Only with a test root; args:

    * `roots` - a non-empty list of test root names.
  """
  @behaviour ChainTest.Conformance.Setup

  alias ChainTest.Conformance.Setup
  alias ChainTest.TestKey

  @doc "Only for a case pinned to a test root."
  @spec test_root_only?() :: true
  def test_root_only?(), do: true

  @impl true
  def valid_args?(%{roots: [_ | _] = names} = args),
    do: map_size(args) == 1 and Enum.all?(names, &(&1 in TestKey.root_chain_names()))

  def valid_args?(_args), do: false

  @impl true
  def setup(home, %{case: ctx} = snap, %{roots: names}) do
    test = TestKey.test!(snap)
    envelopes = Enum.map(names, &Map.fetch!(test.roots, &1))
    version = envelopes |> Enum.map(&version/1) |> Enum.max()

    with {:ok, dir} <- Setup.state_dir(home, ctx.source, ctx.root) do
      File.mkdir_p!(dir)

      File.write!(
        Path.join(dir, "roots.json"),
        JSON.encode!(Enum.map(envelopes, &JSON.decode!/1))
      )

      File.write!(Path.join(dir, "root_version"), Integer.to_string(version))
      :ok
    end
  end

  defp version(envelope),
    do: envelope |> TestKey.payload!() |> JSON.decode!() |> Map.fetch!("version")
end
