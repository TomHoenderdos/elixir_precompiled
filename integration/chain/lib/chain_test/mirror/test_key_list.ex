# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Mirror.TestKeyList do
  @moduledoc """
  Serves a named test signing key list (`ChainTest.TestKey.list_names/0`) at
  `keys/signing.json`, or at `batch.json` (`at: "batch.json"`, a cross-kind
  replay). Layer 2 only. Args:

    * `list` - the list's name;
    * `at` - `"keys/signing.json"` (the default) or `"batch.json"`;
    * `signers` - only with the list at its own path: `batch.json` is the
      test batch re-signed by these keys, in order
      (`ChainTest.TestKey.signer_names/0`).

  Everything else is served unchanged.
  """
  @behaviour ChainTest.Mirror.Transform

  alias ChainTest.TestKey

  @list_path "keys/signing.json"

  @doc "Only for a case pinned to a test root."
  @spec test_root_only?() :: true
  def test_root_only?(), do: true

  @impl true
  def valid_args?(%{list: name} = args) do
    at = Map.get(args, :at, @list_path)

    Enum.all?(Map.keys(args), &(&1 in [:list, :at, :signers])) and
      name in TestKey.list_names() and at in [@list_path, "batch.json"] and
      signers?(Map.get(args, :signers), at)
  end

  def valid_args?(_args), do: false

  defp signers?(nil, _at), do: true

  defp signers?([_ | _] = s, @list_path), do: Enum.all?(s, &(&1 in TestKey.signer_names()))

  defp signers?(_signers, _at), do: false

  @impl true
  def transform(path, bytes, %{list: name, case: %{snapshot: snap}} = args) do
    test = TestKey.test!(snap)

    cond do
      path == Map.get(args, :at, @list_path) ->
        {200, TestKey.list!(test, name)}

      path == "batch.json" and Map.has_key?(args, :signers) ->
        {200, TestKey.envelope(test, TestKey.payload!(bytes), args.signers)}

      true ->
        {200, bytes}
    end
  end
end
