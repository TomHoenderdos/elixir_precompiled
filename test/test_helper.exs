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
# Tests tagged :shipped_root need priv/precompiled/root.json to be a tiered
# root (version 3 or later): until it is signed they cannot pass and are
# excluded. With PRECOMPILED_RELEASE_CHECK=1 (CI's release job) an older
# shipped root stops the run instead.
shipped_version =
  with {:ok, body} <- File.read(Path.expand("../priv/precompiled/root.json", __DIR__)),
       %{"payload" => p} <- :json.decode(body),
       {:ok, payload} <- Base.url_decode64(p, padding: false),
       %{"version" => v} when is_integer(v) <- :json.decode(payload) do
    v
  else
    _ -> 0
  end

if shipped_version < 3 and System.get_env("PRECOMPILED_RELEASE_CHECK") == "1",
  do: raise("the shipped root is version #{shipped_version}: a release needs a tiered root")

ExUnit.configure(
  exclude: [
    integration: true,
    production: true,
    release: true,
    linux: not match?({:unix, :linux}, :os.type()),
    non_root: not match?({:unix, _}, :os.type()) or System.cmd("id", ["-u"]) == {"0\n", 0},
    cc: System.find_executable("cc") == nil,
    shipped_root: shipped_version < 3
  ]
)
