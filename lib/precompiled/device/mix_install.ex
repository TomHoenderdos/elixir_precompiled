# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.MixInstall do
  @moduledoc false
  # What Precompiled.mix_install/2 checks before it installs anything: the
  # deps in every shape Mix.install/2 takes, each dep option and each
  # Mix.install/2 option decided (honoured, ignored because it leaves every
  # build as Mix would make it, or refused), and the deps the device already
  # has. Pure functions; no Mix, no Hex.
  #
  # A dep option is honoured or ignored only when the build a device
  # installs is then still the one Mix would compile for that dep: anything
  # that names another source (git, path, a private organisation, another
  # repo or package name), compiles it another way (env, compile, manager,
  # system_env) or picks deps by a Mix env or target (only, targets) is
  # refused, and so is any option this module does not know.

  @type dep :: %{app: atom(), req: String.t() | nil, start?: boolean()}

  # Options a device cannot honour whatever their value.
  @refused_dep_options [
    :git,
    :github,
    :path,
    :in_umbrella,
    :ref,
    :branch,
    :tag,
    :submodules,
    :sparse,
    :subdir,
    :depth,
    :organization,
    :compile,
    :manager,
    :only,
    :targets
  ]

  @spec deps(term()) :: {:ok, [dep()]} | {:error, term()}
  def deps(deps) when is_list(deps) do
    Enum.reduce_while(deps, {:ok, []}, fn d, {:ok, acc} ->
      case dep(d) do
        {:ok, one} -> {:cont, {:ok, acc ++ [one]}}
        error -> {:halt, error}
      end
    end)
  end

  def deps(other), do: {:error, {:bad_dep, other}}

  defp dep(app) when is_atom(app), do: dep(app, app, nil, [])
  defp dep({app, req} = d) when is_binary(req), do: dep(d, app, req, [])
  defp dep({app, opts} = d) when is_list(opts), do: dep(d, app, nil, opts)
  defp dep({app, req, opts} = d) when is_binary(req) and is_list(opts), do: dep(d, app, req, opts)
  defp dep(other), do: {:error, {:bad_dep, other}}

  defp dep(d, app, req, opts) do
    cond do
      not is_atom(app) or app in [nil, true, false] -> {:error, {:bad_dep, d}}
      not Keyword.keyword?(opts) -> {:error, {:bad_dep, d}}
      req != nil and not requirement?(req) -> {:error, {:bad_requirement, app, req}}
      true -> dep_options(app, req, opts)
    end
  end

  defp requirement?(req), do: match?({:ok, _}, Version.parse_requirement(req))

  defp dep_options(app, req, opts) do
    Enum.reduce_while(opts, {:ok, %{app: app, req: req, start?: true}}, fn {key, value},
                                                                           {:ok, dep} ->
      case dep_option(app, key, value) do
        :ok -> {:cont, {:ok, dep}}
        {:start?, start?} -> {:cont, {:ok, %{dep | start?: start?}}}
        :refused -> {:halt, {:error, {:dep_option, app, key, value}}}
      end
    end)
  end

  defp dep_option(_app, key, _value) when key in @refused_dep_options, do: :refused
  # Mix starts every dep but those, after the install.
  defp dep_option(_app, :runtime, value) when is_boolean(value), do: {:start?, value}
  # Mix's override picks a version where two requirements disagree. A
  # device pins every dependency to the exact version and checksum the
  # build that needs it was compiled with: the plan is consistent or
  # refused, never overridden.
  defp dep_option(_app, :override, value) when is_boolean(value), do: :ok
  # A top-level optional dep is included and started all the same.
  defp dep_option(_app, :optional, value) when is_boolean(value), do: :ok
  defp dep_option(_app, :warn_if_outdated, value) when is_boolean(value), do: :ok
  defp dep_option(_app, :app, true), do: :ok
  defp dep_option(_app, :env, :prod), do: :ok
  defp dep_option(_app, :repo, "hexpm"), do: :ok
  defp dep_option(_app, :system_env, value) when value in [[], %{}], do: :ok

  defp dep_option(app, :hex, name) when is_atom(name) or is_binary(name),
    do: if(to_string(name) == Atom.to_string(app), do: :ok, else: :refused)

  defp dep_option(_app, _key, _value), do: :refused
end
