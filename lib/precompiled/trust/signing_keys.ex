# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Trust.SigningKeys do
  @moduledoc false
  # The signing key list: which keys may sign batches, signed by the root's
  # intermediate role over "precompiled-signing-keys\n" <> payload, valid at
  # most 35 days. The rules are the Hex registry's ("Key list update"). Every
  # function is total over the list bytes, the root map and the version floor;
  # `now` comes from code.

  alias Precompiled.Trust.Envelope

  @max_bytes 65_536
  @max_keys 32
  @max_ahead 35 * 86_400
  @skew 300
  @invalid "signing key list signature invalid"

  @type t :: %{
          version: non_neg_integer(),
          issued: DateTime.t(),
          expires: DateTime.t(),
          keys: %{String.t() => %{key: Envelope.key() | nil, status: term()}},
          payload: binary(),
          body: binary()
        }

  @doc "Every keyid any role of `root` names."
  @spec root_keyids(term()) :: [String.t()]
  def root_keyids(%{"roles" => roles}) when is_map(roles), do: role_keyids(roles, nil)
  def root_keyids(_root), do: []

  @doc "The usable intermediate keys of `root` (none another role names) and the role's threshold."
  @spec intermediate_keys(term()) :: {%{String.t() => Envelope.key()}, pos_integer() | nil}
  def intermediate_keys(
        %{"roles" => %{"intermediate" => %{"keyids" => ids, "threshold" => t}} = roles} = root
      )
      when is_integer(t) and t > 0 do
    # A role whose keyids are not a list of strings is no role, as on the portal.
    if strings?(ids) do
      {root
       |> Map.get("keys")
       |> Envelope.resolve(ids)
       |> Map.drop(role_keyids(roles, "intermediate")), t}
    else
      {%{}, nil}
    end
  end

  def intermediate_keys(_root), do: {%{}, nil}

  @doc "The list's keys with status active and a known type, minus every keyid the root names."
  @spec usable_signing_keys(term(), term()) :: %{String.t() => Envelope.key()}
  def usable_signing_keys(%{keys: keys}, root) when is_map(keys) do
    named = MapSet.new(root_keyids(root))

    for {id, %{key: key, status: "active"}} <- keys,
        key != nil,
        not MapSet.member?(named, id),
        into: %{},
        do: {id, key}
  end

  def usable_signing_keys(_list, _root), do: %{}

  @doc "Size, envelope, signature and fields; no clock and no version floor."
  @spec verify_signed(term(), term()) :: {:ok, t()} | {:error, String.t()}
  def verify_signed(body, root) when is_binary(body) and byte_size(body) <= @max_bytes do
    with {keys, t} when is_integer(t) <- intermediate_keys(root),
         {:ok, payload, _signers} <-
           Envelope.verify(body, Envelope.prefix(:signing_keys), keys, t),
         {:ok, list} <- fields(payload, body) do
      {:ok, list}
    else
      _ -> {:error, @invalid}
    end
  end

  def verify_signed(_body, _root), do: {:error, @invalid}

  @doc "`verify_signed/2`, then the version floor, then the date rules, in that order."
  @spec verify(term(), term(), term(), DateTime.t()) ::
          {:ok, t()} | {:error, String.t()}
  def verify(body, root, min_version, now) do
    with {:ok, list} <- verify_signed(body, root),
         :ok <- at_least(list.version, min_version),
         :ok <- dates(list, now) do
      {:ok, list}
    end
  end

  @doc false
  @spec at_least(term(), term()) :: :ok | {:error, String.t()}
  def at_least(v, min) when is_integer(v) and is_integer(min) and min >= 0 and v >= min, do: :ok

  # A floor below the list's, or one that is not a non-negative integer, refuses the list.
  def at_least(v, min),
    do: {:error, "signing key list version #{inspect(v)} is older than #{inspect(min)}"}

  @doc false
  @spec dates(t(), DateTime.t()) :: :ok | {:error, String.t()}
  def dates(%{issued: issued, expires: expires}, now) do
    cond do
      after?(issued, DateTime.add(now, @skew)) ->
        {:error, "clock: signing key list issued at #{iso(issued)} is in the future"}

      not after?(expires, now) ->
        {:error, "signing key list expired at #{iso(expires)}"}

      after?(expires, DateTime.add(now, @max_ahead)) or
          after?(expires, DateTime.add(issued, @max_ahead)) ->
        {:error, "signing key list expires too far ahead (#{iso(expires)})"}

      true ->
        :ok
    end
  end

  # Exact to the microsecond: DateTime.diff/3 in seconds would let 300.5 s of skew pass.
  defp after?(a, b), do: DateTime.compare(a, b) == :gt

  # The keyids of every role but `except`; an improper list yields its proper part.
  defp role_keyids(roles, except) do
    for {name, %{"keyids" => ids}} <- roles, name != except, id <- proper(ids), do: id
  end

  defp strings?([]), do: true
  defp strings?([id | rest]) when is_binary(id), do: strings?(rest)
  defp strings?(_), do: false

  defp proper([id | rest]) when is_binary(id), do: [id | proper(rest)]
  defp proper([_ | rest]), do: proper(rest)
  defp proper(_), do: []

  defp fields(payload, body) do
    with {:ok, %{"version" => v, "issued" => i, "expires" => e, "keys" => keys}}
         when is_integer(v) and v >= 0 and is_map(keys) and map_size(keys) <= @max_keys <-
           safe_decode(payload),
         {:ok, issued} <- instant(i),
         {:ok, expires} <- instant(e),
         {:ok, parsed} <- parse_keys(keys) do
      {:ok,
       %{version: v, issued: issued, expires: expires, keys: parsed, payload: payload, body: body}}
    else
      _ -> :error
    end
  end

  # A known type must carry a well-formed key of its keyid (else the whole list
  # is refused); an unknown type is listed but never usable.
  defp parse_keys(keys) do
    Enum.reduce_while(keys, {:ok, %{}}, fn
      {id, %{"type" => type} = entry}, {:ok, acc}
      when is_binary(id) and type in ["ed25519", "ecdsa-p256-sha256"] ->
        case Envelope.key(entry, id) do
          {:ok, key} -> {:cont, {:ok, Map.put(acc, id, %{key: key, status: entry["status"]})}}
          :error -> {:halt, :error}
        end

      {id, entry}, {:ok, acc} when is_binary(id) and is_map(entry) ->
        {:cont, {:ok, Map.put(acc, id, %{key: nil, status: entry["status"]})}}

      _, _ ->
        {:halt, :error}
    end)
  end

  defp instant(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  defp instant(_), do: :error

  defp iso(dt), do: DateTime.to_iso8601(dt)

  defp safe_decode(bin) do
    {:ok, :json.decode(bin)}
  rescue
    _ -> :error
  end
end
