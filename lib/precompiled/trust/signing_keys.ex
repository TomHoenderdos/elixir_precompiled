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

  alias Precompiled.{FileUtil, Output, Trust}
  alias Precompiled.Trust.Envelope

  @max_bytes 65_536
  @max_keys 32
  @max_ahead 35 * 86_400
  @skew 300
  @invalid "signing key list signature invalid"
  @unavailable "signing key list unavailable"
  @max_etag 512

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
      after?(issued, plus(now, @skew)) ->
        {:error, "clock: signing key list issued at #{iso(issued)} is in the future"}

      not after?(expires, now) ->
        {:error, "signing key list expired at #{iso(expires)}"}

      after?(expires, plus(now, @max_ahead)) or
          after?(expires, plus(issued, @max_ahead)) ->
        {:error, "signing key list expires too far ahead (#{iso(expires)})"}

      true ->
        :ok
    end
  end

  # Exact to the microsecond: DateTime.diff/3 in seconds would let 300.5 s of skew pass.
  defp after?(a, b), do: DateTime.compare(a, b) == :gt

  # UTC arithmetic with the UTC-only database named, as Trust.now/1 does: the
  # project's configured time zone database may not be compiled yet.
  defp plus(dt, seconds), do: DateTime.add(dt, seconds, :second, Calendar.UTCOnlyTimeZoneDatabase)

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

  @doc """
  Fetches the source's signing key list and stores it when it verifies under
  `root` and is not older than, or in conflict with, the stored one (Hex
  "Key list update"). On any failure a stored list that is still usable is
  kept with a warning; without one the failure is returned, and every
  dependency misses with it.
  """
  @spec update(map(), map(), Trust.conditional_fetch()) :: :ok | {:error, String.t()}
  def update(config, root, fetch) do
    case fetch_and_store(config, root, fetch) do
      :ok -> :ok
      {:error, why} -> keep_stored(config, root, why)
    end
  end

  # A raise here is a failed update like any other: the stored list still
  # decides, and the reason is a miss, never a crash.
  defp fetch_and_store(config, root, fetch) do
    dir = Trust.state_dir(config)
    stored = read_stored(dir)
    trusted = stored_list(stored, root)
    # An ETag is sent only for stored bytes this root verifies: a 304 then
    # always vouches for a list it accepts.
    etag = if trusted, do: stored.etag

    case fetch.(config.source <> "/keys/signing.json", etag) do
      :not_modified when trusted != nil ->
        :ok

      {:ok, body, new_etag} when is_binary(body) ->
        accept(config, dir, body, new_etag, root, trusted)

      # Over the size cap: a bad list, not a missing one.
      {:error, "response larger than " <> _} ->
        {:error, @invalid}

      {:error, {:unreachable, why}} when is_binary(why) ->
        {:error, "#{@unavailable}: #{why}"}

      {:error, why} when is_binary(why) ->
        {:error, "#{@unavailable}: #{why}"}

      _ ->
        {:error, @unavailable}
    end
  rescue
    e -> {:error, "#{@unavailable}: update failed: #{Exception.message(e)}"}
  end

  defp keep_stored(config, root, why) do
    case usable_stored(config, root) do
      {:ok, list} ->
        Output.warning(
          "precompiled: signing key list update failed (#{why}); using version #{list.version}"
        )

        :ok

      {:error, _} ->
        {:error, why}
    end
  end

  # Signature first, then the version floors, then the dates.
  defp accept(config, dir, body, etag, root, stored) do
    with {:ok, list} <- verify_signed(body, root),
         :ok <- at_least(list.version, Trust.min_signing_keys_version(config)),
         :ok <- against_stored(list, stored),
         :ok <- dates(list, Trust.now(config)) do
      write(dir, body, etag)
    end
  end

  # The stored list counts for rollback only when the root in use's
  # intermediate keys verify it: a list an old or compromised intermediate
  # key signed must not pin the version.
  defp stored_list(nil, _root), do: nil

  defp stored_list(%{body: body}, root) do
    case verify_signed(body, root) do
      {:ok, list} -> list
      _ -> nil
    end
  end

  defp against_stored(_list, nil), do: :ok

  defp against_stored(%{version: v}, %{version: s}) when v < s,
    do: {:error, "signing key list version #{v} is older than #{s}"}

  defp against_stored(%{version: v, payload: p}, %{version: v, payload: q}) when p != q,
    do: {:error, "signing key list version #{v} conflicts with the stored one"}

  defp against_stored(_list, _stored), do: :ok

  @doc """
  The stored list when the root in use's intermediate keys verify it, its
  version is at least every adopted root's `min_signing_keys_version`, and
  it has not expired.
  """
  @spec usable_stored(map(), map()) :: {:ok, t()} | {:error, String.t()}
  def usable_stored(config, root) do
    now = Trust.now(config)

    with %{body: body} <-
           read_stored(Trust.state_dir(config)) || {:error, "#{@unavailable}: none stored"},
         {:ok, list} <- verify_signed(body, root),
         :ok <- at_least(list.version, Trust.min_signing_keys_version(config)),
         :ok <- unexpired(list, now) do
      {:ok, list}
    end
  rescue
    e -> Trust.crashed(Exception.message(e))
  end

  defp unexpired(list, now) do
    if after?(list.expires, now),
      do: :ok,
      else: {:error, "signing key list expired at #{iso(list.expires)}"}
  end

  defp read_stored(dir) do
    path = Path.join(dir, "signing_keys.json")

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes <- File.stat(path),
         {:ok, body} <- File.read(path),
         true <- byte_size(body) <= @max_bytes do
      %{body: body, etag: stored_etag(dir, body)}
    else
      _ -> nil
    end
  end

  # The ETag file names the sha256 of the body it belongs to, as batch.etag does.
  defp stored_etag(dir, body) do
    with {:ok, line} <- File.read(Path.join(dir, "signing_keys.etag")),
         [sha, etag] <- String.split(line, " ", parts: 2),
         true <- sha == sha256_hex(body),
         true <- etag?(etag) do
      etag
    else
      _ -> nil
    end
  end

  defp etag?(etag) when is_binary(etag),
    do: etag != "" and byte_size(etag) <= @max_etag and String.match?(etag, ~r/\A[\x21-\x7e]+\z/)

  defp etag?(_etag), do: false

  # The body first, then its ETag: an old ETag left beside a new body names
  # the old body's sha and is never sent.
  defp write(dir, body, etag) do
    case FileUtil.write_atomic(Path.join(dir, "signing_keys.json"), body) do
      :ok ->
        _ =
          if etag?(etag),
            do:
              FileUtil.write_atomic(
                Path.join(dir, "signing_keys.etag"),
                sha256_hex(body) <> " " <> etag
              ),
            else: File.rm(Path.join(dir, "signing_keys.etag"))

        :ok

      {:error, reason} ->
        {:error, "#{@unavailable}: state dir unwritable: #{inspect(reason)}"}
    end
  end

  defp sha256_hex(bin), do: Base.encode16(:crypto.hash(:sha256, bin), case: :lower)

  defp safe_decode(bin) do
    {:ok, :json.decode(bin)}
  rescue
    _ -> :error
  end
end
