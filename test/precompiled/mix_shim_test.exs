# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.MixShimTest do
  # This VM runs under Mix, so the shim must refuse here. It is defined in
  # an embedded-mode peer with no Mix on its code path, as on a device.
  use ExUnit.Case, async: true
  import Precompiled.DeviceFixture, only: [env: 1]
  alias Precompiled.InstallError
  alias Precompiled.MixShim
  alias Precompiled.TestPeer

  @moduletag timeout: 120_000

  test "with Elixir's Mix loaded it refuses and leaves Mix as it was" do
    which = :code.which(Mix)
    assert is_list(which) and which != []

    assert MixShim.define() == {:error, :mix_present}
    assert MixShim.real_mix?()
    assert :code.which(Mix) == which
    refute :erlang.check_old_code(Mix)
    assert function_exported?(Mix, :env, 0)
  end

  describe "in a VM with no Mix" do
    @describetag :tmp_dir

    setup do
      {peer, _node} = TestPeer.start_embedded()

      on_exit(fn ->
        try do
          :peer.stop(peer)
        catch
          _, _ -> :ok
        end
      end)

      %{peer: peer}
    end

    test "defines Mix with install/1,2, install_project_dir/0 and installed?/0", %{peer: peer} do
      assert rpc(peer, :code, :which, [Mix]) == :non_existing

      assert rpc(peer, MixShim, :define, []) == :ok

      # What Livebook's runtime server calls after an evaluation. Elixir's
      # returns nil until Mix.install/2 ran; this one always returns a
      # path, the cache home.
      assert rpc(peer, Code, :ensure_loaded?, [Mix])
      dir = rpc(peer, Mix, :install_project_dir, [])
      assert is_binary(dir)
      assert dir == rpc(peer, Precompiled.Config, :load, []).home
      refute rpc(peer, Mix, :installed?, [])

      for arity <- [1, 2],
          do: assert(rpc(peer, :erlang, :function_exported, [Mix, :install, arity]))
    end

    test "Mix.install/2 is Precompiled.mix_install/2; installed?/0 is true once one returned :ok",
         %{peer: peer, tmp_dir: dir} do
      :ok = rpc(peer, Application, :put_env, [:precompiled, :test_seams, true])
      assert rpc(peer, MixShim, :define, []) == :ok
      opts = [dir: Path.join(dir, "store"), env: env(system: nil), quiet: true]

      error =
        assert_raise InstallError, fn ->
          rpc(peer, Mix, :install, [[{:demo, path: "demo"}], opts])
        end

      assert error.reason == {:dep_option, :demo, :path, "demo"}
      refute rpc(peer, Mix, :installed?, [])

      assert rpc(peer, Mix, :install, [[], opts]) == :ok
      assert rpc(peer, Mix, :installed?, [])
    end

    test "a Precompiled.mix_install/2 call of its own counts for installed?/0", %{
      peer: peer,
      tmp_dir: dir
    } do
      :ok = rpc(peer, Application, :put_env, [:precompiled, :test_seams, true])
      opts = [dir: Path.join(dir, "store"), env: env(system: nil), quiet: true]
      assert rpc(peer, Precompiled, :mix_install, [[], opts]) == :ok

      assert rpc(peer, MixShim, :define, []) == :ok
      assert rpc(peer, Mix, :installed?, [])
    end

    test "install_project_dir/0 is the cache home, else the store's default dir, never a raise",
         %{peer: peer, tmp_dir: dir} do
      assert rpc(peer, MixShim, :define, []) == :ok
      :ok = rpc(peer, System, :put_env, ["PRECOMPILED_HOME", dir])
      assert rpc(peer, Mix, :install_project_dir, []) == dir

      # An empty home is no home.
      :ok = rpc(peer, System, :put_env, ["PRECOMPILED_HOME", ""])
      assert rpc(peer, Mix, :install_project_dir, []) == "/data/precompiled"

      # A config the cache home cannot be read from: with no :precompiled
      # env, the old `config :nerves, :precompiled` is read, and this one
      # makes Precompiled.Config raise.
      :ok = rpc(peer, Application, :put_env, [:nerves, :precompiled, :bad])
      assert catch_error(rpc(peer, Precompiled.Config, :configured_home, []))
      assert rpc(peer, Mix, :install_project_dir, []) == "/data/precompiled"
      :ok = rpc(peer, Application, :delete_env, [:nerves, :precompiled])

      # No home at all: no home variable, no user cache dir.
      for var <- ["PRECOMPILED_HOME", "NERVES_PRECOMPILED_HOME", "HOME", "XDG_CACHE_HOME"],
          do: :ok = rpc(peer, System, :delete_env, [var])

      assert rpc(peer, Precompiled.Config, :configured_home, []) == nil
      assert rpc(peer, Mix, :install_project_dir, []) == "/data/precompiled"

      # A home config that is not a path.
      :ok = rpc(peer, Application, :put_env, [:precompiled, :home, 123])
      assert rpc(peer, Mix, :install_project_dir, []) == "/data/precompiled"
    end

    test "a second call keeps the Mix it defined", %{peer: peer} do
      assert rpc(peer, MixShim, :define, []) == :ok
      assert rpc(peer, MixShim, :define, []) == :ok
      refute rpc(peer, :erlang, :check_old_code, [Mix])
    end

    test "calls at once define Mix once", %{peer: peer} do
      define_all =
        peer_fun(peer, """
        fn ->
          1..8
          |> Enum.map(fn _ -> Task.async(Precompiled.MixShim, :define, []) end)
          |> Enum.map(&Task.await(&1, 30_000))
        end
        """)

      assert rpc(peer, :erlang, :apply, [define_all, []]) == List.duplicate(:ok, 8)
      refute rpc(peer, :erlang, :check_old_code, [Mix])
    end

    test "a Mix someone else defined is refused and kept", %{peer: peer} do
      rpc(peer, Code, :eval_string, [
        "defmodule Mix do\n  def install(_deps, _opts \\\\ []), do: :theirs\nend"
      ])

      assert rpc(peer, MixShim, :define, []) == {:error, :mix_defined}
      assert rpc(peer, Mix, :install, [[]]) == :theirs
      refute rpc(peer, :erlang, :function_exported, [Mix, :install_project_dir, 0])
      refute rpc(peer, :erlang, :check_old_code, [Mix])
    end

    # The library's own host code calls Mix only where Elixir's Mix is,
    # and the shim is not it.
    test "with the shim, Precompiled.Host.install/2 raises that it needs Mix", %{peer: peer} do
      assert rpc(peer, MixShim, :define, []) == :ok

      error =
        assert_raise RuntimeError, fn -> rpc(peer, Precompiled.Host, :install, [[:recon]]) end

      assert error.message =~ "needs Mix on this device"

      # The install step behind it checks the same.
      error =
        assert_raise RuntimeError, fn -> rpc(peer, Precompiled.Install, :run, [[], [], nil]) end

      assert error.message =~ "needs Mix on this device"
    end

    test "with the shim, Precompiled.Host.report/1 after a Mix.install raises nothing", %{
      peer: peer,
      tmp_dir: dir
    } do
      :ok = rpc(peer, Application, :put_env, [:precompiled, :test_seams, true])
      assert rpc(peer, MixShim, :define, []) == :ok
      opts = [dir: Path.join(dir, "store"), env: env(system: nil), quiet: true]
      assert rpc(peer, Mix, :install, [[], opts]) == :ok

      assert rpc(peer, Precompiled.Host, :report, [[]]) == :no_install
    end

    test "with no Mix at all, Host.install/2 raises that it needs Mix and report/1 does not", %{
      peer: peer
    } do
      error =
        assert_raise RuntimeError, fn -> rpc(peer, Precompiled.Host, :install, [[:recon]]) end

      assert error.message =~ "needs Mix on this device"
      assert rpc(peer, Precompiled.Host, :report, [[]]) == :no_install
    end

    # A Mix compiled into the firmware that is not Elixir's: from a beam
    # file, but with nothing of Elixir's Mix.
    test "a Mix of someone else's from a beam file is not taken for Elixir's", %{
      peer: peer,
      tmp_dir: dir
    } do
      {:ok, Mix, beam} =
        :compile.forms(
          [
            {:attribute, 1, :module, Mix},
            {:attribute, 1, :export, [install: 1]},
            {:function, 1, :install, 1,
             [{:clause, 1, [{:var, 1, :_}], [], [{:atom, 1, :theirs}]}]}
          ],
          [:binary]
        )

      File.write!(Path.join(dir, "Elixir.Mix.beam"), beam)

      {:module, Mix} =
        rpc(peer, :code, :load_abs, [String.to_charlist(Path.join(dir, "Elixir.Mix"))])

      refute rpc(peer, MixShim, :real_mix?, [])
      assert rpc(peer, MixShim, :define, []) == {:error, :mix_present}

      error =
        assert_raise RuntimeError, fn -> rpc(peer, Precompiled.Host, :install, [[:recon]]) end

      assert error.message =~ "needs Mix on this device"
      assert rpc(peer, Precompiled.Host, :report, [[]]) == :no_install
      assert rpc(peer, Mix, :install, [[]]) == :theirs
    end

    # Embedded mode loads nothing on demand: Code.ensure_loaded?(Mix) is
    # false there even with Mix's ebin on the code path, as in a release
    # that ships it.
    test "Elixir's Mix on the code path, not loaded, is refused and stays unloaded", %{
      peer: peer
    } do
      ebin = :code.which(Mix) |> to_string() |> Path.dirname() |> String.to_charlist()
      true = rpc(peer, :code, :add_pathz, [ebin])
      refute rpc(peer, Code, :ensure_loaded?, [Mix])

      assert rpc(peer, MixShim, :define, []) == {:error, :mix_present}
      assert rpc(peer, :code, :is_loaded, [Mix]) == false
    end
  end

  defp rpc(peer, m, f, a), do: :peer.call(peer, m, f, a, 30_000)

  # A fun built inside the peer, so the peer can run it.
  defp peer_fun(peer, source) do
    {fun, _binding} = rpc(peer, Code, :eval_string, [source])
    fun
  end
end
