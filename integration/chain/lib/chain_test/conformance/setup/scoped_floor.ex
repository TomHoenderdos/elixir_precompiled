# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Conformance.Setup.ScopedFloor do
  @moduledoc """
  T13: the client's sequence floor far above the snapshot's, set by the
  test signing key `s1`, as a client that once verified a batch a stolen
  key signed at a huge sequence would have left it: `state` holds 10^12
  and `state_keys` the keyid of `s1`. The floor binds while `s1` is a usable
  signing key of the list in use. Only with a test root; no args.
  """
  @behaviour ChainTest.Conformance.Setup

  alias ChainTest.Conformance.Setup
  alias ChainTest.TestKey

  @floor 1_000_000_000_000

  @doc "Only for a case pinned to a test root."
  @spec test_root_only?() :: true
  def test_root_only?(), do: true

  @impl true
  def valid_args?(args), do: args == %{}

  @impl true
  def setup(home, %{case: ctx} = snap, _args) do
    test = TestKey.test!(snap)

    with {:ok, dir} <- Setup.state_dir(home, ctx.source, ctx.root) do
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "state"), Integer.to_string(@floor))
      File.write!(Path.join(dir, "state_keys"), TestKey.keyid(test, :s1))
      :ok
    end
  end
end
