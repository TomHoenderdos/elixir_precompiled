# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule DeviceFixture.Prober do
  @moduledoc false
  # A process outside every replaced app, as a dependent's would be: every
  # 20 ms it calls recon, circuits_gpio, trie_hard, circular_buffer and
  # property_table, counts the failures, and notes every change of the file
  # each of their modules runs from. It holds a TrieHard resource made by
  # the NIF that was loaded when it started. It never calls
  # CircularBuffer.new/1 after init: the replace suite sets a breakpoint there.
  use GenServer

  @apps [:recon, :circuits_gpio, :trie_hard, :circular_buffer, :property_table]
  @tick 20

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "ok, errors (per probe), last_error, and files: mod => [{file, ms}], newest first."
  def stats(), do: GenServer.call(__MODULE__, :stats)

  def reset(), do: GenServer.call(__MODULE__, :reset)

  @impl true
  def init(_) do
    trie =
      safe(fn ->
        t = TrieHard.new()
        :ok = TrieHard.insert(t, "alpha", 1)
        t
      end)

    # The firmware's module lists, read once: a replaced app is unloaded
    # for a moment, and its .app is then the build's.
    mods = for app <- @apps, mod <- Application.spec(app, :modules) || [], do: mod
    s = %{trie: trie, cb: CircularBuffer.new(2), mods: mods, files: %{}}
    Process.send_after(self(), :tick, @tick)
    {:ok, files(Map.merge(s, %{ok: 0, errors: %{}, last_error: nil}))}
  end

  @impl true
  def handle_info(:tick, s) do
    s =
      Enum.reduce(probes(s), s, fn {name, fun}, s ->
        case safe(fun) do
          {:error, e} ->
            %{s | errors: Map.update(s.errors, name, 1, &(&1 + 1)), last_error: {name, e}}

          _ ->
            %{s | ok: s.ok + 1}
        end
      end)

    Process.send_after(self(), :tick, @tick)
    {:noreply, files(s)}
  end

  @impl true
  def handle_call(:stats, _, s), do: {:reply, Map.drop(s, [:trie, :cb, :mods]), s}
  def handle_call(:reset, _, s), do: {:reply, :ok, %{s | ok: 0, errors: %{}, last_error: nil}}

  defp probes(%{trie: trie, cb: cb}) do
    [
      recon: fn -> {:memory, _} = :recon.info(self(), :memory) end,
      gpio: fn -> %{} = Circuits.GPIO.backend_info() end,
      trie_new: fn -> :ok = TrieHard.insert(TrieHard.new(), "x", 1) end,
      trie_held: fn -> 1 = TrieHard.get(trie, "alpha") end,
      circular_buffer: fn ->
        [1, 2] =
          cb |> CircularBuffer.insert(1) |> CircularBuffer.insert(2) |> CircularBuffer.to_list()
      end,
      property_table: fn -> PropertyTable.get(VintageNet, ["interface", "eth0", "type"]) end
    ]
  end

  defp files(s) do
    now = System.monotonic_time(:millisecond)

    files =
      Enum.reduce(s.mods, s.files, fn mod, acc ->
        file =
          case :code.is_loaded(mod) do
            {:file, f} -> to_string(f)
            false -> nil
          end

        case acc[mod] do
          [{^file, _} | _] -> acc
          seen -> Map.put(acc, mod, [{file, now} | seen || []])
        end
      end)

    %{s | files: files}
  end

  defp safe(fun) do
    fun.()
  rescue
    e -> {:error, :error |> Exception.format_banner(e) |> String.slice(0, 200)}
  catch
    k, e -> {:error, k |> Exception.format_banner(e) |> String.slice(0, 200)}
  end
end
