# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Gleam do
  @moduledoc false
  # Gleam builds: a Gleam package the portal compiled the way Mix's own
  # gleam manager compiles a Gleam dependency (Elixir 1.22,
  # elixir-lang/elixir#14262), one `gleam compile-package` per package. Its
  # build says manager "gleam" and carries a `gleam` compile input, the
  # gleam release it was compiled by, which must be the one this machine's
  # Mix runs: `gleam` on PATH. No Elixir code takes part, so the Elixir rule
  # does not apply to it; OTP's does.
  #
  # A build ships its ebin and priv, not gleam's compiler caches
  # (`_gleam_artefacts`), which a Gleam dependency compiled from source
  # needs from every Gleam dependency it has. So gleam builds go in
  # together: only when every Gleam dependency of the env takes one and the
  # project has no Gleam code of its own (blocker/3).

  @version ~r/\A\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?\z/
  @timeout_ms 10_000

  @doc false
  @spec parse_version(term()) :: {:ok, String.t()} | :error
  def parse_version(output) when is_binary(output) do
    with "gleam " <> version <- String.trim(output),
         true <- Regex.match?(@version, version) do
      {:ok, version}
    else
      _ -> :error
    end
  end

  def parse_version(_output), do: :error

  @doc false
  # Whether a manifest entry's `build` is a gleam build.
  @spec build?(term()) :: boolean()
  def build?(%{"manager" => "gleam", "compile_inputs" => inputs}) when is_list(inputs),
    do: Enum.any?(inputs, &match?(%{"kind" => "gleam"}, &1))

  def build?(_build), do: false

  @doc false
  # The release `gleam --version` prints for the gleam on PATH, once per VM
  # and PATH; `:error` when there is none or it prints something else.
  @spec version() :: {:ok, String.t()} | :error
  def version() do
    key = {__MODULE__, :version, System.get_env("PATH")}

    case :persistent_term.get(key, nil) do
      nil ->
        found = run_version()
        :persistent_term.put(key, found)
        found

      found ->
        found
    end
  end

  defp run_version() do
    with gleam when is_binary(gleam) <- System.find_executable("gleam"),
         task = Task.async(fn -> System.cmd(gleam, ["--version"], stderr_to_stdout: true) end),
         {:ok, {output, 0}} <- Task.yield(task, @timeout_ms) || Task.shutdown(task, :brutal_kill) do
      parse_version(output)
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  @doc false
  # What keeps the gleam builds out (nil when nothing does): `:project`
  # when it has Gleam code of its own under `root`, else the first Gleam
  # dependency of the env (`gleam_deps`, in Mix's order) that takes no gleam
  # build (`taking`), as a name.
  @spec blocker([atom()], MapSet.t(atom()), Path.t()) :: :project | String.t() | nil
  def blocker(gleam_deps, taking, root) do
    cond do
      own_gleam?(root) -> :project
      dep = Enum.find(gleam_deps, &(not MapSet.member?(taking, &1))) -> Atom.to_string(dep)
      true -> nil
    end
  end

  defp own_gleam?(root) do
    File.regular?(Path.join(root, "gleam.toml")) or
      Path.wildcard(Path.join(root, "src/**/*.gleam")) != []
  end
end
