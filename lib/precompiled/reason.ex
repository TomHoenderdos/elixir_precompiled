# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Reason do
  @moduledoc false
  # Why a line says HIT, MISS or FAIL, twice over: `text` is what the line
  # prints here and may name paths, URLs or exception messages; `code` and
  # `args` are stable, carry only package names, versions and Elixir, OTP,
  # target and system names, and are what `mix precompiled.report` sends,
  # with `render/2` of them as the text (`render_device/2` from a device).
  # The table is shared with the portal (`Portal.Reports.Payload.known_codes/0`):
  # change both together.
  #
  # `closest`, on a miss Match explains with a build, names that build
  # (`Match.describe/2`). The line prints it after `text`; report.json keeps
  # it only inside the line's detail, and a report never sends it.

  defstruct [:code, args: [], text: "", closest: nil]

  @type t :: %__MODULE__{
          code: atom(),
          args: [String.t()],
          text: String.t(),
          closest: String.t() | nil
        }

  @templates [
    hit: "installed",
    not_in_batch: "not in batch",
    not_built_version: "not built for {0}",
    not_built_target: "not built for {0} {1}",
    build_method_unknown: "build method unknown (deps did not load)",
    build_method_override: "project sets :{0} for this dependency",
    build_method_mismatch: "built with {0}, project builds with {1}",
    malformed_entry: "malformed entry",
    rule8_unscannable: "source not scannable",
    rule8_env: "reads an environment variable at compile time, which no build records",
    rule8_target: "reads Mix.target() at compile time; built for target {0}, project targets {1}",
    build_predates: "build predates {0}",
    toolchain_elixir: "built with Elixir {0}, running {1}",
    toolchain_otp: "built on OTP {0}, running {1}",
    dep_env_differs: "built with env {0}, dependency compiles as {1}",
    checksum_differs: "package checksum differs from mix.lock",
    closure_mismatch: "built against {0} {1}, lock has {2}",
    closure_checksum: "built against {0} {1} with another checksum",
    closure_absent: "built against {0} {1}, not in lock",
    closure_without: "built without {0}, lock has {1}",
    closure_env_absent: "built with {0}, which Mix leaves out of it in this env",
    compile_env_differs: "compile_env differs: {*}",
    excepted: "excepted: compiled from source",
    revoked_provenance: "revoked: provenance unreadable",
    revoked_not_in_batch: "revoked: no longer in the current batch",
    remove_failed: "could not remove the installed build",
    deadline_passed: "run deadline passed",
    fetch_failed: "download failed",
    verify_failed: "verification failed",
    install_failed: "install failed",
    internal: "internal error",
    system_version_abi: "built for {0} {1} (toolchain {2}), project has {3} (toolchain {4})",
    toolchain_otp_minor: "built on OTP {0}, release has {1}",
    needed_lib_missing: "{0} missing on target",
    symbol_version_missing: "{0} lacks {1}",
    system_unknown: "{0} {1} not yet known to the portal",
    system_bound_compile: "reads the Nerves system at compile time",
    env_differs: "built with a different {0}",
    env_set_at_build:
      "built with {0} set at compile time; a device cannot check its firmware's build environment",
    env_all: "reads the whole environment at compile time",
    config_unrecorded: "compile-time config reads not recorded",
    config_order_differs: "compile-time config {0} {1} would differ in this project",
    rebar3_global_config: "global rebar3 config could change the build ({0})",
    erl_compiler_options: "{0} can change every compile",
    platform_define_differs: "rebar3 platform_define {0} decides differently on this machine",
    endian_differs: "built on a {0}-endian machine, this one is {1}-endian",
    os_type_differs: "built on {0}, this machine is {1}",
    triple_differs: "built for {0}, this machine is {1}",
    nif_version_newer: "built for NIF {0}, this VM has {1}",
    origin_unverified: "{0} not in the package's checksum file",
    deterministic_not_built: "no ERL_COMPILER_OPTIONS=deterministic build of {0} yet",
    foreign_priv_target_compiles: "writes into {0}'s priv; {0} compiles from source in this run",
    foreign_priv_target_missing: "writes into {0}'s priv; {0} is not in this build",
    foreign_priv_target_linked: "writes into {0}'s priv, which links to its sources",
    foreign_priv_conflict: "writes {0}'s priv/assets/{1}, which {2} also claims",
    foreign_priv_rule_unknown:
      "writes into {0}'s priv under rule {1}, which this client does not know",
    foreign_priv_device: "writes into {0}'s priv at compile time; not installed on a device",
    relocated_paths: "relocated build: this project's paths are not its own real paths",
    relocated_otp: "relocated build: needs OTP 28 or later",
    relocation_refused: "relocated build: the rewrite refused",
    relocated_path_spelling: "relocated build: this project's {0} path is not spelled as on disk",
    relocated_path_ascii: "relocated build: this project's {0} path is not printable ASCII",
    relocated_path_envelope:
      "relocated build: this project's {0} path is outside the paths it was proven at",
    config_all_differs: "built with a different compile-time config of {0}",
    closure_source: "built against {0} {1} from Hex, not the {0} Mix loads here",
    probe_definer: "built where {0} is absent; {1} can supply it here",
    probe_otp_app: "built where OTP application {0} is absent; it is installed here",
    probe_unknown: "built where {0} is absent; cannot tell whether this project supplies it",
    system_info_differs: "built where {0} is {1}, this VM has {2}",
    nif_version_differs: "built for NIF {0}, this VM has {1}",
    closure_unknown: "the dependency tree Mix loads here is unknown; no closure to compare",
    toolchain_otp_compiler: "built on OTP {0}, {1} the compiler fix in {2}; running {3}, {4} it"
  ]

  # A device has no project, only the firmware it runs: where a template
  # names the project, a device line reads its own, with the same
  # arguments (render_device/2). The portal keeps the text it is sent.
  @device_templates [
    rule8_target:
      "reads Mix.target() at compile time; built for target {0}, the firmware's target is {1}"
  ]

  @codes Keyword.keys(@templates)
  @by_name Map.new(@codes, &{Atom.to_string(&1), &1})
  @arg ~r/\A[A-Za-z0-9_.+:\-]{0,64}\z/
  @max_args 8

  @spec codes() :: [atom()]
  def codes(), do: @codes

  @spec new(atom(), [term()], String.t()) :: t()
  def new(code, args, text) when code in @codes and is_binary(text),
    do: %__MODULE__{code: code, args: clean_args(args), text: text}

  def new(code, _args, _text), do: raise(ArgumentError, "unknown reason code #{inspect(code)}")

  @spec new(atom(), [term()]) :: t()
  def new(code, args) when code in @codes do
    args = clean_args(args)
    %__MODULE__{code: code, args: args, text: render(code, args)}
  end

  def new(code, _args), do: raise(ArgumentError, "unknown reason code #{inspect(code)}")

  @spec render(atom(), [String.t()]) :: String.t()
  def render(code, args) do
    @templates |> Keyword.get(code, Keyword.fetch!(@templates, :internal)) |> fill(args)
  end

  @doc false
  # render/2 for a line a device sends (Device.Outcome).
  @spec render_device(atom(), [String.t()]) :: String.t()
  def render_device(code, args) do
    case Keyword.fetch(@device_templates, code) do
      {:ok, template} -> fill(template, args)
      :error -> render(code, args)
    end
  end

  defp fill(template, args) do
    Regex.replace(~r/\{(\d+|\*)\}/, template, fn
      _, "*" -> Enum.join(args, ", ")
      _, n -> Enum.at(args, String.to_integer(n), "?")
    end)
  end

  @spec code(term()) :: atom()
  def code(name) when is_binary(name), do: Map.get(@by_name, name, :internal)
  def code(_name), do: :internal

  @spec clean_args(term()) :: [String.t()]
  def clean_args(args) when is_list(args), do: args |> Enum.take(@max_args) |> Enum.map(&arg/1)
  def clean_args(_args), do: []

  defp arg(a) when is_integer(a), do: Integer.to_string(a)
  defp arg(a) when is_binary(a), do: if(Regex.match?(@arg, a), do: a, else: "?")
  defp arg(_a), do: "?"

  @spec textual(term()) :: term()
  def textual({status, %__MODULE__{text: text}}), do: {status, text}
  def textual(other), do: other

  @spec of_batch_error(String.t(), String.t()) :: t()
  def of_batch_error(why, suffix \\ "") do
    code =
      cond do
        Precompiled.Trust.crashed?(why) -> :internal
        String.starts_with?(why, "batch unavailable") -> :fetch_failed
        String.starts_with?(why, "signing key list unavailable") -> :fetch_failed
        true -> :verify_failed
      end

    new(code, [], why <> suffix)
  end

  # Fetch.manifest/3: a 404 or a network error is a download that failed; a
  # local cache refusing its own file is an install error; anything else it
  # refuses is the manifest failing a check.
  @spec of_manifest(term()) :: term()
  def of_manifest({:miss, why}) when is_binary(why), do: {:miss, new(:fetch_failed, [], why)}

  def of_manifest({:unreachable, why}) when is_binary(why),
    do: {:unreachable, new(:fetch_failed, [], why)}

  def of_manifest({:fail, "cache refused" <> _ = why}), do: {:fail, new(:install_failed, [], why)}
  def of_manifest({:fail, why}) when is_binary(why), do: {:fail, new(:verify_failed, [], why)}
  def of_manifest(other), do: other

  @verify [
    "downloaded .app",
    "staged .app",
    "size mismatch",
    "sha256 mismatch",
    "file larger than declared size"
  ]
  @fetch ["file not available", "offline: file not cached"]

  # An install or keep outcome. The texts are the client's own fixed
  # messages (Fetch.install/6, Check.keep/4 and the .app check); one this
  # table does not know is an install error.
  @spec of_install(term()) :: term()
  def of_install({:fail, %__MODULE__{}} = coded), do: coded

  def of_install({:fail, why}) when is_binary(why) do
    code =
      cond do
        String.starts_with?(why, "downloaded .app: compile_env differs") -> :compile_env_differs
        String.starts_with?(why, @verify) -> :verify_failed
        String.starts_with?(why, @fetch) -> :fetch_failed
        # The client re-review's R7: Precompiled.Relocate.apply_staged/4's
        # refusal is the relocated build's own code.
        String.starts_with?(why, "relocation refused: ") -> :relocation_refused
        true -> :install_failed
      end

    {:fail, new(code, [], why)}
  end

  def of_install(other), do: other
end
