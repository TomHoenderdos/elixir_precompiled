# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
Precompiled.Fixture.start_link()

ExUnit.start()

# Integration tests start child VMs against the local test server: run
# them with `mix test --only integration`. The one test that needs the
# public portal is tagged :production alone, so `--only integration` never
# reaches it: run it with `mix test --only production`.
# The release check (the shipped root outlives a release by 150 days) is
# tagged :release; CI runs it on a version tag: `mix test --only release`.
# Tests tagged :linux need a Linux device file (/dev/full). Tests tagged
# :non_root need permission bits to stop a write, which root ignores.
# Tests tagged :cc build a NIF with the host C compiler.
ExUnit.configure(
  exclude: [
    integration: true,
    production: true,
    release: true,
    linux: not match?({:unix, :linux}, :os.type()),
    non_root: not match?({:unix, _}, :os.type()) or System.cmd("id", ["-u"]) == {"0\n", 0},
    cc: System.find_executable("cc") == nil
  ]
)
