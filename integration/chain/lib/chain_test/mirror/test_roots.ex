# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Mirror.TestRoots do
  @moduledoc """
  Layer 2, root-chain cases (R21 to R23, T12, T14): the mirror serves a test
  root as `root.json`, test roots or 404s as `roots/{N}.json`, a test
  signing key list, and the test batch re-signed at request time. Only
  with a test root (`ChainTest.TestKey`); args:

    * `root` - the test root `root.json` serves (`ChainTest.TestKey.root_chain_names/0`);
    * `roots` - optional, `%{version => name | :withheld}`: what
      `roots/{version}.json` serves; a version not named is a 404;
    * `list` - the test signing key list `keys/signing.json` serves
      (`ChainTest.TestKey.list_names/0`; default the snapshot's `:l1`);
    * `signers` - the keys that sign the batch, in order (default `[:s1]`).
  """
  @behaviour ChainTest.Mirror.Transform

  alias ChainTest.TestKey

  @doc "Only for a case pinned to a test root."
  @spec test_root_only?() :: true
  def test_root_only?(), do: true

  @impl true
  def valid_args?(%{root: root} = args) do
    names = TestKey.root_chain_names()

    Enum.all?(Map.keys(args), &(&1 in [:root, :roots, :list, :signers])) and root in names and
      Enum.all?(Map.get(args, :roots, %{}), fn {v, n} ->
        is_integer(v) and v > 1 and (n == :withheld or n in names)
      end) and
      Map.get(args, :list, :l1) in TestKey.list_names() and
      match?([_ | _], Map.get(args, :signers, [:s1])) and
      Enum.all?(Map.get(args, :signers, [:s1]), &(&1 in TestKey.signer_names()))
  end

  def valid_args?(_args), do: false

  @impl true
  def transform("root.json", _bytes, %{root: name, case: %{snapshot: snap}}),
    do: {200, Map.fetch!(TestKey.test!(snap).roots, name)}

  def transform("roots/" <> file, _bytes, %{case: %{snapshot: snap}} = args) do
    version = file |> String.replace_suffix(".json", "") |> String.to_integer()

    case Map.get(Map.get(args, :roots, %{}), version) do
      nil -> {404, ""}
      :withheld -> {404, ""}
      name -> {200, Map.fetch!(TestKey.test!(snap).roots, name)}
    end
  end

  def transform("keys/signing.json", _bytes, %{list: name, case: %{snapshot: snap}}),
    do: {200, TestKey.list!(TestKey.test!(snap), name)}

  def transform("batch.json", bytes, %{case: %{snapshot: snap}} = args) do
    test = TestKey.test!(snap)
    {200, TestKey.envelope(test, TestKey.payload!(bytes), Map.get(args, :signers, [:s1]))}
  end

  def transform(_path, bytes, _args), do: {200, bytes}
end
