# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.Transfer do
  @moduledoc false
  # What one network install moved, in bytes, documents and files apart:
  # fetched, every response body that came over the network (the root,
  # the batch, manifests and the systems table; the .app files read while
  # planning and the files staged), whatever it then verified to; and
  # reused, what the store gave instead (the document cache, a cached
  # build's files and its .app read while planning). A build's .app is
  # read twice, while planning and with the build: a first call fetches
  # it twice, and a call that finds the build in the store reuses it
  # twice, so reused is what the call would have fetched without the
  # store (the tests pin a second call's reused to the first's fetched).
  # Counters, so the tasks that stage files count into the same totals.
  # No Mix, no Hex.

  @slots %{
    {:documents, :fetched} => 1,
    {:documents, :reused} => 2,
    {:files, :fetched} => 3,
    {:files, :reused} => 4
  }

  # The shape is Precompiled.Plan's public transfer type.
  @type totals :: Precompiled.Plan.transfer()

  @doc false
  @spec new() :: :counters.counters_ref()
  def new(), do: :counters.new(map_size(@slots), [:write_concurrency])

  @doc false
  # `kind` is :documents or :files, `how` :fetched or :reused. A call
  # with no counters (a bundle, the host) counts nothing.
  @spec add(:counters.counters_ref() | nil, :documents | :files, :fetched | :reused, integer()) ::
          :ok
  def add(nil, _kind, _how, _bytes), do: :ok
  def add(ref, kind, how, bytes), do: :counters.add(ref, Map.fetch!(@slots, {kind, how}), bytes)

  @doc false
  @spec totals(:counters.counters_ref() | nil) :: totals() | nil
  def totals(nil), do: nil

  def totals(ref) do
    get = &:counters.get(ref, Map.fetch!(@slots, &1))

    %{
      documents: %{fetched: get.({:documents, :fetched}), reused: get.({:documents, :reused})},
      files: %{fetched: get.({:files, :fetched}), reused: get.({:files, :reused})}
    }
  end
end
