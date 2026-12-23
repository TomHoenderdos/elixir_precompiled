# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Device.ReplaceTest do
  # Code path and a started application: not async.
  use ExUnit.Case, async: false

  alias Precompiled.Device.Replace
  alias Precompiled.DeviceFixture
  alias Precompiled.ReplaceFixture

  defmodule CallerApp do
    @moduledoc false
    use Application
    @impl true
    def start(_type, _args), do: Supervisor.start_link([], strategy: :one_for_one)
  end

  @moduletag :tmp_dir

  # Unique module names per test, so no test sees another's code path.
  defp names(n) do
    id = System.unique_integer([:positive])
    for i <- 1..n, do: Module.concat([:"ReplaceT#{id}", :"M#{i}"])
  end

  defp source(mod) do
    """
    defmodule #{inspect(mod)} do
      @moduledoc "A fixture."
      @doc "One."
      def one, do: 1
      @doc "Two."
      def two(x), do: x * 2
    end
    """
  end

  defp erlang_source(mod) do
    "-module(#{mod}).\n-export([one/0]).\none() -> 1.\n"
  end

  defp pair(dir, sources, opts) do
    p = ReplaceFixture.pair(dir, :rfx, "1.0.0", sources, opts)
    {ReplaceFixture.firmware(p.firmware, :rfx, "1.0.0"), ReplaceFixture.beams(p.build, :rfx), p}
  end

  test "modes/0" do
    assert Replace.modes() == [:no, :yes, :stripped_only, :missing_docs, :missing_debug]
  end

  describe "classify/2" do
    test "a stripped copy has the full copy's md5: :stripped; a full copy: :same", %{
      tmp_dir: dir
    } do
      [a, b] = names(2)
      {fw, beams, _} = pair(Path.join(dir, "s"), [source(a), source(b)], firmware: :stripped)
      assert Replace.classify(fw, beams) == %{a => :stripped, b => :stripped}

      {fw, beams, _} = pair(Path.join(dir, "f"), [source(a), source(b)], firmware: :full)
      assert Replace.classify(fw, beams) == %{a => :same, b => :same}
    end

    test "keep: [\"Docs\"] still lacks Dbgi: :stripped", %{tmp_dir: dir} do
      [a] = names(1)
      {fw, beams, _} = pair(dir, [source(a)], firmware: :keep_docs)
      assert Replace.classify(fw, beams) == %{a => :stripped}
    end

    test "a module with a public function removed: :shaken; a build-only module: :shaken", %{
      tmp_dir: dir
    } do
      [a, b, c] = names(3)

      {fw, beams, _} =
        pair(dir, [source(a), source(b)],
          firmware: {:shaken, a, {:two, 1}},
          build_only: [source(c)]
        )

      assert Replace.classify(fw, beams) == %{a => :shaken, b => :same, c => :shaken}
    end

    test "an extra firmware export: :differs; a firmware-only module: :differs", %{tmp_dir: dir} do
      [a, b, c] = names(3)

      {fw, beams, _} =
        pair(dir, [source(a), source(b)],
          firmware: {:extra_export, a, {:three, 0}},
          firmware_only: [source(c)]
        )

      assert Replace.classify(fw, beams) == %{a => :differs, b => :same, c => :differs}
    end

    test "an Erlang module (no Docs in either copy) and a full firmware copy: :same", %{
      tmp_dir: dir
    } do
      [a] = names(1)
      erl = :"replace_t_erl_#{System.unique_integer([:positive])}"
      {fw, beams, _} = pair(dir, [source(a), erlang_source(erl)], firmware: :full)
      assert Replace.classify(fw, beams) == %{a => :same, erl => :same}
    end

    test "a kept consolidated protocol is not classed", %{tmp_dir: dir} do
      [a, proto] = names(2)
      {fw, beams, _} = pair(dir, [source(a), source(proto)], firmware: :stripped)
      classes = Replace.classify(%{fw | kept: [proto]}, beams)
      refute Map.has_key?(classes, proto)
      assert classes == %{a => :stripped}
    end

    test "a Dbgi without debug info is missing: :stripped (Elixir and Erlang)", %{tmp_dir: dir} do
      [a] = names(1)
      erl = :"replace_t_erl_#{System.unique_integer([:positive])}"

      {fw, beams, _} =
        pair(Path.join(dir, "f"), [source(a), erlang_source(erl)], firmware: :no_debug_info)

      assert Replace.classify(fw, beams) == %{a => :stripped, erl => :stripped}

      {fw, beams, _} =
        pair(Path.join(dir, "b"), [source(a), erlang_source(erl)],
          debug_info: false,
          firmware: :full
        )

      assert Replace.classify(fw, beams) == %{a => :same, erl => :same}
    end

    test "a module neither on disk nor loaded: :differs", %{tmp_dir: dir} do
      [a, b] = names(2)
      {fw, beams, _} = pair(dir, [source(a), source(b)], firmware: :full)

      assert Replace.classify(%{fw | files: %{fw.files | a => nil}}, beams) == %{
               a => :differs,
               b => :same
             }
    end

    test "a module not on disk but loaded is read from the VM" do
      fw = %{
        app: :elixir,
        vsn: System.version(),
        lib_dir: "/nowhere",
        modules: [Enum],
        files: %{Enum => nil},
        kept: []
      }

      {Enum, bin, _} = :code.get_object_code(Enum)
      assert Replace.classify(fw, [{Enum, bin}]) == %{Enum => :stripped}
    end
  end

  describe "verdict/5" do
    test ":yes replaces whatever the classes" do
      assert Replace.verdict(:yes, :a, %{A => :differs}, fw(), []) == :replace
    end

    test "selective modes refuse a :differs module" do
      for m <- [:stripped_only, :missing_docs, :missing_debug] do
        assert Replace.verdict(m, :a, %{A => :stripped, B => :differs}, fw(), []) ==
                 {:error, {:code_differs, :a, B}}
      end
    end

    test ":stripped_only: all :same keeps; one :stripped or :shaken replaces" do
      assert Replace.verdict(:stripped_only, :a, %{A => :same, B => :same}, fw(), []) == :keep

      for class <- [:stripped, :shaken] do
        assert Replace.verdict(:stripped_only, :a, %{A => :same, B => class}, fw(), []) ==
                 :replace
      end
    end

    test ":missing_docs keeps when no build module has Docs the firmware lacks (Erlang app)", %{
      tmp_dir: dir
    } do
      erl = :"replace_t_erl_#{System.unique_integer([:positive])}"
      {fw, beams, _} = pair(Path.join(dir, "e"), [erlang_source(erl)], firmware: :stripped)
      classes = Replace.classify(fw, beams)
      assert classes == %{erl => :stripped}
      assert Replace.verdict(:missing_docs, :rfx, classes, fw, beams) == :keep

      [a] = names(1)
      {fw, beams, _} = pair(Path.join(dir, "x"), [source(a)], firmware: :stripped)
      classes = Replace.classify(fw, beams)
      assert Replace.verdict(:missing_docs, :rfx, classes, fw, beams) == :replace

      {fw, beams, _} = pair(Path.join(dir, "d"), [source(a)], firmware: :keep_docs)
      classes = Replace.classify(fw, beams)
      assert Replace.verdict(:missing_docs, :rfx, classes, fw, beams) == :keep
    end

    test ":missing_debug keeps when the build has no debug info either", %{tmp_dir: dir} do
      [a] = names(1)
      erl = :"replace_t_erl_#{System.unique_integer([:positive])}"

      {fw, beams, _} =
        pair(dir, [source(a), erlang_source(erl)], debug_info: false, firmware: :stripped)

      classes = Replace.classify(fw, beams)
      assert classes == %{a => :stripped, erl => :same}
      assert Replace.verdict(:missing_debug, :rfx, classes, fw, beams) == :keep
      assert Replace.verdict(:missing_docs, :rfx, classes, fw, beams) == :replace
    end

    test ":missing_debug keeps when every firmware module has Dbgi", %{tmp_dir: dir} do
      [a] = names(1)
      {fw, beams, _} = pair(Path.join(dir, "f"), [source(a)], firmware: :full)
      classes = Replace.classify(fw, beams)
      assert Replace.verdict(:missing_debug, :rfx, classes, fw, beams) == :keep

      {fw, beams, _} = pair(Path.join(dir, "d"), [source(a)], firmware: :keep_docs)
      classes = Replace.classify(fw, beams)
      assert Replace.verdict(:missing_debug, :rfx, classes, fw, beams) == :replace
    end
  end

  describe "chunk_keep?/2 (before download)" do
    test ":missing_docs keeps when every firmware beam has Docs; :missing_debug likewise for Dbgi",
         %{tmp_dir: dir} do
      [a] = names(1)
      {full, _, _} = pair(Path.join(dir, "f"), [source(a)], firmware: :full)
      {docs, _, _} = pair(Path.join(dir, "d"), [source(a)], firmware: :keep_docs)
      {stripped, _, _} = pair(Path.join(dir, "s"), [source(a)], firmware: :stripped)

      assert Replace.chunk_keep?(:missing_docs, full)
      assert Replace.chunk_keep?(:missing_debug, full)
      assert Replace.chunk_keep?(:missing_docs, docs)
      refute Replace.chunk_keep?(:missing_debug, docs)
      refute Replace.chunk_keep?(:missing_docs, stripped)
      refute Replace.chunk_keep?(:missing_debug, stripped)
      refute Replace.chunk_keep?(:missing_docs, %{full | files: %{a => nil}})
    end

    test "a Dbgi without debug info does not keep :missing_debug", %{tmp_dir: dir} do
      [a] = names(1)
      erl = :"replace_t_erl_#{System.unique_integer([:positive])}"
      {fw, _, _} = pair(Path.join(dir, "x"), [source(a)], firmware: :no_debug_info)
      assert Replace.chunk_keep?(:missing_docs, fw)
      refute Replace.chunk_keep?(:missing_debug, fw)

      {fw, _, _} = pair(Path.join(dir, "e"), [erlang_source(erl)], firmware: :no_debug_info)
      refute Replace.chunk_keep?(:missing_debug, fw)
    end

    test ":stripped_only and :yes never keep before download", %{tmp_dir: dir} do
      [a] = names(1)
      {full, _, _} = pair(dir, [source(a)], firmware: :full)
      refute Replace.chunk_keep?(:stripped_only, full)
      refute Replace.chunk_keep?(:yes, full)
    end
  end

  describe "listed/4" do
    test "a firmware module the build's file list lacks is :code_differs under a selective mode" do
      assert Replace.listed(:stripped_only, :a, fw(), ["Elixir.A"]) ==
               {:error, {:code_differs, :a, B}}

      assert Replace.listed(:yes, :a, fw(), ["Elixir.A"]) == :ok
      assert Replace.listed(:missing_docs, :a, fw(), ["Elixir.A", "Elixir.B"]) == :ok
      assert Replace.listed(:missing_debug, :a, %{fw() | kept: [B]}, ["Elixir.A"]) == :ok
    end
  end

  describe "protected/2" do
    test "OTP, Elixir, the installer and its closure" do
      assert Replace.protected(:kernel, self()) == :otp
      assert Replace.protected(:logger, self()) == :elixir
      assert Replace.protected(:castore, self()) == :installer
      assert Replace.protected(:precompiled, self()) == :installer
      assert Replace.protected(:some_other_app, self()) == nil
    end

    test "the caller's app, also through its group leader" do
      app = :replace_t_caller_app

      :ok =
        :application.load(
          {:application, app,
           [
             description: ~c"caller",
             vsn: ~c"1.0.0",
             modules: [CallerApp],
             registered: [],
             applications: [:kernel, :stdlib],
             mod: {CallerApp, []}
           ]}
        )

      :ok = :application.start(app)

      on_exit(fn ->
        ExUnit.CaptureLog.capture_log(fn ->
          :application.stop(app)
          :application.unload(app)
        end)
      end)

      master = :application_controller.get_master(app)
      test = self()

      # An IO proxy (Livebook's shape): its group leader is the master, and
      # it is the caller's group leader.
      proxy = spawn(fn -> receive(do: (:stop -> :ok)) end)
      Process.group_leader(proxy, master)

      spawn(fn ->
        Process.group_leader(self(), proxy)
        send(test, {:result, Replace.protected(app, self())})
      end)

      assert_receive {:result, :caller}
      send(proxy, :stop)
      assert Replace.protected(app, self()) == nil
    end

    test "the caller running a module of the app anywhere in its stack", %{tmp_dir: dir} do
      [a] = names(1)
      app = :"replace_t_stack_#{System.unique_integer([:positive])}"
      src = "defmodule #{inspect(a)} do\n  def run(f), do: {f.()}\nend\n"
      p = ReplaceFixture.pair(dir, app, "1.0.0", [src], firmware: :full)
      ebin = String.to_charlist(Path.join(p.firmware, "ebin"))
      true = :code.add_patha(ebin)

      on_exit(fn ->
        :code.del_path(ebin)
        :code.purge(a)
        :code.delete(a)
        :code.purge(a)
      end)

      env = DeviceFixture.env(present: %{app => "1.0.0"})
      select = fn -> Replace.select([{app, nil}], env, %{}, :yes, self()) end

      # Deeper than the frames :current_stacktrace reports.
      nest = fn
        _nest, 0, fun -> fun.()
        nest, n, fun -> elem({nest.(nest, n - 1, fun)}, 0)
      end

      assert {:caller} =
               a.run(fn -> nest.(nest, 20, fn -> Replace.protected(app, self()) end) end)

      assert {{:error, {:replace_protected, ^app, :caller}}} =
               a.run(fn -> nest.(nest, 20, select) end)

      assert Replace.protected(app, self()) == nil
      assert {:ok, %{replace: %{^app => _}}} = select.()
    end
  end

  describe "firmware/1" do
    test "an unknown app is :error" do
      assert Replace.firmware(:replace_t_no_such_app) == :error
    end

    test "reads the app off the code path: vsn from the lib dir, files, nil off disk", %{
      tmp_dir: dir
    } do
      [a, b] = names(2)
      app = :"replace_t_fw_#{System.unique_integer([:positive])}"
      p = ReplaceFixture.pair(dir, app, "1.2.3", [source(a), source(b)])
      File.rm!(Path.join([p.firmware, "ebin", "#{b}.beam"]))
      ebin = Path.join(p.firmware, "ebin")
      true = :code.add_patha(String.to_charlist(ebin))
      on_exit(fn -> :code.del_path(String.to_charlist(ebin)) end)

      assert {:ok, fw} = Replace.firmware(app)
      assert fw.app == app
      assert fw.vsn == "1.2.3"
      assert fw.lib_dir == p.firmware
      assert fw.modules == [a, b]
      assert fw.files[a] == String.to_charlist(Path.join(ebin, "#{a}.beam"))
      assert Map.has_key?(fw.files, b) and fw.files[b] == nil
      assert fw.kept == []
    end

    test "a protocol the code path finds in a consolidated dir is kept", %{tmp_dir: dir} do
      [a, proto] = names(2)
      app = :"replace_t_fw_#{System.unique_integer([:positive])}"
      proto_src = "defprotocol #{inspect(proto)} do\n  def size(x)\nend\n"
      p = ReplaceFixture.pair(dir, app, "1.0.0", [source(a), proto_src])
      ebin = Path.join(p.firmware, "ebin")
      consolidated = Path.join(dir, "consolidated")
      File.mkdir_p!(consolidated)
      File.cp!(Path.join(ebin, "#{proto}.beam"), Path.join(consolidated, "#{proto}.beam"))

      for path <- [ebin, consolidated], do: true = :code.add_patha(String.to_charlist(path))

      on_exit(fn ->
        for path <- [ebin, consolidated], do: :code.del_path(String.to_charlist(path))
      end)

      assert {:ok, fw} = Replace.firmware(app)
      assert fw.kept == [proto]
      assert fw.files[proto] == String.to_charlist(Path.join(consolidated, "#{proto}.beam"))
    end
  end

  describe "select/5" do
    setup %{tmp_dir: dir} do
      [a] = names(1)
      app = :"replace_t_sel_#{System.unique_integer([:positive])}"
      p = ReplaceFixture.pair(dir, app, "1.0.0", [source(a)], firmware: :full)
      ebin = String.to_charlist(Path.join(p.firmware, "ebin"))
      true = :code.add_patha(ebin)
      on_exit(fn -> :code.del_path(ebin) end)
      {:ok, fw} = Replace.firmware(app)
      %{app: app, fw: fw, env: DeviceFixture.env(present: %{app => "1.0.0"})}
    end

    test ":no leaves requests alone and selects nothing", %{app: app, env: env} do
      requests = [{app, nil}, {:other, "~> 1.0"}]

      assert Replace.select(requests, env, %{}, :no, self()) ==
               {:ok, %{requests: requests, replace: %{}, kept: []}}
    end

    test "a firmware app is pinned to its own version and selected", %{
      app: app,
      env: env,
      fw: fw
    } do
      for req <- [nil, "1.0.0", "~> 1.0"] do
        assert Replace.select([{app, req}, {:other, nil}], env, %{}, :yes, self()) ==
                 {:ok,
                  %{requests: [{app, "1.0.0"}, {:other, nil}], replace: %{app => fw}, kept: []}}
      end
    end

    test "a version Version cannot read matches itself exactly", %{tmp_dir: dir} do
      [a] = names(1)
      app = :"replace_t_sel_#{System.unique_integer([:positive])}"
      p = ReplaceFixture.pair(Path.join(dir, "v"), app, "2.5", [source(a)], firmware: :full)
      ebin = String.to_charlist(Path.join(p.firmware, "ebin"))
      true = :code.add_patha(ebin)
      on_exit(fn -> :code.del_path(ebin) end)
      env = DeviceFixture.env(present: %{app => "2.5"})

      assert {:ok, %{requests: [{^app, "2.5"}], replace: %{^app => %{vsn: "2.5"}}}} =
               Replace.select([{app, "2.5"}], env, %{}, :yes, self())

      assert Replace.select([{app, "2.6"}], env, %{}, :yes, self()) ==
               {:error, {:already_present, app, "2.5"}}
    end

    test "another version is already_present", %{app: app, env: env} do
      for req <- ["2.0.0", "~> 2.0"] do
        assert Replace.select([{app, req}], env, %{}, :yes, self()) ==
                 {:error, {:already_present, app, "1.0.0"}}
      end
    end

    test "an app this VM loaded from the store (active) is left to the plan", %{
      app: app,
      env: env
    } do
      assert Replace.select([{app, nil}], env, %{app => "1.0.0"}, :yes, self()) ==
               {:ok, %{requests: [{app, nil}], replace: %{}, kept: []}}
    end

    test "a protected app is refused", %{env: env} do
      assert {:error, {:replace_protected, :logger, :elixir}} =
               Replace.select([{:logger, nil}], env, %{}, :yes, self())
    end

    test "a chunk keep goes to kept and out of requests", %{app: app, env: env} do
      assert Replace.select([{app, nil}, {:other, nil}], env, %{}, :missing_docs, self()) ==
               {:ok, %{requests: [{:other, nil}], replace: %{}, kept: [app]}}
    end
  end

  describe "summary/1" do
    test "counts per class" do
      assert Replace.summary(%{A => :stripped, B => :stripped, C => :same}) ==
               "stripped 2, same 1"

      assert Replace.summary(%{}) == ""
    end
  end

  defp fw() do
    %{
      app: :a,
      vsn: "1.0.0",
      lib_dir: "/fw/a-1.0.0",
      modules: [A, B],
      files: %{A => ~c"/fw/a-1.0.0/ebin/Elixir.A.beam", B => ~c"/fw/a-1.0.0/ebin/Elixir.B.beam"},
      kept: []
    }
  end
end
