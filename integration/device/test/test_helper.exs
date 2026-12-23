# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
# The qemu tests boot a firmware and talk to the public portal: they run
# only with `mix test --only qemu` (or `--only qemu_replace` on a
# DEVICE_FIXTURE=replace firmware), in file order: each test builds on the
# earlier ones.
ExUnit.start(exclude: [:qemu, :qemu_replace], seed: 0)
