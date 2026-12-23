# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.ReplaceInstallTest do
  # Installs load into this VM, so every test removes what it loaded on exit.
  use ExUnit.Case, async: false
  import Precompiled.DeviceFixture
  alias Precompiled.Fixture

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:precompiled, :test_seams, true)
    start_supervised!(Precompiled.TestServer)
    fixture = Fixture.new(dir, offline_key: true)

    host_env =
      env(
        system: nil,
        otp: System.otp_release(),
        elixir: System.version(),
        cpu: to_string(:erlang.system_info(:system_architecture))
      )

    opts = [
      source: Fixture.base_url(),
      root: fixture.root_path,
      dir: Path.join(dir, "store"),
      env: host_env,
      quiet: true
    ]

    on_exit(fn -> unload_all(opts) end)
    %{fixture: fixture, opts: opts}
  end

  defp unload_all(opts) do
    with items when is_list(items) <- Precompiled.list(store(opts)) do
      for %{loaded?: true, app: app} <- items,
          do: Precompiled.uninstall(app, store(opts) ++ [force: true, cascade: true])
    end
  end

  defp store(opts), do: Keyword.take(opts, [:dir, :quiet])

  defp put_device_env(kw) do
    Application.put_env(:precompiled, :device, kw)
    on_exit(fn -> Application.delete_env(:precompiled, :device) end)
  end

  describe "the option" do
    test "bad values are refused from the call and from the config", %{opts: opts} do
      assert {:error, {:bad_option, :replace_existing_code}} =
               Precompiled.install(:recon, opts ++ [replace_existing_code: :always])

      assert {:error, {:bad_option, :replace_existing_code}} =
               Precompiled.install(:recon, opts ++ [replace_existing_code: true])

      put_device_env(replace_existing_code: :never)
      assert {:error, {:bad_option, :replace_existing_code}} = Precompiled.install(:recon, opts)
    end

    test "force: is not an install option", %{opts: opts} do
      assert {:error, {:bad_option, :force}} = Precompiled.install(:recon, opts ++ [force: true])
    end

    test "dry run accepts every mode", %{opts: opts} do
      for m <- [:no, :yes, :stripped_only, :missing_docs, :missing_debug] do
        refute match?(
                 {:error, {:bad_option, _}},
                 Precompiled.install(:recon, opts ++ [dry_run: true, replace_existing_code: m])
               )
      end
    end
  end
end
