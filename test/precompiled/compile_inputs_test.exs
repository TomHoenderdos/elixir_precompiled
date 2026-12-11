# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.CompileInputsTest do
  use ExUnit.Case, async: false

  alias Precompiled.CompileInputs

  @name "PRECOMPILED_TEST_COMPILE_INPUT"

  defp rec(term),
    do: term |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)

  setup do
    on_exit(fn -> System.delete_env(@name) end)
  end

  # The end-to-end shape of `GITHUB_ACTIONS=true mix deps.loadpaths`: the
  # host check reads the running VM's environment.
  test "the host check reads the real environment" do
    items = [%{"kind" => "env", "name" => @name, "value" => rec(:error), "set_by" => "host"}]
    assert :ok = CompileInputs.host(items, &System.get_env/1)

    System.put_env(@name, "true")

    assert {:miss, %{code: :env_differs, args: [@name]}} =
             CompileInputs.host(items, &System.get_env/1)
  end

  test "no field is no rule" do
    assert :ok = CompileInputs.host(nil, fn _ -> raise "never called" end)
    assert :ok = CompileInputs.device(nil)
  end

  describe "probe items (0.10.0)" do
    @probe %{"kind" => "probe", "of" => "app", "name" => "poison", "answer" => "absent"}

    test "the host check asks the order's probe fun, and without one cannot tell" do
      seen = self()

      ok = fn item ->
        send(seen, {:asked, item})
        :ok
      end

      assert :ok = CompileInputs.host([@probe], fn _ -> nil end, %{probe: ok, compile_order: nil})
      assert_received {:asked, @probe}

      assert {:miss, %{code: :probe_unknown, args: ["poison"]}} =
               CompileInputs.host([@probe], fn _ -> nil end)
    end

    test "a device cannot check its project: a miss that says so" do
      assert {:miss, %{code: :probe_unknown, args: ["poison"], text: text}} =
               CompileInputs.device([@probe])

      assert text =~ "a device cannot check"
    end
  end

  describe "on a device" do
    defp env_item(value),
      do: %{"kind" => "env", "name" => @name, "value" => value, "set_by" => "host"}

    defp dev_order(default, seen \\ rec({:ok, 1})),
      do: %{
        "kind" => "config_order",
        "app" => "a",
        "path" => ["k"],
        "reader" => "r",
        "default" => default,
        "seen" => seen
      }

    test "an env item recorded unset is accepted, whatever this VM's environment holds" do
      assert :ok = CompileInputs.device([env_item(rec(:error))])

      System.put_env(@name, "here")
      assert :ok = CompileInputs.device([env_item(rec(:error))])
    end

    test "an env item recorded set misses with env_set_at_build, naming only the variable" do
      assert {:miss, %{code: :env_set_at_build, args: [@name]}} =
               CompileInputs.device([env_item(rec({:ok, "builder-value"}))])

      System.put_env(@name, "builder-value")

      assert {:miss, %{code: :env_set_at_build, args: [@name]}} =
               CompileInputs.device([env_item(rec({:ok, "builder-value"}))])
    end

    test "a config_order item misses unless the caller can decide it" do
      item = dev_order(rec(:error))

      assert {:miss, %{code: :config_order_differs, args: ["a", "k"]}} =
               CompileInputs.device([item])

      assert {:miss, %{code: :config_order_differs, args: ["a", "k"]}} =
               CompileInputs.device([item], fn _ -> false end)

      assert :ok = CompileInputs.device([item], fn ^item -> true end)
    end

    test "decidable config_order items become compile_env items with the value seen" do
      seen = rec({:ok, 1})
      yes = dev_order(rec(:error), seen)
      no = %{dev_order(rec({:ok, 2}), seen) | "app" => "b"}
      decidable? = &CompileInputs.no_default?(&1["default"])

      assert [%{"app" => "a", "path" => ["k"], "value" => ^seen}] =
               CompileInputs.as_compile_env([env_item(rec(:error)), yes, no], decidable?)

      assert [] = CompileInputs.as_compile_env(nil, decidable?)
      assert [] = CompileInputs.as_compile_env([%{yes | "seen" => 1}], decidable?)
    end

    test "a config_order item missing a field is malformed, and never a compile_env item" do
      decidable? = fn _ -> true end

      for bad <- [
            Map.delete(dev_order(rec(:error)), "default"),
            %{dev_order(rec(:error)) | "reader" => 1}
          ] do
        assert {:miss, %{code: :malformed_entry}} = CompileInputs.device([bad], decidable?)
        assert [] = CompileInputs.as_compile_env([bad], decidable?)
      end
    end

    test "a decidable config_order item with an unrecordable seen value misses" do
      item = dev_order(rec(:error), "unrecordable")

      assert {:miss, %{code: :config_order_differs, args: ["a", "k"]}} =
               CompileInputs.device([item], fn _ -> true end)

      assert [] = CompileInputs.as_compile_env([item], fn _ -> true end)
    end

    test "no_default? holds only for a recorded unset default" do
      assert CompileInputs.no_default?(rec(:error))
      refute CompileInputs.no_default?(rec({:ok, 1}))
      refute CompileInputs.no_default?("unrecordable")
      refute CompileInputs.no_default?(nil)
    end
  end

  describe "config_order on the host" do
    alias Precompiled.CompileOrder

    defp mdep(app, children \\ []),
      do: %Mix.Dep{
        app: app,
        deps: Enum.map(children, &%Mix.Dep{app: &1}),
        manager: :mix,
        opts: []
      }

    defp order_item(default, seen) do
      %{
        "kind" => "config_order",
        "app" => "a",
        "path" => ["k"],
        "reader" => "r",
        "default" => default,
        "seen" => seen
      }
    end

    defp octx(deps, config \\ fn _, _ -> :error end, count \\ nil),
      do: %{compile_order: CompileOrder.from_deps(deps, count), user_config: config}

    defp check(item, octx), do: CompileInputs.host([item], fn _ -> nil end, octx)

    @differs {:miss, %{code: :config_order_differs, args: ["a", "k"]}}

    test "app compiled before R: R saw the default, a hit" do
      assert :ok = check(order_item(rec({:ok, 1}), rec({:ok, 1})), octx([mdep(:a), mdep(:r)]))
    end

    test "app compiled after R: R would see unset, a miss unless it saw unset" do
      assert @differs =
               check(order_item(rec({:ok, 1}), rec({:ok, 1})), octx([mdep(:r), mdep(:a)]))

      assert :ok = check(order_item(rec({:ok, 1}), rec(:error)), octx([mdep(:r), mdep(:a)]))
    end

    # Mix.install/2's config_path: could not be read: whatever the order
    # says, the reader may see anything.
    test "unreadable user config misses every item" do
      unreadable = fn _, _ -> :unreadable end

      for {deps, seen} <- [{[mdep(:a), mdep(:r)], rec({:ok, 1})}, {[mdep(:r)], rec(:error)}] do
        assert @differs = check(order_item(rec({:ok, 1}), seen), octx(deps, unreadable))
      end
    end

    test "the user's config wins over the order, by value" do
      after_r = [mdep(:r), mdep(:a)]

      assert :ok =
               check(
                 order_item(rec({:ok, 1}), rec({:ok, 1})),
                 octx(after_r, fn "a", "k" -> {:ok, 1} end)
               )

      assert @differs =
               check(
                 order_item(rec({:ok, 1}), rec({:ok, 1})),
                 octx(after_r, fn _, _ -> {:ok, 2} end)
               )
    end

    # A float is not its integer: 1 against 1.0 is a miss, by the default
    # and by the user's config alike.
    test "1 against 1.0 misses, from the default and from the user's config" do
      before_r = [mdep(:a), mdep(:r)]
      assert @differs = check(order_item(rec({:ok, 1}), rec({:ok, 1.0})), octx(before_r))
      assert @differs = check(order_item(rec({:ok, 1.0}), rec({:ok, 1})), octx(before_r))

      assert @differs =
               check(
                 order_item(rec({:ok, 1}), rec({:ok, 1})),
                 octx([mdep(:r), mdep(:a)], fn "a", "k" -> {:ok, 1.0} end)
               )

      assert @differs =
               check(
                 order_item(rec({:ok, %{k: 1}}), rec({:ok, %{k: 1.0}})),
                 octx(before_r)
               )
    end

    test "an app loaded here stands only without a .app default" do
      loaded = fn _, _ -> {:loaded, {:ok, 1}} end

      assert :ok =
               check(order_item(rec(:error), rec({:ok, 1})), octx([mdep(:r), mdep(:a)], loaded))

      assert @differs =
               check(order_item(rec({:ok, 1}), rec({:ok, 1})), octx([mdep(:a), mdep(:r)], loaded))
    end

    test "R not in the lock: a miss" do
      assert @differs = check(order_item(rec({:ok, 1}), rec({:ok, 1})), octx([mdep(:a)]))
      assert @differs = check(order_item(rec({:ok, 1}), rec(:error)), octx([mdep(:a)]))
    end

    # An app the project does not depend on never loads here: R reads it
    # unset, and the .app default (unrecordable when the app was outside
    # the build's closure, e.g. phoenix_view) is never needed.
    test "app not in the lock: expected unset, compared, not a miss of its own" do
      assert :ok = check(order_item(rec({:ok, 1}), rec(:error)), octx([mdep(:r)]))
      assert :ok = check(order_item("unrecordable", rec(:error)), octx([mdep(:r)]))
      assert @differs = check(order_item(rec({:ok, 1}), rec({:ok, 1})), octx([mdep(:r)]))
      assert @differs = check(order_item("unrecordable", rec({:ok, 1})), octx([mdep(:r)]))
    end

    test "a partitioned order: an app not in the lock is still unset" do
      item = %{order_item("unrecordable", rec(:error)) | "app" => "precompiled_no_such_view"}
      assert :ok = check(item, octx([mdep(:r)], fn _, _ -> :error end, "2"))

      set = %{order_item("unrecordable", rec({:ok, 1})) | "app" => "precompiled_no_such_view"}

      assert {:miss, %{code: :config_order_differs}} =
               check(set, octx([mdep(:r)], fn _, _ -> :error end, "2"))
    end

    test "an ambiguous order, or none, is a miss" do
      item = order_item(rec({:ok, 1}), rec({:ok, 1}))
      assert @differs = check(item, octx([mdep(:a), mdep(:r)], fn _, _ -> :error end, "4"))
      assert @differs = CompileInputs.host([item], fn _ -> nil end)
    end

    test "an unrecordable value is a miss where it is needed, and values are never in the text" do
      assert @differs =
               check(order_item("unrecordable", rec({:ok, 1})), octx([mdep(:a), mdep(:r)]))

      assert :ok = check(order_item("unrecordable", rec(:error)), octx([mdep(:r), mdep(:a)]))

      assert @differs =
               check(order_item(rec({:ok, 1}), "unrecordable"), octx([mdep(:a), mdep(:r)]))

      item = order_item(rec({:ok, "builder-value"}), rec({:ok, "builder-value"}))

      assert {:miss, %{text: text}} =
               check(item, octx([mdep(:r), mdep(:a)], fn _, _ -> {:ok, "user-secret-123"} end))

      assert text == "compile-time config a k would differ in this project"
    end

    test "user_config reads config for an unloaded app, and says when the app is loaded" do
      assert CompileInputs.user_config("precompiled_no_such_app_x", "k") == :error
      Application.put_env(:precompiled_cfg_test_app, :k, 1)
      on_exit(fn -> Application.delete_env(:precompiled_cfg_test_app, :k) end)
      assert CompileInputs.user_config("precompiled_cfg_test_app", "k") == {:ok, 1}
      assert {:loaded, _} = CompileInputs.user_config("logger", "level")
    end

    test "a list misses on its first differing item, after a matching one" do
      matching = order_item(rec({:ok, 1}), rec({:ok, 1}))
      differing = %{order_item(rec({:ok, 1}), rec({:ok, 1})) | "app" => "b", "path" => ["j"]}
      # a is compiled before r, b after it: r saw a's default, not b's.
      ctx = octx([mdep(:a), mdep(:r), mdep(:b)])

      assert :ok = CompileInputs.host([matching], fn _ -> nil end, ctx)

      assert {:miss, %{code: :config_order_differs, args: ["b", "j"]}} =
               CompileInputs.host([matching, differing], fn _ -> nil end, ctx)
    end
  end

  describe "recorded values are decoded only by SafeTerm" do
    # Large enough that term_to_binary does compress it.
    @big String.duplicate("a", 4096)

    defp compressed(term),
      do: term |> :erlang.term_to_binary(compressed: 9) |> Base.url_encode64(padding: false)

    defp trailing(term),
      do:
        (:erlang.term_to_binary(term, [:deterministic]) <> <<0>>)
        |> Base.url_encode64(padding: false)

    test "a compressed value never decodes" do
      bin = :erlang.term_to_binary({:ok, @big}, compressed: 9)
      assert <<131, 80, _::binary>> = bin

      env = fn value ->
        [%{"kind" => "env", "name" => @name, "value" => value, "set_by" => "host"}]
      end

      System.put_env(@name, @big)
      assert :ok = CompileInputs.host(env.(rec({:ok, @big})), &System.get_env/1)

      assert {:miss, %{code: :env_differs}} =
               CompileInputs.host(env.(compressed({:ok, @big})), &System.get_env/1)

      octx = %{
        compile_order: Precompiled.CompileOrder.from_deps([mdep(:r), mdep(:a)], nil),
        user_config: fn _, _ -> {:ok, @big} end
      }

      assert :ok =
               CompileInputs.host(
                 [order_item(rec(:error), rec({:ok, @big}))],
                 fn _ -> nil end,
                 octx
               )

      assert {:miss, %{code: :config_order_differs}} =
               CompileInputs.host(
                 [order_item(rec(:error), compressed({:ok, @big}))],
                 fn _ -> nil end,
                 octx
               )
    end

    test "a value with bytes after the term never decodes" do
      env = fn value ->
        [%{"kind" => "env", "name" => @name, "value" => value, "set_by" => "host"}]
      end

      assert :ok = CompileInputs.host(env.(rec(:error)), fn _ -> nil end)

      assert {:miss, %{code: :env_differs}} =
               CompileInputs.host(env.(trailing(:error)), fn _ -> nil end)

      octx = %{
        compile_order: Precompiled.CompileOrder.from_deps([mdep(:a), mdep(:r)], nil),
        user_config: fn _, _ -> :error end
      }

      assert :ok =
               CompileInputs.host(
                 [order_item(rec({:ok, 1}), rec({:ok, 1}))],
                 fn _ -> nil end,
                 octx
               )

      for item <- [
            order_item(rec({:ok, 1}), trailing({:ok, 1})),
            order_item(trailing({:ok, 1}), rec({:ok, 1}))
          ] do
        assert {:miss, %{code: :config_order_differs}} =
                 CompileInputs.host([item], fn _ -> nil end, octx)
      end
    end
  end

  describe "endian" do
    defp endian(value), do: %{"kind" => "endian", "value" => value}

    defp here_is(e), do: %{compile_order: nil, user_config: fn _, _ -> :error end, endian: e}

    defp none(_name), do: nil

    test "a build compiled on a machine of this byte order is a hit" do
      for e <- [:little, :big],
          do: assert(:ok = CompileInputs.host([endian(Atom.to_string(e))], &none/1, here_is(e)))
    end

    # nx compiled on a little-endian builder bakes little-endian float
    # layouts: a big-endian machine must compile it itself.
    test "a build compiled on a machine of the other byte order misses, naming both" do
      assert {:miss, %{code: :endian_differs, args: ["little", "big"], text: text}} =
               CompileInputs.host([endian("little")], &none/1, here_is(:big))

      assert text == "built on a little-endian machine, this one is big-endian"

      assert {:miss, %{code: :endian_differs, args: ["big", "little"]}} =
               CompileInputs.host([endian("big")], &none/1, here_is(:little))
    end

    test "without a byte order given, the running VM's is used" do
      here = Atom.to_string(System.endianness())
      other = if here == "little", do: "big", else: "little"
      assert :ok = CompileInputs.host([endian(here)], &none/1)
      assert {:miss, %{code: :endian_differs}} = CompileInputs.host([endian(other)], &none/1)
    end

    test "an item of any other shape is malformed" do
      for bad <- [
            endian("native"),
            endian("Little"),
            endian(:little),
            endian(nil),
            Map.delete(endian("little"), "value"),
            Map.put(endian("little"), "extra", 1)
          ] do
        assert {:miss, %{code: :malformed_entry}} =
                 CompileInputs.host([bad], &none/1, here_is(:little)),
               inspect(bad)

        assert {:miss, %{code: :malformed_entry}} = CompileInputs.device([bad]), inspect(bad)

        assert {:miss, %{code: :malformed_entry}} =
                 CompileInputs.device([bad], fn _ -> false end, %{nerves: true}),
               inspect(bad)
      end
    end

    # 1.0.0: every Nerves firmware is compiled on a little-endian machine
    # (official toolchains exist for x86_64 and aarch64 hosts only).
    test "a device running a Nerves system takes a little-endian item" do
      assert :ok = CompileInputs.device([endian("little")], fn _ -> false end, %{nerves: true})

      assert :ok =
               CompileInputs.device([endian("little")], fn _ -> false end, %{
                 nerves: true,
                 exact_release: false,
                 mix_target: "rpi3"
               })
    end

    # Any other release may have been built on a big-endian machine.
    test "a device not known to run a Nerves system misses on a little-endian item" do
      for firmware <- [%{}, %{nerves: false}, %{nerves: nil}, %{exact_release: true}] do
        assert {:miss, %{code: :endian_differs, args: ["little"], text: text}} =
                 CompileInputs.device([endian("little")], fn _ -> false end, firmware),
               inspect(firmware)

        assert text ==
                 "built on a little-endian machine; a device cannot check its firmware's build machine"
      end

      assert {:miss, %{code: :endian_differs, args: ["little"]}} =
               CompileInputs.device([endian("little")])
    end

    # No Nerves firmware is compiled on a big-endian machine.
    test "a device misses on a big-endian item, Nerves system or not" do
      for firmware <- [%{}, %{nerves: true}, %{nerves: false}] do
        assert {:miss, %{code: :endian_differs, args: ["big"], text: text}} =
                 CompileInputs.device([endian("big")], fn _ -> false end, firmware),
               inspect(firmware)

        assert text ==
                 "built on a big-endian machine; a device cannot check its firmware's build machine"
      end
    end

    test "the first differing item wins, as for every kind" do
      env = %{"kind" => "env", "name" => "X", "value" => "unrecordable", "set_by" => "host"}

      assert {:miss, %{code: :endian_differs}} =
               CompileInputs.host([endian("big"), env], &none/1, here_is(:little))
    end
  end

  describe "os_type" do
    defp os_type(family, name \\ nil) do
      item = %{"kind" => "os_type", "family" => family}
      if name, do: Map.put(item, "name", name), else: item
    end

    defp os_here(os), do: %{compile_order: nil, user_config: fn _, _ -> :error end, os_type: os}

    test "a build compiled on this OS type is a hit" do
      for {f, n} = os <- [{:unix, :linux}, {:unix, :darwin}, {:win32, :nt}] do
        assert :ok =
                 CompileInputs.host(
                   [os_type(Atom.to_string(f), Atom.to_string(n))],
                   &no_env/1,
                   os_here(os)
                 )
      end
    end

    # kino built on Linux: a macOS machine must compile it itself.
    test "the same family on another OS misses, naming both" do
      assert {:miss, %{code: :os_type_differs, args: ["unix:linux", "unix:darwin"], text: text}} =
               CompileInputs.host(
                 [os_type("unix", "linux")],
                 &no_env/1,
                 os_here({:unix, :darwin})
               )

      assert text == "built on unix:linux, this machine is unix:darwin"
    end

    test "another family misses" do
      assert {:miss, %{code: :os_type_differs, args: ["unix:linux", "win32:nt"]}} =
               CompileInputs.host([os_type("unix", "linux")], &no_env/1, os_here({:win32, :nt}))
    end

    # Only the family could reach the build (Elixir's File.rm_rf/1).
    test "an item without a name compares the family alone" do
      for os <- [{:unix, :linux}, {:unix, :darwin}, {:unix, :freebsd}] do
        assert :ok = CompileInputs.host([os_type("unix")], &no_env/1, os_here(os))
      end

      assert {:miss, %{code: :os_type_differs, args: ["unix", "win32"], text: text}} =
               CompileInputs.host([os_type("unix")], &no_env/1, os_here({:win32, :nt}))

      assert text == "built on unix, this machine is win32"
    end

    test "without an OS type given, the running VM's is used" do
      {f, n} = :os.type()
      here = os_type(Atom.to_string(f), Atom.to_string(n))
      assert :ok = CompileInputs.host([here], &no_env/1)

      assert {:miss, %{code: :os_type_differs}} =
               CompileInputs.host([%{here | "name" => "not_this_os"}], &no_env/1)
    end

    test "an item of any other shape is malformed" do
      for bad <- [
            os_type("Unix", "linux"),
            os_type("vxworks", "x"),
            os_type("unix", "Linux"),
            os_type("unix", "1linux"),
            os_type("unix", "linux\n"),
            os_type("unix", String.duplicate("a", 65)),
            %{"kind" => "os_type", "family" => :unix},
            %{"kind" => "os_type", "family" => "unix", "name" => :linux},
            %{"kind" => "os_type", "family" => "unix", "name" => ""},
            %{"kind" => "os_type", "family" => "unix", "name" => nil},
            %{"kind" => "os_type"},
            %{"kind" => "os_type", "value" => "unix:linux"},
            Map.put(os_type("unix", "linux"), "extra", 1),
            Map.put(os_type("unix"), "extra", 1),
            Map.delete(os_type("unix"), "kind")
          ] do
        assert {:miss, %{code: :malformed_entry}} =
                 CompileInputs.host([bad], &no_env/1, os_here({:unix, :linux})),
               inspect(bad)

        assert {:miss, %{code: :malformed_entry}} = CompileInputs.device([bad]), inspect(bad)

        assert {:miss, %{code: :malformed_entry}} =
                 CompileInputs.device([bad], fn _ -> false end, %{nerves: true}),
               inspect(bad)
      end
    end

    # 0.10.4: every Nerves firmware is compiled on a unix-family machine
    # (official toolchains exist for linux and darwin hosts only; Windows
    # builds run in WSL2, which reads unix:linux).
    test "a device running a Nerves system takes a family-only unix item" do
      assert :ok = CompileInputs.device([os_type("unix")], fn _ -> false end, %{nerves: true})

      assert :ok =
               CompileInputs.device([os_type("unix")], fn _ -> false end, %{
                 nerves: true,
                 exact_release: false,
                 mix_target: "rpi3"
               })
    end

    # Any other release may have been built on native Windows.
    test "a device not known to run a Nerves system misses on a family-only unix item" do
      for firmware <- [%{}, %{nerves: false}, %{nerves: nil}, %{exact_release: true}] do
        assert {:miss, %{code: :os_type_differs, args: ["unix"]}} =
                 CompileInputs.device([os_type("unix")], fn _ -> false end, firmware),
               inspect(firmware)
      end

      assert {:miss, %{code: :os_type_differs}} = CompileInputs.device([os_type("unix")])
    end

    # The firmware was compiled on some machine the device cannot name.
    test "a device misses on an os_type item with a name, or of the win32 family" do
      for {item, shown} <- [
            {os_type("unix", "linux"), "unix:linux"},
            {os_type("unix", "darwin"), "unix:darwin"},
            {os_type("win32", "nt"), "win32:nt"},
            {os_type("win32"), "win32"}
          ] do
        assert {:miss, %{code: :os_type_differs, args: [^shown], text: text}} =
                 CompileInputs.device([item], fn _ -> false end, %{nerves: true})

        assert text == "built on #{shown}; a device cannot check its firmware's build machine"
      end
    end

    test "the first differing item wins, as for every kind" do
      env = %{"kind" => "env", "name" => "X", "value" => "unrecordable", "set_by" => "host"}

      assert {:miss, %{code: :os_type_differs}} =
               CompileInputs.host(
                 [os_type("win32", "nt"), env],
                 &no_env/1,
                 os_here({:unix, :linux})
               )
    end
  end

  describe "platform_define" do
    @linux28 "28.1.1-x86_64-pc-linux-gnu-64"
    @mac29 "29.1.1-aarch64-apple-darwin25.0.0-64"

    defp pd(regex, matched),
      do: %{"kind" => "platform_define", "regex" => regex, "matched" => matched}

    defp arch(a), do: %{compile_order: nil, user_config: fn _, _ -> :error end, rebar3_arch: a}
    defp no_env(_name), do: nil

    test "hackney's R14, recorded unmatched, is a hit on OTP 28 Linux and OTP 29 macOS" do
      for a <- [@linux28, @mac29],
          do: assert(:ok = CompileInputs.host([pd("R14", false)], &no_env/1, arch(a)))
    end

    test "a verdict that differs here misses, naming the regex and no part of the arch string" do
      assert {:miss, %{code: :platform_define_differs, args: ["R14"], text: text}} =
               CompileInputs.host([pd("R14", true)], &no_env/1, arch(@linux28))

      assert text =~ ~s("R14")
      refute text =~ "linux"

      assert {:miss, %{code: :platform_define_differs}} =
               CompileInputs.host([pd("darwin", true)], &no_env/1, arch(@linux28))

      assert :ok = CompileInputs.host([pd("darwin", true)], &no_env/1, arch(@mac29))
      assert :ok = CompileInputs.host([pd("^[0-9]+", true)], &no_env/1, arch(@linux28))
    end

    test "a regex this client cannot evaluate misses whatever was recorded" do
      for matched <- [true, false] do
        assert {:miss, %{code: :platform_define_differs, args: ["?"]}} =
                 CompileInputs.host([pd("(", matched)], &no_env/1, arch(@linux28))
      end
    end

    test "an item of any other shape is malformed" do
      for bad <- [
            pd("R14", "false"),
            pd(14, false),
            Map.delete(pd("R14", false), "matched"),
            Map.delete(pd("R14", false), "regex")
          ] do
        assert {:miss, %{code: :malformed_entry}} =
                 CompileInputs.host([bad], &no_env/1, arch(@linux28))

        assert {:miss, %{code: :malformed_entry}} = CompileInputs.device([bad])
      end
    end

    test "without an arch given, the running VM's is used" do
      here = Precompiled.Rebar3Arch.arch()
      assert :ok = CompileInputs.host([pd("^" <> Regex.escape(here) <> "$", true)], &no_env/1)

      assert {:miss, _} =
               CompileInputs.host([pd("^" <> Regex.escape(here) <> "$", false)], &no_env/1)
    end

    # A device has no build machine of its firmware to compare with: the
    # firmware may have been compiled where the regex decides otherwise.
    test "a device misses on a platform_define item whatever its verdict" do
      for item <- [pd("R14", true), pd("R14", false), pd("(", true)] do
        assert {:miss, %{code: :platform_define_differs, args: [_]}} =
                 CompileInputs.device([item])
      end
    end
  end

  # A firmware build's read of a variable holding where the Nerves toolchain
  # or system lives (judge revision 17): circuits_i2c's mix.exs reads
  # CROSSCOMPILE, which Nerves sets to <NERVES_TOOLCHAIN>/bin/<tuple>.
  describe "set_by nerves" do
    @tuple "/bin/aarch64-nerves-linux-gnu"
    @cross %{
      "kind" => "env",
      "name" => "CROSSCOMPILE",
      "set_by" => "nerves",
      "value" => [%{"root" => "NERVES_TOOLCHAIN"}, @tuple]
    }

    defp nerves_env(vars), do: &Map.get(vars, &1)

    @mine "/Users/me/.nerves/artifacts/nerves_toolchain_aarch64_nerves_linux_gnu-15.3.1"

    test "this project's value cut at its own toolchain path is the build's: a hit" do
      env = nerves_env(%{"CROSSCOMPILE" => @mine <> @tuple, "NERVES_TOOLCHAIN" => @mine})
      assert :ok = CompileInputs.host([@cross], env)
    end

    test "a value that differs once cut misses with env_differs, naming only the variable" do
      for vars <- [
            # another toolchain tuple
            %{
              "CROSSCOMPILE" => @mine <> "/bin/arm-nerves-linux-gnueabihf",
              "NERVES_TOOLCHAIN" => @mine
            },
            # the variable unset (no Nerves env)
            %{"NERVES_TOOLCHAIN" => @mine},
            # the toolchain path unknown here: nothing is cut
            %{"CROSSCOMPILE" => @mine <> @tuple},
            # a toolchain path the value does not start with
            %{"CROSSCOMPILE" => "/opt/other" <> @tuple, "NERVES_TOOLCHAIN" => @mine}
          ] do
        assert {:miss, %{code: :env_differs, args: ["CROSSCOMPILE"], text: text}} =
                 CompileInputs.host([@cross], nerves_env(vars)),
               inspect(vars)

        refute text =~ @mine
      end
    end

    test "both roots, each cut where it occurs" do
      item = %{
        @cross
        | "name" => "CFLAGS",
          "value" => [
            "-I",
            %{"root" => "NERVES_SYSTEM"},
            "/usr -B",
            %{"root" => "NERVES_TOOLCHAIN"}
          ]
      }

      vars = %{
        "CFLAGS" => "-I/s/sys-2/usr -B/t/tc-15",
        "NERVES_SYSTEM" => "/s/sys-2",
        "NERVES_TOOLCHAIN" => "/t/tc-15"
      }

      assert :ok = CompileInputs.host([item], nerves_env(vars))

      assert {:miss, %{code: :env_differs}} =
               CompileInputs.host([item], nerves_env(%{vars | "CFLAGS" => "-I/s/sys-2/usr -O2"}))
    end

    test "split/2 cuts leftmost first, the longer root first where two start" do
      assert CompileInputs.split("/n/t/x", [{"NERVES_SYSTEM", "/n"}, {"NERVES_TOOLCHAIN", "/n/t"}]) ==
               [%{"root" => "NERVES_TOOLCHAIN"}, "/x"]

      assert CompileInputs.split("a/r/b/r", [{"NERVES_SYSTEM", "/r"}]) ==
               ["a", %{"root" => "NERVES_SYSTEM"}, "/b", %{"root" => "NERVES_SYSTEM"}]

      assert CompileInputs.split("/usr", [{"NERVES_SYSTEM", ""}]) == ["/usr"]
    end

    test "a value that is not one canonical cut is malformed" do
      for value <- [
            [],
            [@tuple],
            "/opt/tc" <> @tuple,
            [%{"root" => "HOME"}, @tuple],
            [%{"root" => "NERVES_TOOLCHAIN"}, ""],
            [%{"root" => "NERVES_TOOLCHAIN"}, "/bin", "/gcc"],
            [%{"root" => "NERVES_TOOLCHAIN", "x" => 1}]
          ] do
        bad = %{@cross | "value" => value}

        assert {:miss, %{code: :malformed_entry}} =
                 CompileInputs.host([bad], nerves_env(%{})),
               inspect(value)

        assert {:miss, %{code: :malformed_entry}} = CompileInputs.device([bad]), inspect(value)
      end

      assert {:miss, %{code: :malformed_entry}} =
               CompileInputs.host([Map.put(@cross, "extra", 1)], nerves_env(%{}))
    end

    # The firmware's build environment is not on the device.
    test "a device misses with env_set_at_build" do
      assert {:miss, %{code: :env_set_at_build, args: ["CROSSCOMPILE"]}} =
               CompileInputs.device([@cross])
    end

    defp undecidable(_item), do: false

    # 0.10.4: Nerves sets CROSSCOMPILE to <NERVES_TOOLCHAIN>/bin/<tuple>, the
    # tuple named by the toolchain the system release pins. The device's
    # firmware compile, at the build's exact system release, sees that
    # value too.
    test "a device takes the canonical CROSSCOMPILE at the build's exact system release" do
      for tuple <- [
            "aarch64-nerves-linux-gnu",
            "armv7-nerves-linux-gnueabihf",
            "armv6-nerves-linux-gnueabihf"
          ] do
        item = %{@cross | "value" => [%{"root" => "NERVES_TOOLCHAIN"}, "/bin/" <> tuple]}
        assert :ok = CompileInputs.device([item], &undecidable/1, %{exact_release: true})
      end
    end

    test "on a device, CROSSCOMPILE at another or an unknown release still misses" do
      for firmware <- [
            %{exact_release: false},
            %{},
            %{exact_release: nil},
            %{exact_release: "true"},
            %{mix_target: "rpi3"}
          ] do
        assert {:miss, %{code: :env_set_at_build, args: ["CROSSCOMPILE"]}} =
                 CompileInputs.device([@cross], &undecidable/1, firmware),
               inspect(firmware)
      end
    end

    # Only CROSSCOMPILE's value follows from the system release alone: PATH
    # holds the builder's own PATH, CFLAGS each Nerves package's flags.
    test "on a device, any other set_by nerves variable misses at the exact release" do
      for {name, value} <- [
            {"CFLAGS", ["-I", %{"root" => "NERVES_SYSTEM"}, "/usr"]},
            {"PATH", [%{"root" => "NERVES_TOOLCHAIN"}, "/bin:/usr/bin:/bin"]},
            {"CC", [%{"root" => "NERVES_TOOLCHAIN"}, @tuple <> "-gcc"]},
            {"REBAR_TARGET_ARCH", [%{"root" => "NERVES_TOOLCHAIN"}, @tuple]},
            {"crosscompile", [%{"root" => "NERVES_TOOLCHAIN"}, @tuple]},
            {"CROSSCOMPILER", [%{"root" => "NERVES_TOOLCHAIN"}, @tuple]}
          ] do
        item = %{@cross | "name" => name, "value" => value}

        assert {:miss, %{code: :env_set_at_build, args: [^name]}} =
                 CompileInputs.device([item], &undecidable/1, %{exact_release: true}),
               name
      end
    end

    test "on a device, CROSSCOMPILE in any other shape misses at the exact release" do
      tc = %{"root" => "NERVES_TOOLCHAIN"}

      for value <- [
            [%{"root" => "NERVES_SYSTEM"}, @tuple],
            [tc, "/bin/x", tc],
            ["/opt", tc, "/bin/x"],
            [tc],
            [tc, "/bin/"],
            [tc, "/bin/a/b"],
            [tc, "/bin/x:/usr/bin"],
            [tc, "/bin/x y"],
            [tc, "/bin/x\n"],
            [tc, "/bin/.."],
            [tc, "/bin/-x"],
            [tc, "/bin/" <> String.duplicate("a", 65)],
            [tc, "/usr/bin/x"],
            [tc, "bin/x"],
            [tc, "/bin/ü"]
          ] do
        item = %{@cross | "value" => value}

        assert {:miss, %{code: :env_set_at_build, args: ["CROSSCOMPILE"]}} =
                 CompileInputs.device([item], &undecidable/1, %{exact_release: true}),
               inspect(value)
      end

      # The longest tuple taken: 64 bytes.
      item = %{@cross | "value" => [tc, "/bin/" <> String.duplicate("a", 64)]}
      assert :ok = CompileInputs.device([item], &undecidable/1, %{exact_release: true})
    end

    test "on a device, a malformed set_by nerves item stays malformed at the exact release" do
      for bad <- [
            %{@cross | "value" => []},
            %{@cross | "value" => "/opt/tc" <> @tuple},
            %{@cross | "value" => [%{"root" => "NERVES_TOOLCHAIN", "x" => 1}, @tuple]},
            %{@cross | "value" => [%{"root" => "NERVES_TOOLCHAIN"}, "/bin", "/gcc"]},
            %{@cross | "name" => 1},
            Map.put(@cross, "extra", 1)
          ] do
        assert {:miss, %{code: :malformed_entry}} =
                 CompileInputs.device([bad], &undecidable/1, %{exact_release: true}),
               inspect(bad)
      end
    end
  end

  describe "mix_target" do
    defp target(t), do: %{"kind" => "mix_target", "value" => t}
    defp targets(t), do: %{compile_order: nil, user_config: fn _, _ -> :error end, mix_target: t}

    test "the project's own target is a hit, any other a miss naming both" do
      assert :ok = CompileInputs.host([target("rpi4")], &none/1, targets("rpi4"))

      assert {:miss, %{code: :rule8_target, args: ["rpi4", "rpi5"]}} =
               CompileInputs.host([target("rpi4")], &none/1, targets("rpi5"))

      # No target given is the host's.
      assert {:miss, %{code: :rule8_target, args: ["rpi4", "host"]}} =
               CompileInputs.host([target("rpi4")], &none/1)
    end

    test "a device cannot check its firmware's MIX_TARGET: a miss" do
      assert {:miss, %{code: :rule8_target, args: ["rpi4", _]}} =
               CompileInputs.device([target("rpi4")])
    end

    defp no_order(_item), do: false

    # 0.10.4: the target the firmware was built for (Device.Env reads it
    # from the firmware's own nerves_runtime) is the one the package's
    # compile in that firmware reads.
    test "a device takes the item when its firmware was built for that target" do
      assert :ok = CompileInputs.device([target("rpi3")], &no_order/1, %{mix_target: "rpi3"})

      assert :ok =
               CompileInputs.device([target("rpi3")], &no_order/1, %{
                 mix_target: "rpi3",
                 exact_release: false
               })
    end

    test "a device whose firmware was built for another target misses, naming both" do
      for running <- ["my_rpi3", "rpi4", "host", "RPI3"] do
        assert {:miss, %{code: :rule8_target, args: ["rpi3", ^running], text: text}} =
                 CompileInputs.device([target("rpi3")], &no_order/1, %{mix_target: running})

        assert text ==
                 "reads Mix.target() at compile time; built for target rpi3, " <>
                   "the firmware's target is #{running}"
      end
    end

    test "a device that does not know its firmware's target misses as before" do
      for firmware <- [
            %{},
            %{mix_target: nil},
            %{mix_target: ""},
            %{mix_target: :rpi3},
            %{exact_release: true}
          ] do
        assert {:miss, %{code: :rule8_target, args: ["rpi3", "unknown"], text: text}} =
                 CompileInputs.device([target("rpi3")], &no_order/1, firmware),
               inspect(firmware)

        assert text =~ "a device cannot check its firmware's"
      end
    end

    test "an item of any other shape is malformed" do
      for bad <- [target(""), target(:rpi4), target(nil), Map.put(target("rpi4"), "x", 1)] do
        assert {:miss, %{code: :malformed_entry}} =
                 CompileInputs.host([bad], &none/1, targets("rpi4")),
               inspect(bad)

        assert {:miss, %{code: :malformed_entry}} = CompileInputs.device([bad]), inspect(bad)

        assert {:miss, %{code: :malformed_entry}} =
                 CompileInputs.device([bad], &no_order/1, %{mix_target: "rpi4"}),
               inspect(bad)
      end
    end

    # Unknown kinds stay malformed whatever the device knows: an older
    # client's reading of a future kind.
    test "an item of an unknown kind is malformed on a device that knows its firmware" do
      firmware = %{mix_target: "rpi3", exact_release: true}

      for bad <- [%{"kind" => "nope"}, %{"kind" => "mix_targets", "value" => "rpi3"}, %{}] do
        assert {:miss, %{code: :malformed_entry}} =
                 CompileInputs.device([bad], &no_order/1, firmware),
               inspect(bad)
      end
    end
  end

  describe "config_all" do
    defp all_item(app, entries),
      do: %{"kind" => "config_all", "app" => app, "entries" => entries}

    defp entry(key, value), do: %{"key" => key, "value" => rec({:ok, value})}

    defp config_of(config),
      do: %{compile_order: nil, user_config: fn _, _ -> :error end, user_config_all: config}

    test "the same whole config is a hit, an empty one included" do
      item = all_item("tz", [entry("data_dir", "/d"), entry("reject_periods_before_year", 1990)])
      here = fn "tz" -> {:ok, %{"data_dir" => "/d", "reject_periods_before_year" => 1990}} end
      assert :ok = CompileInputs.host([item], &none/1, config_of(here))

      assert :ok =
               CompileInputs.host(
                 [all_item("tz", [])],
                 &none/1,
                 config_of(fn _ -> {:ok, %{}} end)
               )
    end

    # An integer and a float compare equal with `==` but compile to other
    # code (review S5 S3).
    test "1 against 1.0 misses, at the top level and nested" do
      for {recorded, here} <- [{1, 1.0}, {1.0, 1}, {[x: 1], [x: 1.0]}, {%{k: 1}, %{k: 1.0}}] do
        item = all_item("tz", [entry("k", recorded)])

        assert {:miss, %{code: :config_all_differs}} =
                 CompileInputs.host(
                   [item],
                   &none/1,
                   config_of(fn "tz" -> {:ok, %{"k" => here}} end)
                 ),
               inspect({recorded, here})
      end
    end

    test "a key more, a key less or another value misses, naming the app" do
      item = all_item("tz", [entry("data_dir", "/d")])

      for here <- [
            %{},
            %{"data_dir" => "/d", "http_client" => Tz.HTTP},
            %{"data_dir" => "/elsewhere"}
          ] do
        assert {:miss, %{code: :config_all_differs, args: ["tz"], text: text}} =
                 CompileInputs.host([item], &none/1, config_of(fn "tz" -> {:ok, here} end)),
               inspect(here)

        assert text == "built with a different compile-time config of tz"
      end
    end

    test "a config this client cannot read whole misses" do
      item = all_item("tz", [])

      assert {:miss, %{code: :config_all_differs}} =
               CompileInputs.host([item], &none/1, config_of(fn _ -> :unknown end))
    end

    test "an unrecordable value never matches" do
      item = all_item("tz", [%{"key" => "k", "value" => "unrecordable"}])

      assert {:miss, %{code: :config_all_differs}} =
               CompileInputs.host([item], &none/1, config_of(fn _ -> {:ok, %{"k" => 1}} end))
    end

    test "an item of any other shape is malformed" do
      good = entry("a", 1)

      for bad <- [
            Map.put(all_item("tz", []), "x", 1),
            %{"kind" => "config_all", "app" => "tz"},
            all_item(:tz, []),
            all_item("tz", %{"a" => good["value"]}),
            all_item("tz", [good, good]),
            all_item("tz", [entry("b", 1), good]),
            all_item("tz", [Map.put(good, "x", 1)]),
            all_item("tz", [%{"key" => :a, "value" => good["value"]}])
          ] do
        assert {:miss, %{code: :malformed_entry}} =
                 CompileInputs.host([bad], &none/1, config_of(fn _ -> {:ok, %{}} end)),
               inspect(bad)

        assert {:miss, %{code: :malformed_entry}} = CompileInputs.device([bad]), inspect(bad)
      end
    end

    test "a device misses: its firmware's config at compile time is not here" do
      assert {:miss, %{code: :config_all_differs, args: ["tz"], text: text}} =
               CompileInputs.device([all_item("tz", [])])

      assert text =~ "a device cannot check"
    end

    test "the running VM's config: an app nobody configured is empty" do
      assert CompileInputs.user_config_all("precompiled_no_such_app_ever") == {:ok, %{}}

      Application.put_env(:precompiled_test_config_all, :k, 1)
      on_exit(fn -> Application.delete_env(:precompiled_test_config_all, :k) end)

      assert CompileInputs.user_config_all("precompiled_test_config_all") == {:ok, %{"k" => 1}}

      assert :ok =
               CompileInputs.host(
                 [all_item("precompiled_test_config_all", [entry("k", 1)])],
                 &none/1
               )
    end

    # A loaded app's env holds its .app defaults on top of the config: only
    # an app whose .app declares no env still shows the config alone.
    test "a loaded app is read whole only when its .app declares no env" do
      :ok = Application.ensure_loaded(:eex)
      assert CompileInputs.user_config_all("eex") == {:ok, %{}}

      :ok = Application.ensure_loaded(:logger)
      assert CompileInputs.user_config_all("logger") == :unknown
    end
  end
end
