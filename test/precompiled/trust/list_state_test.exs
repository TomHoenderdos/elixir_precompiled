# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule Precompiled.Trust.ListStateTest do
  use ExUnit.Case, async: true
  alias Precompiled.{TestKeys, Trust}
  alias Precompiled.Trust.SigningKeys

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    r = TestKeys.new(:ed25519)
    i = TestKeys.new(:p256)
    s1 = TestKeys.new(:p256)
    root_env = TestKeys.root_envelope(%{version: 3, root: [r], intermediate: [i], min: 1}, [r])
    root_path = Path.join(dir, "root.json")
    File.write!(root_path, TestKeys.encode(root_env))

    config = %{
      home: Path.join(dir, "home"),
      source: "https://portal.test/api/precompiled",
      root_path: root_path
    }

    {:ok, root} = Trust.load_root(config)
    File.mkdir_p!(Trust.state_dir(config))
    %{r: r, i: i, s1: s1, root: root, config: config}
  end

  defp list(ctx, version, over \\ %{}, signers \\ nil) do
    now = DateTime.utc_now()

    spec =
      Map.merge(
        %{
          version: version,
          issued: DateTime.add(now, -60),
          expires: DateTime.add(now, 30 * 86_400),
          keys: [{ctx.s1, "active"}]
        },
        over
      )

    TestKeys.list_envelope(spec, signers || [ctx.i])
  end

  defp serving(body), do: fn _url, _etag -> {:ok, body, ~s("#{byte_size(body)}")} end

  # Output.warning/1 goes to stdout under Mix and to stderr otherwise:
  # capture both, as trust_test.exs's capture_warning/1 does.
  defp capture_io(:stderr, fun) do
    stderr =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        send(self(), {:stdio, ExUnit.CaptureIO.capture_io(fun)})
      end)

    assert_received {:stdio, stdio}
    stdio <> stderr
  end

  defp failing(why), do: fn _url, _etag -> {:error, {:unreachable, why}} end

  test "a first list is stored and usable", ctx do
    assert :ok = SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 3)))
    assert {:ok, %{version: 3}} = SigningKeys.usable_stored(ctx.config, ctx.root)
  end

  test "an older list is refused; the stored one keeps working with a warning", ctx do
    :ok = SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 3)))

    err =
      capture_io(:stderr, fn ->
        assert :ok = SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 2)))
      end)

    assert err =~
             "precompiled: signing key list update failed (signing key list version 2 is older than 3); using version 3"

    assert {:ok, %{version: 3}} = SigningKeys.usable_stored(ctx.config, ctx.root)
  end

  test "the same version with another payload conflicts", ctx do
    :ok = SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 3)))
    other = list(ctx, 3, %{extra: %{"note" => "x"}})

    err =
      capture_io(:stderr, fn ->
        :ok = SigningKeys.update(ctx.config, ctx.root, serving(other))
      end)

    assert err =~ "signing key list version 3 conflicts with the stored one"
  end

  test "the same version with the same payload is stored again", ctx do
    body = list(ctx, 3)
    :ok = SigningKeys.update(ctx.config, ctx.root, serving(body))
    assert :ok = SigningKeys.update(ctx.config, ctx.root, serving(body))
    assert {:ok, %{version: 3}} = SigningKeys.usable_stored(ctx.config, ctx.root)
  end

  test "below min_signing_keys_version with nothing stored is an error", ctx do
    assert SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 0))) ==
             {:error, "signing key list version 0 is older than 1"}
  end

  test "unreachable with nothing stored: the list is unavailable", ctx do
    assert SigningKeys.update(ctx.config, ctx.root, failing("timeout")) ==
             {:error, "signing key list unavailable: timeout"}
  end

  test "a source refusal with nothing stored: the list is unavailable with its reason", ctx do
    refusing = fn _url, _etag -> {:error, "not found: keys/signing.json"} end

    assert SigningKeys.update(ctx.config, ctx.root, refusing) ==
             {:error, "signing key list unavailable: not found: keys/signing.json"}
  end

  test "a list the intermediate key did not sign is refused", ctx do
    other = TestKeys.new(:p256)

    assert SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 3, %{}, [other]))) ==
             {:error, "signing key list signature invalid"}
  end

  test "a list issued ahead of the clock is a clock refusal; the stored list keeps working",
       ctx do
    :ok = SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 3)))
    ahead = DateTime.add(DateTime.utc_now(), 3600)
    future = list(ctx, 4, %{issued: ahead, expires: DateTime.add(ahead, 86_400)})

    err =
      capture_io(:stderr, fn ->
        :ok = SigningKeys.update(ctx.config, ctx.root, serving(future))
      end)

    assert err =~ "(clock: signing key list issued at "
    assert {:ok, %{version: 3}} = SigningKeys.usable_stored(ctx.config, ctx.root)

    fresh = %{ctx.config | home: Path.join(ctx.config.home, "fresh")}
    File.mkdir_p!(Trust.state_dir(fresh))
    assert {:error, why} = SigningKeys.update(fresh, ctx.root, serving(future))
    assert Trust.clock_refusal?(why)
  end

  test "a stored list the root's intermediate keys do not verify does not pin the version",
       ctx do
    old_i = TestKeys.new(:p256)
    dir = Trust.state_dir(ctx.config)
    File.write!(Path.join(dir, "signing_keys.json"), list(ctx, 1_000_000_000, %{}, [old_i]))
    assert {:error, _} = SigningKeys.usable_stored(ctx.config, ctx.root)
    assert :ok = SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 3)))
    assert {:ok, %{version: 3}} = SigningKeys.usable_stored(ctx.config, ctx.root)
  end

  test "an expired stored list is not usable but still pins the version", ctx do
    now = DateTime.utc_now()
    dir = Trust.state_dir(ctx.config)

    expired =
      list(ctx, 9, %{issued: DateTime.add(now, -40 * 86_400), expires: DateTime.add(now, -86_400)})

    File.write!(Path.join(dir, "signing_keys.json"), expired)

    assert {:error, "signing key list expired at " <> _} =
             SigningKeys.usable_stored(ctx.config, ctx.root)

    assert {:error, "signing key list version 3 is older than 9"} =
             SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 3)))
  end

  test "a stored list below a later root's min_signing_keys_version is not usable", ctx do
    :ok = SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 3)))

    v4 =
      TestKeys.root_envelope(%{version: 4, root: [ctx.r], intermediate: [ctx.i], min: 10}, [ctx.r])

    {:ok, root4} = Trust.update_root(ctx.config, ctx.root, fn _ -> {:ok, TestKeys.encode(v4)} end)
    assert root4["version"] == 4

    assert SigningKeys.usable_stored(ctx.config, root4) ==
             {:error, "signing key list version 3 is older than 10"}
  end

  test "nothing stored: usable_stored names it", ctx do
    assert SigningKeys.usable_stored(ctx.config, ctx.root) ==
             {:error, "signing key list unavailable: none stored"}
  end

  test "a 304 keeps the stored bytes and sends their etag", ctx do
    body = list(ctx, 3)
    :ok = SigningKeys.update(ctx.config, ctx.root, serving(body))
    me = self()

    fetch = fn url, etag ->
      send(me, {:asked, url, etag})
      :not_modified
    end

    assert :ok = SigningKeys.update(ctx.config, ctx.root, fetch)
    assert_received {:asked, "https://portal.test/api/precompiled/keys/signing.json", etag}
    assert etag == ~s("#{byte_size(body)}")
    assert {:ok, %{version: 3}} = SigningKeys.usable_stored(ctx.config, ctx.root)
  end

  test "an etag is sent only for the bytes it belongs to", ctx do
    :ok = SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 3)))
    dir = Trust.state_dir(ctx.config)
    File.write!(Path.join(dir, "signing_keys.json"), list(ctx, 4))
    me = self()

    fetch = fn _url, etag ->
      send(me, {:etag, etag})
      :not_modified
    end

    _ = capture_io(:stderr, fn -> SigningKeys.update(ctx.config, ctx.root, fetch) end)
    assert_received {:etag, nil}
  end

  test "a 304 with nothing stored is no list", ctx do
    assert {:error, "signing key list unavailable" <> _} =
             SigningKeys.update(ctx.config, ctx.root, fn _url, _etag -> :not_modified end)
  end

  test "an etag is never sent for a stored list the root in use does not verify", ctx do
    old_i = TestKeys.new(:p256)
    dir = Trust.state_dir(ctx.config)
    body = list(ctx, 2, %{}, [old_i])
    sha = Base.encode16(:crypto.hash(:sha256, body), case: :lower)
    File.write!(Path.join(dir, "signing_keys.json"), body)
    File.write!(Path.join(dir, "signing_keys.etag"), sha <> ~s( "e1"))
    me = self()

    fetch = fn _url, etag ->
      send(me, {:etag, etag})
      {:ok, list(ctx, 3), ~s("e2")}
    end

    assert :ok = SigningKeys.update(ctx.config, ctx.root, fetch)
    assert_received {:etag, nil}
  end

  test "a list over 65,536 bytes is refused as an invalid signature", ctx do
    too_large = fn _url, _etag -> {:error, "response larger than 65536 bytes"} end

    assert SigningKeys.update(ctx.config, ctx.root, too_large) ==
             {:error, "signing key list signature invalid"}

    :ok = SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 3)))
    err = capture_io(:stderr, fn -> :ok = SigningKeys.update(ctx.config, ctx.root, too_large) end)
    assert err =~ "update failed (signing key list signature invalid); using version 3"
  end

  test "a raise during the update keeps a usable stored list and is never a crash", ctx do
    raising = fn _url, _etag -> raise "boom" end

    assert {:error, "signing key list unavailable: " <> why} =
             SigningKeys.update(ctx.config, ctx.root, raising)

    assert why =~ "boom"
    refute Trust.crashed?("signing key list unavailable: " <> why)

    :ok = SigningKeys.update(ctx.config, ctx.root, serving(list(ctx, 3)))
    err = capture_io(:stderr, fn -> :ok = SigningKeys.update(ctx.config, ctx.root, raising) end)
    assert err =~ "update failed (signing key list unavailable: "
    assert err =~ "using version 3"
  end
end
