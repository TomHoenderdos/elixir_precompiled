# Device test (qemu)

An end-to-end test of `Precompiled.install/2` on a real Nerves firmware. It
builds a firmware for `nerves_system_qemu_aarch64` 0.5.1 (`fixture/`), boots
it in `qemu-system-aarch64`, and drives the install scenarios over ssh,
where `nerves_ssh` evaluates each command as Elixir. It is a separate Mix
project; the library's own test suite does not run it.

**It talks to the public portal**, `https://compatibility.nerves-project.org/api/precompiled`,
with the library's defaults: the fixture configures nothing for
`:precompiled`, so the test also proves that the defaults (on, the
official signed source) work with nothing configured. It needs the portal to
have builds of `recon` 2.5.6 (`pure_elixir`) and `circuits_gpio` 2.3.1 for
`nerves_system_qemu_aarch64` 0.5.1, Elixir 1.20.3 and OTP 29.

## What it proves

The tests run in file order: the cache tests build on the earlier installs.

- **No Mix.** The release has no `Mix` module, the device layer is loaded,
  and no `:precompiled` config is set. With `DEVICE_TEST_MODE=embedded`
  it also checks that the VM runs in embedded mode.
- **recon.** A `pure_elixir` package installs from the portal and runs
  (`:recon.info/2`).
- **circuits_gpio.** A NIF package installs the build made for this Nerves
  system, and its NIF is loaded (`Circuits.GPIO.backend_info/0` names the
  cdev backend).
- **Production smoke.** A dry run plans against production, writes the
  device report, and installs nothing.
- **Negatives.** An app the firmware already has is refused
  (`:already_present`); with `/data` remounted `noexec` a NIF install is
  refused (`{:noexec, "/root"}`); the `:clock_synchronized?` test seam is
  refused as a bad option, since a firmware builds this library as a
  dependency; once `/data` is `exec` again the same install goes through.
- **Reboot.** After a reboot nothing installed is loaded, `list/0` still
  shows the cached build, and installing again loads it from the cache with
  no download.
- **A changed cached file.** A beam overwritten on `/data` between boots is
  never loaded: the next install downloads the build again.
- **clean/0.** It empties the cache but keeps what is loaded.
- **Offline.** With the guest network down and NTP not synchronized, an
  online install does not wait for NTP: it uses the batch cached on `/data`
  and installs nothing, because the manifest request fails. A bundle
  written on the host with `mix precompiled.bundle` and copied to `/data`
  over sftp installs; once one of its files is changed, the install fails
  with a sha256 mismatch.

## Prerequisites

- `qemu-system-aarch64` (on macOS, `brew install qemu`; Apple silicon runs
  it with `hvf`, Linux on aarch64 with `kvm`, anything else under TCG,
  which takes minutes per boot), `fwup`, `ssh` and `sftp`.
- Docker and the worker image `ncc-worker:local` (Elixir 1.20.3, OTP 29,
  `nerves_bootstrap`, `fwup`). It is built locally from the portal
  repository and not published; `DEVICE_TEST_IMAGE` names another image
  with the same tools.
- Elixir and OTP on the host for the harness and for
  `mix precompiled.bundle` (run from the repository root).
- A throwaway ssh key pair, outside the repository:

  ```bash
  ssh-keygen -t ed25519 -N "" -f "$TMPDIR/device-test-key"
  ```

  The public key is built into the firmware's `nerves_ssh` config from
  `DEVICE_TEST_PUBKEY`; the harness logs in with `DEVICE_TEST_KEY`.

## Running it

```bash
cd integration/device
DEVICE_TEST_PUBKEY="$(cat "$TMPDIR/device-test-key.pub")" ./build_firmware.sh
DEVICE_TEST_KEY="$TMPDIR/device-test-key" mix test --only qemu
```

`build_firmware.sh` runs `mix deps.get && mix firmware` for the fixture in
the image, as the invoking user, with the repository mounted at `/src` and
the network on. The Nerves artifacts and the Hex cache stay in `_qemu/home`
between builds.

The suite boots a fresh disk image, kills qemu when it ends, and appends
the guest console to `_qemu/qemu.log`. To boot the firmware by hand:

```bash
./run_qemu.sh            # or ./run_qemu.sh --offline
ssh -p 10022 -i "$TMPDIR/device-test-key" -o StrictHostKeyChecking=no localhost 'IO.puts(1 + 1)'
```

For the embedded-mode run, build with `EMBEDDED=1` and test with
`DEVICE_TEST_MODE=embedded`:

```bash
EMBEDDED=1 DEVICE_TEST_PUBKEY="$(cat "$TMPDIR/device-test-key.pub")" ./build_firmware.sh
DEVICE_TEST_MODE=embedded DEVICE_TEST_KEY="$TMPDIR/device-test-key" mix test --only qemu
```

## Replace scenarios

`test/replace_qemu_test.exs` (`--only qemu_replace`) proves
`replace_existing_code` (guides/device.md, "Replacing a firmware app") on a
firmware that already has the apps it replaces. It needs a firmware of its
own:

```bash
MIX_ENV=prod DEVICE_FIXTURE=replace DEVICE_SHAKE=CircularBuffer.max_size/1 \
  DEVICE_TEST_PUBKEY="$(cat "$TMPDIR/device-test-key.pub")" ./build_firmware.sh
DEVICE_TEST_MIX_ENV=prod DEVICE_TEST_KEY="$TMPDIR/device-test-key" mix test --only qemu_replace
```

- `MIX_ENV` picks the firmware's env: `prod` strips every beam
  (`strip_beams: true`), `dev` keeps `Docs`. `run_qemu.sh` boots the
  firmware of `MIX_ENV`; the suite boots the one of `DEVICE_TEST_MIX_ENV`
  (default `dev`), since its own `MIX_ENV` is `test`. Test 1 checks the
  chunks that env leaves; the rest pass on both.
- `DEVICE_FIXTURE=replace` adds `recon` 2.5.6, `circuits_gpio` 2.3.1,
  `trie_hard` 0.3.0 (a Rustler NIF) with `rustler` and `rustler_precompiled`
  to the firmware, and `lib_replace/`: `DeviceFixture.Prober`, a process in
  the fixture app that calls `recon`, `circuits_gpio`, `trie_hard`,
  `circular_buffer` and `property_table` every 20 ms, counts failures,
  notes each change of the file their modules run from, and holds a
  `TrieHard` resource made at boot. Without the variable the firmware is the
  one `mix test --only qemu` needs, which installs `recon` and
  `circuits_gpio` as new apps.
- `DEVICE_SHAKE=Mod.fun/arity` is a release step (`fixture/rel/shake.exs`):
  after the release is assembled and before the image is packed, it
  recompiles `Mod` from the build's debug info without `fun/arity` and puts
  it, stripped, over the release's copy. That is the firmware copy a tree
  shaker leaves.

The portal needs builds of those five apps and of `toolshed` 0.5.0 for
`nerves_system_qemu_aarch64` 0.5.1, Elixir 1.20.3 and OTP 29. In order:

1. The firmware's `circular_buffer` beams lack `Dbgi` and `Docs` (prod) or
   only `Dbgi` (dev); its `CircularBuffer` has no `max_size/1`.
2. `:stripped_only` replaces `circular_buffer` (`stripped 3, shaken 1`):
   `Code.fetch_docs/1` and `IEx.break!/4` work on it.
3. `:missing_docs` keeps `recon`: neither copy has `Docs`.
4. `:missing_debug` replaces `recon`.
5. `CircularBuffer.max_size/1` is back; the firmware file still lacks it.
6. `:yes` replaces `circuits_gpio`; its NIF is mapped from the store and the
   `WARN  NIF: ...` line is printed. qemu has no gpiochip, so a held GPIO
   handle is not tested here.
7. `:yes` replaces `trie_hard`: the prober's held resource raises
   `ArgumentError`, a new one works, the VM keeps running.
8. `property_table` under `:stripped_only`: `vintage_net` and
   `nerves_uevent` keep their pids; over every replace the prober never saw
   a module go back to a firmware file, and only its held trie failed.
9. Refusals: `:logger` (`:elixir`), `:precompiled` (`:installer`),
   `toolshed` under `:stripped_only` (`{:code_differs, :toolshed,
   Toolshed.Impl}`), and `recon` while another process sleeps in its code
   (`:in_use`; `force:` is not an install option). No app of this firmware
   differs from its portal build by itself, so the test compiles a
   `Toolshed.Impl` with the same exports and other bodies on the device and
   loads it from a file on `/data` in place of the firmware's, as a fork's
   copy would be; it loads the firmware's copy back afterwards.
10. `uninstall/2` restores the firmware copy of every replaced app.
11. After a reboot every app runs its firmware copy; a second replace loads
    the build from the store's cache.

## A real device

The same firmware builds for a Raspberry Pi (`MIX_TARGET=rpi4` or
`MIX_TARGET=rpi0_2`), but its config only brings up `eth0` over DHCP, as
qemu needs. A Pi reached over USB gadget or wlan needs a network config of
its own, and that does not belong in this repository. Put it in an
operator file outside it, for example `~/.config/device_test/target.exs`,
and name it in `DEVICE_TEST_TARGET_CONFIG`:

```bash
MIX_TARGET=rpi4 DEVICE_TEST_TARGET_CONFIG="$HOME/.config/device_test/target.exs" \
  DEVICE_TEST_PUBKEY="$(cat "$TMPDIR/device-test-key.pub")" ./build_firmware.sh
```

It is an ordinary config file (`import Config` first), mounted read-only
into the build and imported last by `fixture/config/target.exs`, so it
overrides the fixture's own target config: typically
`config :vintage_net, config: [...]` for `usb0` or `wlan0`, and
`config :mdns_lite, ...`. `build_firmware.sh` refuses a path inside the
repository, so an operator file is never committed. Without the variable
the build is the qemu firmware, unchanged. The qemu suite itself
(`mix test --only qemu`) drives qemu only; on a Pi the same commands run
by hand over ssh.
