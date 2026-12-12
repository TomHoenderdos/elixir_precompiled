# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Trust.Envelope do
  @moduledoc false
  # A signed document: {"payload": b64url, "signatures": [{"keyid", "sig"}]}.
  # Every signature is over prefix <> payload, the prefix naming the kind of
  # document it may stand for, so a signature for one kind never counts for
  # another. Two key types: Ed25519 (32 raw bytes, a 64-byte signature) and
  # ECDSA P-256 with SHA-256 (a 91-byte DER SubjectPublicKeyInfo, a DER
  # signature of at most 72 bytes, as Cloud KMS returns it). Every function
  # is total: malformed input is refused, never raised on.

  @prefixes %{
    root: "precompiled-root\n",
    signing_keys: "precompiled-signing-keys\n",
    batch: "precompiled-batch\n",
    offline: "precompiled-offline\n"
  }
  @spki_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @max_signatures 16

  @type key :: {:ed25519, <<_::256>>} | {:p256, <<_::520>>}

  @spec prefix(:root | :signing_keys | :batch | :offline) :: binary()
  def prefix(kind), do: Map.fetch!(@prefixes, kind)

  @spec max_signatures() :: 16
  def max_signatures(), do: @max_signatures

  @spec resolve(term(), term()) :: %{String.t() => key()}
  def resolve(keys, ids) when is_map(keys), do: resolve(keys, ids, %{})
  def resolve(_keys, _ids), do: %{}

  defp resolve(_keys, [], acc), do: acc

  defp resolve(keys, [id | rest], acc) do
    case key(Map.get(keys, id), id) do
      {:ok, key} -> resolve(keys, rest, Map.put(acc, id, key))
      :error -> resolve(keys, rest, acc)
    end
  end

  # An improper or non-list ids value resolves nothing.
  defp resolve(_keys, _ids, _acc), do: %{}

  @spec key(term(), term()) :: {:ok, key()} | :error
  def key(%{"type" => "ed25519", "public" => pub}, id) when is_binary(pub) and is_binary(id) do
    with {:ok, raw} <- Base.url_decode64(pub, padding: false),
         32 <- byte_size(raw),
         ^id <- sha256_hex(raw) do
      {:ok, {:ed25519, raw}}
    else
      _ -> :error
    end
  end

  def key(%{"type" => "ecdsa-p256-sha256", "public" => pub}, id)
      when is_binary(pub) and is_binary(id) do
    with {:ok, der} <- Base.url_decode64(pub, padding: false),
         <<@spki_header::binary, 4, _xy::binary-size(64)>> <- der,
         ^id <- sha256_hex(der) do
      {:ok, {:p256, binary_part(der, 26, 65)}}
    else
      _ -> :error
    end
  end

  def key(_entry, _id), do: :error

  @spec verify(term(), binary(), %{String.t() => key()}, pos_integer()) ::
          {:ok, binary(), [String.t()]}
          | {:error, :bad_envelope | :too_many_signatures | :below_threshold}
  def verify(envelope, prefix, keys, threshold) when is_binary(envelope) do
    case safe_decode(envelope) do
      {:ok, map} when is_map(map) -> verify(map, prefix, keys, threshold)
      _ -> {:error, :bad_envelope}
    end
  end

  def verify(%{"payload" => p, "signatures" => sigs}, prefix, keys, threshold)
      when is_binary(p) and is_list(sigs) and is_binary(prefix) and is_map(keys) and
             is_integer(threshold) and threshold > 0 do
    with {:ok, n} when n <= @max_signatures <- entries(sigs, 0),
         {:ok, payload} <- Base.url_decode64(p, padding: false) do
      count(sigs, prefix <> payload, payload, keys, threshold)
    else
      {:ok, _too_many} -> {:error, :too_many_signatures}
      :error -> {:error, :bad_envelope}
    end
  end

  def verify(_envelope, _prefix, _keys, _threshold), do: {:error, :bad_envelope}

  # Counts entries without walking past the cap; an improper list is malformed.
  defp entries([], n), do: {:ok, n}
  defp entries([_ | _], n) when n >= @max_signatures, do: {:ok, n + 1}
  defp entries([_ | rest], n), do: entries(rest, n + 1)
  defp entries(_tail, _n), do: :error

  defp count(sigs, message, payload, keys, threshold) do
    signers =
      sigs
      |> Enum.filter(&valid?(&1, message, keys))
      |> Enum.map(& &1["keyid"])
      |> Enum.uniq()
      |> Enum.sort()

    if length(signers) >= threshold,
      do: {:ok, payload, signers},
      else: {:error, :below_threshold}
  end

  @spec decode_payload(term()) :: {:ok, binary()} | :error
  def decode_payload(%{"payload" => p}) when is_binary(p),
    do: Base.url_decode64(p, padding: false)

  def decode_payload(_), do: :error

  defp valid?(%{"keyid" => id, "sig" => sig}, message, keys)
       when is_binary(id) and is_binary(sig) do
    with {:ok, key} <- Map.fetch(keys, id),
         {:ok, raw} <- Base.url_decode64(sig, padding: false) do
      check(key, message, raw)
    else
      _ -> false
    end
  end

  defp valid?(_entry, _message, _keys), do: false

  defp check({:ed25519, public}, message, sig) when byte_size(sig) == 64,
    do: safe(fn -> :crypto.verify(:eddsa, :none, message, sig, [public, :ed25519]) end)

  defp check({:p256, point}, message, sig) when byte_size(sig) in 8..72,
    do: safe(fn -> :crypto.verify(:ecdsa, :sha256, message, sig, [point, :secp256r1]) end)

  defp check(_key, _message, _sig), do: false

  defp safe(fun) do
    fun.() == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp sha256_hex(bin), do: Base.encode16(:crypto.hash(:sha256, bin), case: :lower)

  defp safe_decode(bin) do
    {:ok, :json.decode(bin)}
  rescue
    _ -> :error
  end
end
