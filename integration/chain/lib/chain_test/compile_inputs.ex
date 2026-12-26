# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule ChainTest.CompileInputs do
  @moduledoc """
  The harness's own, narrower reading of the client's `compile_inputs`
  rule. A build is selectable only when every item it records holds, and
  the harness judges two kinds:

    * `mix_target`: the value is the project's target;
    * `env` set by the host: the variable is now what the build saw (the
      recorded value, an encoded `:error` for unset or `{:ok, value}`); the
      fixture build inherits the harness's environment.

  Every other item counts the build out. For a module probe that is what
  the client does in the fixture: it can tell whether the project supplies
  a module only when every dep Mix loads comes from Hex, and the fixture
  loads a git dep (nerves) and a path dep (chain_path_dep). Should another
  kind appear, the harness expects a miss, and a client hit on such a build
  is reported against it rather than passed unjudged.
  """

  @max_recorded_bytes 65_536

  @doc "Whether every `compile_inputs` item of `build` holds for `system`."
  @spec selectable?(map(), {String.t(), String.t()}, (String.t() -> String.t() | nil)) ::
          boolean()
  def selectable?(%{"build" => b}, system, getenv \\ &System.get_env/1) do
    case b["compile_inputs"] do
      nil -> true
      items when is_list(items) -> Enum.all?(items, &holds?(&1, system, getenv))
      _ -> false
    end
  end

  defp holds?(%{"kind" => "mix_target", "value" => value}, system, _getenv),
    do: value == target(system)

  defp holds?(
         %{"kind" => "env", "name" => name, "value" => value, "set_by" => "host"},
         _system,
         getenv
       )
       when is_binary(name) and is_binary(value) do
    current = if v = getenv.(name), do: {:ok, v}, else: :error
    recorded(value) == {:ok, current}
  end

  defp holds?(_item, _system, _getenv), do: false

  defp target({"host", _}), do: "host"
  defp target({"nerves_system_" <> t, _}), do: t
  defp target(_), do: nil

  # A recorded value is a third party's term: only `:error` or `{:ok, string}`.
  defp recorded(value) do
    with {:ok, bin} when byte_size(bin) <= @max_recorded_bytes <-
           Base.url_decode64(value, padding: false),
         # A compressed term would get past the size cap.
         false <- match?(<<131, 80, _::binary>>, bin),
         term = :erlang.binary_to_term(bin, [:safe]),
         true <- term == :error or match?({:ok, s} when is_binary(s), term) do
      {:ok, term}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end
end
