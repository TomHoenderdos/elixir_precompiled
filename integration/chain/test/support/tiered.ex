# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Tiered do
  @moduledoc """
  Signed fixtures of the tiered era for the harness's own trust tests: a
  root with `root`, `intermediate` and no `batch` role, a signing key list
  the intermediate key signs, and batches a signing key signs, each over its
  kind's prefix. Keys are `%{type, keyid, public, private, entry}`, Ed25519
  or P-256 (`new/1`).
  """

  @spki_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @prefixes %{
    root: "precompiled-root\n",
    signing_keys: "precompiled-signing-keys\n",
    batch: "precompiled-batch\n",
    offline: "precompiled-offline\n",
    none: ""
  }

  @spec new(:ed25519 | :p256) :: map()
  def new(:ed25519) do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    key("ed25519", pub, priv)
  end

  def new(:p256) do
    {point, priv} = :crypto.generate_key(:ecdh, :secp256r1)
    key("ecdsa-p256-sha256", @spki_header <> point, priv)
  end

  defp key(type, public, private) do
    %{
      type: type,
      keyid: hex(public),
      public: public,
      private: private,
      entry: %{"type" => type, "public" => b64(public)}
    }
  end

  @spec prefix(atom()) :: binary()
  def prefix(kind), do: Map.fetch!(@prefixes, kind)

  @spec sig(map(), atom(), binary()) :: binary()
  def sig(%{type: "ed25519", private: k}, kind, payload),
    do: :crypto.sign(:eddsa, :none, prefix(kind) <> payload, [k, :ed25519])

  def sig(%{type: "ecdsa-p256-sha256", private: k}, kind, payload),
    do: :crypto.sign(:ecdsa, :sha256, prefix(kind) <> payload, [k, :secp256r1])

  @doc "A P-256 signature over `kind`'s prefix and `payload` whose DER is `n` bytes."
  @spec sig_of_length(map(), atom(), binary(), 70..72) :: binary()
  def sig_of_length(key, kind, payload, n) do
    Stream.repeatedly(fn -> sig(key, kind, payload) end)
    |> Enum.find(&(byte_size(&1) == n))
  end

  @spec entry(map(), binary()) :: map()
  def entry(key, sig), do: %{"keyid" => key.keyid, "sig" => b64(sig)}

  @doc "Envelope JSON over `payload`, each key in `keys` signing over `kind`'s prefix."
  @spec envelope(binary(), atom(), [map()]) :: String.t()
  def envelope(payload, kind, keys) do
    JSON.encode!(%{
      "payload" => b64(payload),
      "signatures" => Enum.map(keys, &entry(&1, sig(&1, kind, payload)))
    })
  end

  @doc """
  A root payload map. `spec`: `root`, `intermediate` (lists of keys),
  optional `root_threshold`, `intermediate_threshold`, `version` (1),
  `expires`, `extra_roles`, `extra_keys`.
  """
  @spec root(map()) :: map()
  def root(spec) do
    roles =
      for {name, field} <- [{"root", :root}, {"intermediate", :intermediate}],
          keys = Map.get(spec, field),
          into: %{} do
        t = Map.get(spec, String.to_atom("#{field}_threshold"), 1)
        {name, %{"keyids" => Enum.map(keys, & &1.keyid), "threshold" => t}}
      end

    keys =
      for field <- [:root, :intermediate], k <- Map.get(spec, field, []), into: %{} do
        {k.keyid, k.entry}
      end

    %{
      "version" => Map.get(spec, :version, 1),
      "issued" => iso(Map.get(spec, :issued, DateTime.add(DateTime.utc_now(), -60, :second))),
      "expires" => iso(Map.get(spec, :expires, DateTime.add(DateTime.utc_now(), 365, :day))),
      "keys" => Map.merge(keys, Map.get(spec, :extra_keys, %{})),
      "roles" => Map.merge(roles, Map.get(spec, :extra_roles, %{}))
    }
  end

  @spec root_envelope(map(), [map()], atom()) :: String.t()
  def root_envelope(spec, signers, kind \\ :root),
    do: envelope(JSON.encode!(root(spec)), kind, signers)

  @doc "A list payload: `keys` is `[{key, status}]`; `version`, `issued`, `expires`, `extra`."
  @spec list_payload(map()) :: binary()
  def list_payload(spec) do
    issued = Map.get(spec, :issued, DateTime.add(DateTime.utc_now(), -60, :second))

    %{
      "version" => Map.get(spec, :version, 1),
      "issued" => iso(issued),
      "expires" => iso(Map.get(spec, :expires, DateTime.add(issued, 30, :day))),
      "keys" =>
        Map.new(spec.keys, fn {k, status} -> {k.keyid, Map.put(k.entry, "status", status)} end)
    }
    |> Map.merge(Map.get(spec, :extra, %{}))
    |> JSON.encode!()
  end

  @spec list(map(), [map()]) :: String.t()
  def list(spec, intermediates), do: envelope(list_payload(spec), :signing_keys, intermediates)

  @spec batch([map()], keyword(), atom()) :: String.t()
  def batch(signers, opts \\ [], kind \\ :batch),
    do: envelope(ChainTest.Signed.batch_payload(opts), kind, signers)

  @spec payload(String.t()) :: binary()
  def payload(envelope),
    do: envelope |> JSON.decode!() |> Map.fetch!("payload") |> Base.url_decode64!(padding: false)

  defp iso(dt), do: DateTime.to_iso8601(dt)
  defp b64(bin), do: Base.url_encode64(bin, padding: false)
  defp hex(bin), do: Base.encode16(:crypto.hash(:sha256, bin), case: :lower)
end
