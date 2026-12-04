# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Conformance.Setup.ScopedFloor do
  @moduledoc """
  T13: the client's sequence floor far above the snapshot's, recorded under
  the batch role of the case's root, as a client that once verified a batch
  a stolen key signed at a huge sequence would have left it: `state` holds
  10^12 and `state_role` that role's tag (`Precompiled.Trust.role_tag/1`:
  the first 16 hex of the sha256 of its sorted keyids, `|`, its threshold).
  Only with a test root; no args.
  """
  @behaviour ChainTest.Conformance.Setup

  alias ChainTest.Conformance.Setup

  @floor 1_000_000_000_000

  @doc "Only for a case pinned to a test root."
  @spec test_root_only?() :: true
  def test_root_only?(), do: true

  @impl true
  def valid_args?(args), do: args == %{}

  @impl true
  def setup(home, %{case: ctx}, _args) do
    with {:ok, dir} <- Setup.state_dir(home, ctx.source, ctx.root),
         {:ok, tag} <- role_tag(ctx.root) do
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "state"), Integer.to_string(@floor))
      File.write!(Path.join(dir, "state_role"), tag)
      :ok
    end
  end

  defp role_tag(root_path) do
    with {:ok, body} <- File.read(root_path),
         {:ok, %{"payload" => p}} when is_binary(p) <- JSON.decode(body),
         {:ok, payload} <- Base.url_decode64(p, padding: false),
         {:ok, %{"roles" => %{"batch" => %{"keyids" => ids, "threshold" => t}}}} when is_list(ids) <-
           JSON.decode(payload) do
      hash = :crypto.hash(:sha256, Enum.join(Enum.sort(ids), ",") <> "|" <> Integer.to_string(t))
      {:ok, binary_part(Base.encode16(hash, case: :lower), 0, 16)}
    else
      _ -> {:error, "#{root_path} is not a root envelope with a batch role"}
    end
  end
end
