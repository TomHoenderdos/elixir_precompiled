# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.Conformance.Clock do
  @moduledoc """
  A case's clock, relative to a signed instant rather than to now. A case's
  `client_config` may give `clock_offset_seconds` as:

    * `{:age, seconds}`: `seconds` after the snapshot batch's `issued`;
    * `{:root_age, seconds}`: `seconds` after the library's shipped root's
      `issued` (`ChainTest.Trust.library_root_path/0`), the client's own
      root, which it checks before any batch;
    * `{:keys_left, seconds}`: `seconds` before the snapshot's signing key
      list (`keys/signing.json`) expires, the latest clock under which the
      client still reads a batch.

  whatever the snapshot's age or the case's place in the run. The runner
  resolves it to the integer offset the client takes, `target - now`, just
  before the build.
  """

  @forms [:age, :root_age, :keys_left]

  @type form :: {:age | :root_age | :keys_left, integer()}

  @doc """
  Whether `config` is a case's `client_config`: a build's, with a relative
  clock allowed, and a root that may be `{:test_root, name}`, one of
  `ChainTest.TestKey.root_names/0` (layer 2: resolved at run time to that
  test root's path).
  """
  @spec case_config?(term()) :: boolean()
  def case_config?(%{root: {:test_root, name}} = config),
    do: name in ChainTest.TestKey.root_names() and case_config?(%{config | root: "/test-root"})

  def case_config?(%{clock_offset_seconds: {form, s}} = config)
      when form in @forms and is_integer(s),
      do: ChainTest.Build.client_config?(%{config | clock_offset_seconds: 0})

  def case_config?(%{clock_offset_seconds: {_, _}}), do: false
  def case_config?(config), do: ChainTest.Build.client_config?(config)

  @doc "Whether `config` gives a relative clock that needs a signed instant to resolve."
  @spec relative?(map() | nil) :: boolean()
  def relative?(%{clock_offset_seconds: {form, _}}) when form in @forms, do: true
  def relative?(_config), do: false

  @doc """
  The signed instant a relative clock counts from: the batch's issue, the
  shipped root's issue or the signing key list's expiry, read from the
  snapshot in `dir`.
  """
  @spec anchor(form(), Path.t()) :: {:ok, DateTime.t()} | {:error, String.t()}
  def anchor({:age, _}, dir), do: instant(Path.join(dir, "batch.json"), "issued")
  def anchor({:root_age, _}, _dir), do: instant(ChainTest.Trust.library_root_path(), "issued")
  def anchor({:keys_left, _}, dir), do: instant(Path.join(dir, "keys/signing.json"), "expires")

  @doc "`config` with a relative clock turned into the offset from `now`; anything else as it is."
  @spec resolve(map() | nil, DateTime.t(), DateTime.t()) :: map() | nil
  def resolve(%{clock_offset_seconds: {form, s}} = config, anchor, now) when form in @forms do
    target = DateTime.add(anchor, if(form == :keys_left, do: -s, else: s), :second)
    %{config | clock_offset_seconds: DateTime.diff(target, now, :second)}
  end

  def resolve(config, _anchor, _now), do: config

  defp instant(path, field) do
    with {:ok, bytes} <- File.read(path),
         {:ok, %{"payload" => p}} when is_binary(p) <- JSON.decode(bytes),
         {:ok, payload} <- Base.url_decode64(p, padding: false),
         {:ok, %{^field => text}} when is_binary(text) <- JSON.decode(payload),
         {:ok, at, _} <- DateTime.from_iso8601(text) do
      {:ok, at}
    else
      {:error, why} when is_atom(why) -> {:error, "#{path}: #{:file.format_error(why)}"}
      _ -> {:error, "#{path} carries no #{field} instant"}
    end
  end
end
