# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule DeviceFixture.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # The prober is compiled only into a DEVICE_FIXTURE=replace firmware.
    children = if Code.ensure_loaded?(DeviceFixture.Prober), do: [DeviceFixture.Prober], else: []
    Supervisor.start_link(children, strategy: :one_for_one, name: DeviceFixture.Supervisor)
  end
end
