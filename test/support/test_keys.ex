# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.TestKeys do
  @moduledoc false
  # Throwaway signing keys for tests: Ed25519 (root and offline keys) and
  # ECDSA P-256 (intermediate and signing keys, the shape Cloud KMS holds).

  @spki_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")

  @type t :: %{
          type: String.t(),
          keyid: String.t(),
          public: binary(),
          raw: binary(),
          private: binary(),
          entry: map()
        }

  @spec new(:ed25519 | :p256) :: t()
  def new(:ed25519) do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    key("ed25519", public, public, private)
  end

  def new(:p256) do
    {point, private} = :crypto.generate_key(:ecdh, :secp256r1)
    key("ecdsa-p256-sha256", @spki_header <> point, point, private)
  end

  defp key(type, public, raw, private) do
    %{
      type: type,
      keyid: sha256_hex(public),
      public: public,
      raw: raw,
      private: private,
      entry: %{"type" => type, "public" => b64(public)}
    }
  end

  @spec sign(t(), binary()) :: binary()
  def sign(%{type: "ed25519", private: k}, msg),
    do: :crypto.sign(:eddsa, :none, msg, [k, :ed25519])

  def sign(%{type: "ecdsa-p256-sha256", private: k}, msg),
    do: :crypto.sign(:ecdsa, :sha256, msg, [k, :secp256r1])

  @doc "An envelope map over `payload`, one entry per key, each over `prefix <> payload`."
  @spec envelope(binary(), binary(), [t()]) :: map()
  def envelope(payload, prefix, keys) do
    %{
      "payload" => b64(payload),
      "signatures" =>
        for(k <- keys, do: %{"keyid" => k.keyid, "sig" => b64(sign(k, prefix <> payload))})
    }
  end

  @spec encode(term()) :: binary()
  def encode(term), do: IO.iodata_to_binary(:json.encode(term))
  @spec b64(binary()) :: String.t()
  def b64(bin), do: Base.url_encode64(bin, padding: false)
  @spec sha256_hex(binary()) :: String.t()
  def sha256_hex(bin), do: Base.encode16(:crypto.hash(:sha256, bin), case: :lower)

  @doc "r and s of a DER Ecdsa-Sig-Value, each as 32 bytes."
  @spec der_to_rs(binary()) :: {binary(), binary()}
  def der_to_rs(<<0x30, _len, 0x02, rl, r::binary-size(rl), 0x02, sl, s::binary-size(sl)>>),
    do: {pad32(r), pad32(s)}

  defp pad32(i) when byte_size(i) > 32, do: binary_part(i, byte_size(i) - 32, 32)
  defp pad32(i), do: :binary.copy(<<0>>, 32 - byte_size(i)) <> i

  @doc """
  A decoded root map of the tiered shape. `spec`: `version`, optional
  `root`, `intermediate`, `offline` (key lists), `*_threshold` (default 1),
  `min` (`min_signing_keys_version`, omitted when nil), `issued`, `expires`
  (DateTimes; default a minute ago and a year ahead), `extra_roles`
  (a map merged into "roles", e.g. a legacy "batch" role).
  """
  @spec root(map()) :: map()
  def root(spec) do
    roles =
      for {name, field} <- [
            {"root", :root},
            {"intermediate", :intermediate},
            {"offline", :offline}
          ],
          keys = Map.get(spec, field),
          keys != nil,
          into: %{} do
        t = Map.get(spec, String.to_atom(name <> "_threshold"), 1)
        {name, %{"keyids" => Enum.map(keys, & &1.keyid), "threshold" => t}}
      end

    keys =
      for field <- [:root, :intermediate, :offline],
          k <- Map.get(spec, field) || [],
          into: %{},
          do: {k.keyid, k.entry}

    issued = Map.get(spec, :issued, DateTime.add(DateTime.utc_now(), -60, :second))
    expires = Map.get(spec, :expires, DateTime.add(DateTime.utc_now(), 365 * 86_400, :second))

    %{
      "version" => Map.fetch!(spec, :version),
      "issued" => DateTime.to_iso8601(issued),
      "expires" => DateTime.to_iso8601(expires),
      "keys" => Map.merge(keys, Map.get(spec, :extra_keys, %{})),
      "roles" => Map.merge(roles, Map.get(spec, :extra_roles, %{}))
    }
    |> then(fn r -> if m = spec[:min], do: Map.put(r, "min_signing_keys_version", m), else: r end)
  end

  @doc "The root envelope (map), each of `signers` over the root prefix."
  @spec root_envelope(map(), [t()]) :: map()
  def root_envelope(spec, signers),
    do: envelope(encode(root(spec)), "precompiled-root\n", signers)

  @doc """
  Signing key list payload bytes. `spec`: `version`, `issued`, `expires`
  (DateTimes), `keys` ([{key, status}]), optional `extra` (merged).
  """
  @spec list_payload(map()) :: binary()
  def list_payload(spec) do
    %{
      "version" => spec.version,
      "issued" => DateTime.to_iso8601(spec.issued),
      "expires" => DateTime.to_iso8601(spec.expires),
      "keys" =>
        Map.new(spec.keys, fn {k, status} -> {k.keyid, Map.put(k.entry, "status", status)} end)
    }
    |> Map.merge(Map.get(spec, :extra, %{}))
    |> encode()
  end

  @doc "The list's envelope bytes, signed by `intermediates` over the list prefix."
  @spec list_envelope(map(), [t()]) :: binary()
  def list_envelope(spec, intermediates),
    do: encode(envelope(list_payload(spec), "precompiled-signing-keys\n", intermediates))
end
