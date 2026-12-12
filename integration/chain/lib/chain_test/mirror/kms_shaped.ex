# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Mirror.KmsShaped do
  @moduledoc """
  Layer 2, T25: the test batch re-signed by `s1` until its DER ECDSA
  signature is `der_bytes` long, the lengths a cloud key service returns.
  A P-256 signature is 72 bytes when both `r` and `s` need a leading zero
  byte, 71 when one does, 70 when neither does (about one in four): a
  client that expects one fixed length refuses most batches. Only with a
  test root (`ChainTest.TestKey`); args:

    * `der_bytes` - 70, 71 or 72.

  The payload is the real batch's, byte for byte. Everything else is
  served unchanged.
  """
  @behaviour ChainTest.Mirror.Transform

  alias ChainTest.TestKey

  # One in four signatures has each length; 200 tries all missing is 0.75^200.
  @tries 200

  @doc "Only for a case pinned to a test root."
  @spec test_root_only?() :: true
  def test_root_only?(), do: true

  @impl true
  def valid_args?(%{der_bytes: n} = args), do: map_size(args) == 1 and n in 70..72
  def valid_args?(_args), do: false

  @impl true
  def transform("batch.json", bytes, %{der_bytes: n, case: %{snapshot: snap}}) do
    test = TestKey.test!(snap)
    {200, sign_to_length(test, TestKey.payload!(bytes), n, @tries)}
  end

  def transform(_path, bytes, _args), do: {200, bytes}

  @doc "The envelope over `payload` signed once by `s1`, its signature `n` DER bytes long."
  @spec sign_to_length(TestKey.test(), binary(), 70..72, non_neg_integer()) :: String.t()
  def sign_to_length(_test, _payload, n, 0),
    do: raise(ArgumentError, "no #{n}-byte DER signature in #{@tries} tries")

  def sign_to_length(test, payload, n, tries) do
    envelope = TestKey.envelope(test, payload, [:s1])
    if der_bytes(envelope) == n, do: envelope, else: sign_to_length(test, payload, n, tries - 1)
  end

  @doc "The byte length of an envelope's first signature."
  @spec der_bytes(String.t()) :: non_neg_integer()
  def der_bytes(envelope) do
    %{"signatures" => [%{"sig" => sig} | _]} = JSON.decode!(envelope)
    byte_size(Base.url_decode64!(sig, padding: false))
  end
end
