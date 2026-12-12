# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Mirror.TestBatch do
  @moduledoc """
  Layer 2, batch and root cases (T2, T3, T5, T7, T8, T15, R9-R11, R17, R18): the
  test batch re-signed at request time, as only a key holder could. Only
  with a test root (`ChainTest.TestKey`); args, at least one:

    * `signers` - the keys that sign it, in order, repeats kept
      (`ChainTest.TestKey.signer_names/0`; default `[:s1]`, the signing
      key the snapshot's list `:l1` names);
    * `prefix` - the kind the signatures are made over: `:batch` (the
      default), `:signing_keys` (another kind's prefix) or `:none` (the raw
      payload, as before signatures named their kind);
    * `issued_ahead` - `issued` set to the moment of the request plus this
      many seconds, `expires` moved with it (the lifetime kept);
    * `lifetime` - `expires` set this many seconds after `issued`;
    * `root` - `:unchained`: `root.json` is the test root v2 that v1 did not
      sign (T7); `:rotated`: the v2 that v1 did sign, a valid rotation
      (T7-chained, T7's control); `:withheld`: `root.json` is a 404, as a
      mirror hiding a newer root (R18);
    * `list` - `keys/signing.json` is that test signing key list
      (`ChainTest.TestKey.list_names/0`) instead of the snapshot's `:l1`;
    * `list_from_batch` - `true`: `keys/signing.json` is the snapshot's
      test batch envelope, a cross-kind replay (T15-list). Not with `list`.

  Without `issued_ahead` or `lifetime`, the payload is the real batch's,
  byte for byte. Everything else is served unchanged.
  """
  @behaviour ChainTest.Mirror.Transform

  alias ChainTest.TestKey

  @keys [:signers, :prefix, :issued_ahead, :lifetime, :root, :list, :list_from_batch]

  @doc "Only for a case pinned to a test root."
  @spec test_root_only?() :: true
  def test_root_only?(), do: true

  @impl true
  def valid_args?(args) when is_map(args) and map_size(args) > 0 do
    Enum.all?(args, fn
      {:signers, [_ | _] = s} -> Enum.all?(s, &(&1 in TestKey.signer_names()))
      {:prefix, p} -> p in [:batch, :signing_keys, :none]
      {:issued_ahead, s} -> is_integer(s)
      {:lifetime, s} -> is_integer(s) and s > 0
      {:root, r} -> r in [:unchained, :rotated, :withheld]
      {:list, l} -> l in TestKey.list_names()
      {:list_from_batch, b} -> b == true and not is_map_key(args, :list)
      {_key, _value} -> false
    end) and Enum.all?(Map.keys(args), &(&1 in @keys))
  end

  def valid_args?(_args), do: false

  @impl true
  def transform("batch.json", bytes, %{case: %{snapshot: snap}} = args) do
    test = TestKey.test!(snap)
    payload = bytes |> TestKey.payload!() |> retime(args)
    signers = Map.get(args, :signers, [:s1])
    {200, TestKey.envelope(test, payload, signers, Map.get(args, :prefix, :batch))}
  end

  def transform("keys/signing.json", _bytes, %{list: name, case: %{snapshot: snap}}),
    do: {200, TestKey.list!(TestKey.test!(snap), name)}

  def transform("keys/signing.json", _bytes, %{list_from_batch: true, case: %{snapshot: snap}}) do
    TestKey.test!(snap)
    {200, File.read!(Path.join(snap.dir, "batch.json"))}
  end

  def transform("root.json", _bytes, %{root: :unchained, case: %{snapshot: snap}}),
    do: {200, TestKey.test!(snap).unchained_v2}

  def transform("root.json", _bytes, %{root: :rotated, case: %{snapshot: snap}}),
    do: {200, TestKey.test!(snap).rotated_v2}

  def transform("root.json", _bytes, %{root: :withheld}), do: {404, ""}

  def transform(_path, bytes, _args), do: {200, bytes}

  defp retime(payload, args)
       when not is_map_key(args, :issued_ahead) and
              not is_map_key(args, :lifetime),
       do: payload

  defp retime(payload, args) do
    batch = JSON.decode!(payload)
    {issued, expires} = {instant!(batch["issued"]), instant!(batch["expires"])}

    new_issued =
      case args do
        %{issued_ahead: s} -> DateTime.add(DateTime.utc_now(), s, :second)
        _ -> issued
      end

    life = Map.get(args, :lifetime, DateTime.diff(expires, issued, :second))

    batch
    |> Map.put("issued", DateTime.to_iso8601(new_issued))
    |> Map.put("expires", DateTime.to_iso8601(DateTime.add(new_issued, life, :second)))
    |> JSON.encode!()
  end

  defp instant!(s) do
    case DateTime.from_iso8601(to_string(s)) do
      {:ok, dt, _} -> dt
      _ -> raise ArgumentError, "the test batch has no instant #{inspect(s)}"
    end
  end
end
