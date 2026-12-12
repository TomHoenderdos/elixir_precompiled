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
  # but prefix/1 (whose kinds come from code) is total: malformed input is
  # refused, never raised on. A key counts only when its keyid names its bytes
  # and it is a sound point: canonical, on the curve, not of small order.

  @prefixes %{
    root: "precompiled-root\n",
    signing_keys: "precompiled-signing-keys\n",
    batch: "precompiled-batch\n",
    offline: "precompiled-offline\n"
  }
  @prefix_values Map.values(@prefixes)
  @spki_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @max_signatures 16

  # Ed25519 field prime; y of the eight small-order points (two of order 8, negated).
  @ed_p 2 ** 255 - 19
  @ed_y8 0x05FC536D880238B13933C6D305ACDFD5F098EFF289F4C345B027B2C28F95E826
  @ed_small_order_y [0, 1, @ed_p - 1, @ed_y8, @ed_p - @ed_y8]
  @ed_d 37_095_705_934_669_439_343_138_083_508_754_565_189_542_113_879_843_219_016_388_785_533_085_940_283_555
  # NIST P-256 field prime and coefficient b; a = -3.
  @p256_p 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
  @p256_b 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B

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
         true <- sound?({:ed25519, raw}, id) do
      {:ok, {:ed25519, raw}}
    else
      _ -> :error
    end
  end

  def key(%{"type" => "ecdsa-p256-sha256", "public" => pub}, id)
      when is_binary(pub) and is_binary(id) do
    with {:ok, der} <- Base.url_decode64(pub, padding: false),
         <<@spki_header::binary, point::binary-size(65)>> <- der,
         true <- sound?({:p256, point}, id) do
      {:ok, {:p256, point}}
    else
      _ -> :error
    end
  end

  def key(_entry, _id), do: :error

  # Re-checked on every signature too, so a hand-built key map cannot relabel or weaken a key.
  defp sound?({:ed25519, <<n::little-size(256)>> = raw}, id) when is_binary(id) do
    y = Bitwise.band(n, 2 ** 255 - 1)
    id == sha256_hex(raw) and y < @ed_p and y not in @ed_small_order_y and ed_has_x?(y)
  end

  defp sound?({:p256, <<4, x::256, y::256>> = point}, id) when is_binary(id) do
    id == sha256_hex(@spki_header <> point) and x < @p256_p and y < @p256_p and
      rem(y * y, @p256_p) == Integer.mod(x * x * x - 3 * x + @p256_b, @p256_p)
  end

  defp sound?(_key, _id), do: false

  # y names a curve point when x^2 = (y^2 - 1) / (d y^2 + 1) has a root (Euler's criterion).
  defp ed_has_x?(y) do
    y2 = rem(y * y, @ed_p)
    v = rem(@ed_d * y2 + 1, @ed_p)
    x2 = rem(Integer.mod(y2 - 1, @ed_p) * ed_pow(v, @ed_p - 2), @ed_p)
    v != 0 and (x2 == 0 or ed_pow(x2, div(@ed_p - 1, 2)) == 1)
  end

  defp ed_pow(base, exp), do: :binary.decode_unsigned(:crypto.mod_pow(base, exp, @ed_p))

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
      when is_binary(p) and is_list(sigs) and prefix in @prefix_values and is_map(keys) and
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
         true <- sound?(key, id),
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
