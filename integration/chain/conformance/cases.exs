# SPDX-FileCopyrightText: 2026 Tom Hoenderdos
#
# SPDX-License-Identifier: Apache-2.0
#
# Conformance cases for `mix chain_conformance`. The format is described in
# ChainTest.Conformance.Case and in README.md, "Conformance". Ids are the
# rows of the attack-vector table in README.md; one case may stand for
# several rows when this harness runs them the same way, its id joining
# theirs with ".". T3's duplicated signature needs a batch threshold of 2:
# a test-key case (layer 2, at the end). R14 is every refusal's
# after-condition, not a case of its own.
#
# M4 (entry selection) has no case of its own: with real signed bytes it is
# T0's, whose integrity step checks that every hit installed exactly the
# build the harness selects from the manifest for this target, OTP and
# Elixir. A forged entry for another target is layer 2 (P7). N6 (a
# same-host scheme downgrade) and N3 run over the TLS mirror, N2 through
# the mirror as HTTP proxy: the last layer-1 cases.

# The fixture's expected hits: a refused batch makes every one of them a
# refusal, compiled from source instead.
{%{hits: hits, never: never}, _} =
  Code.eval_file(Path.join(__DIR__, "../fixture/expected.exs"))

# What a refused batch looks like to the harness: every expected hit
# `:refused`, nothing installed to check, and, on a home without state, no
# sequence to compare (`sequence: :not_exercised`; a home whose setup wrote
# the snapshot's sequence keeps it, which passes).
refused = fn reason, sequence ->
  %{
    client: %{default: {:fail, reason}, deps: %{}},
    harness:
      Map.merge(
        Map.new(hits, &{"build/hit:#{&1}", :refused}),
        %{"integrity/integrity" => :not_exercised}
      )
      |> then(&if(sequence, do: Map.put(&1, "build/sequence", sequence), else: &1)),
    # R14: a refused batch leaves the state, `_build` and the cache alone.
    after: %{state_sequence: :unchanged, installed: :none, cache: :untouched}
  }
end

# The batch accepted, and every dep the snapshot holds a build of refused
# at one step (`expect`, the client's own reason): nothing installed, no
# changed byte left in the cache, the state at the batch's sequence. A
# refusal of files is `{:held, reason}`: an expected hit the snapshot holds
# no build of fetches no file and stays a miss.
none_installed = fn expect ->
  %{
    client: %{default: expect, deps: %{}},
    harness:
      Map.merge(
        Map.new(hits, &{"build/hit:#{&1}", :fail}),
        %{"integrity/integrity" => :not_exercised}
      ),
    after: %{state_sequence: :snapshot, installed: :none, cache: :verified}
  }
end

# No batch at all (`batch unavailable: <why>`, a batch never delivered:
# a transport failure, an HTTP error): like a refusal, with R14's
# post-conditions, but not one of the client's refusal reasons, so the hit
# rows are plain failures. A batch delivered and refused prints its own
# reason, without that prefix.
no_batch = %{
  client: %{default: {:fail, "batch unavailable: "}, deps: %{}},
  harness:
    Map.merge(Map.new(hits, &{"build/hit:#{&1}", :fail}), %{
      "integrity/integrity" => :not_exercised,
      "build/sequence" => :not_exercised
    }),
  after: %{state_sequence: :unchanged, installed: :none, cache: :untouched}
}

# Every request failing: under a tiered root the signing key list is the
# first fetch, so the client names it (`signing key list unavailable:`).
no_list = %{
  no_batch
  | client: %{default: {:fail, "signing key list unavailable: "}, deps: %{}}
}

# A batch accepted and installed from: the snapshot's builds, all of them.
accepted = %{client: %{default: :snapshot, deps: %{}}, harness: %{}}

# Accepted from the previous batch: the client records N-1, which step 1
# (the snapshot's N) calls a rerun.
accepted_previous = %{accepted | harness: %{"build/sequence" => :rerun}}

[
  %{
    id: "T0",
    description:
      "The mirror serves the snapshot unchanged: the client installs every build the snapshot holds.",
    transform: {ChainTest.Mirror.Identity, %{}},
    client: %{default: :snapshot, deps: %{}},
    harness: %{}
  },
  # Clock offsets are ages from the snapshot batch's `issued` ({:age, s}),
  # resolved just before each build, so no case depends on the run's order
  # or the snapshot's age.
  Map.merge(accepted, %{
    id: "R8",
    description:
      "Freeze: the client's clock is 23 hours past the current batch's issue; still fresh, it is accepted.",
    transform: {ChainTest.Mirror.Identity, %{}},
    client_config: %{clock_offset_seconds: {:age, 23 * 3600}},
    after: %{state_sequence: :snapshot, installed: :snapshot}
  }),
  %{
    id: "N5-manifest-500",
    description:
      "The mirror answers 500 for jason's manifest: the client compiles jason and says why.",
    transform: {ChainTest.Mirror.Status, %{paths: ["manifests/jason.json"], status: 500}},
    client: %{default: :snapshot, deps: %{jason: {:miss, "manifest unavailable: Status 500"}}},
    harness: %{"build/hit:jason" => :fail}
  },
  Map.merge(accepted, %{
    id: "R0",
    description:
      "The current batch on a fresh home: accepted, and the state records its sequence.",
    transform: {ChainTest.Mirror.Identity, %{}},
    after: %{state_sequence: :snapshot, installed: :snapshot}
  }),
  Map.merge(refused.("batch signature invalid", :not_exercised), %{
    id: "T1",
    description: "One bit of the batch signature flipped: the batch is refused.",
    transform: {ChainTest.Mirror.BatchSignatures, %{change: :flip_bit}}
  }),
  Map.merge(refused.("batch signature invalid", :not_exercised), %{
    id: "T3-removed",
    description: "The batch served with its signatures removed: refused.",
    transform: {ChainTest.Mirror.BatchSignatures, %{change: :remove}}
  }),
  Map.merge(refused.("batch sequence", nil), %{
    id: "T4.R3",
    description:
      "Rollback: the client's state holds the current sequence, the mirror serves the batch before it; refused, the state stays.",
    transform: {ChainTest.Mirror.OlderBatch, %{batch: :previous}},
    setup: {ChainTest.Conformance.Setup.State, %{sequence: :snapshot}}
  }),
  Map.merge(refused.("batch stale", nil), %{
    id: "T5",
    description:
      "Replay: a client that saw the current batch is served one issued over 25 hours earlier; refused as stale.",
    transform: {ChainTest.Mirror.OlderBatch, %{batch: :old}},
    setup: {ChainTest.Conformance.Setup.State, %{sequence: :snapshot}}
  }),
  Map.merge(accepted, %{
    id: "T6",
    description:
      "The mirror serves an attacker's newer root.json: the client keeps its shipped root and installs as in T0.",
    transform: {ChainTest.Mirror.RootSwap, %{}},
    after: %{state_sequence: :snapshot, installed: :snapshot, root_version: :absent}
  }),
  Map.merge(accepted, %{
    id: "T9",
    description:
      "Pins today's behaviour: only environment variables name a root path, an attacker's, and the client, which reads none, installs as in T0.",
    transform: {ChainTest.Mirror.Identity, %{}},
    setup: {ChainTest.Conformance.Setup.PlantRoot, %{path: "attacker/root.json"}},
    client_env: %{"PRECOMPILED_ROOT" => {:home, "attacker/root.json"}},
    after: %{state_sequence: :snapshot, installed: :snapshot}
  }),
  # Every case's home is a fresh PRECOMPILED_HOME, so the reset T10
  # and R6 describe is R1 and R2 here.
  Map.merge(accepted_previous, %{
    id: "R1.R6.T10",
    description:
      "A fresh home is served the batch before the current one: accepted, within the 24-hour bound.",
    transform: {ChainTest.Mirror.OlderBatch, %{batch: :previous, hits: true}},
    after: %{state_sequence: :previous, installed: :snapshot}
  }),
  Map.merge(refused.("batch stale", :not_exercised), %{
    id: "R2.R6.T10",
    description:
      "A fresh home is served a batch issued over 25 hours ago: refused as stale, state or not. Real 24-hour batches that old are also expired; the pinned batch stale prefix proves the freshness bound is what refused.",
    transform: {ChainTest.Mirror.OlderBatch, %{batch: :old}}
  }),
  Map.merge(accepted_previous, %{
    id: "R4-previous",
    description:
      "A corrupt state file counts as 0: the batch before the current one is accepted and replaces it.",
    transform: {ChainTest.Mirror.OlderBatch, %{batch: :previous, hits: true}},
    setup: {ChainTest.Conformance.Setup.State, %{sequence: :corrupt}},
    after: %{
      state_sequence: :previous,
      installed: :snapshot,
      # The sequence state's warning, not the root version's.
      log: ["precompiled: sequence state ", "is unreadable; treating it as 0"]
    }
  }),
  refused.("batch stale", :not_exercised)
  |> Map.merge(%{
    id: "R4-old",
    description:
      "A corrupt state file counts as 0, yet a batch issued over 25 hours ago is still refused as stale. Freshness is checked before the state is read, so the corrupt file is never read and nothing is logged; R4-previous checks the log.",
    transform: {ChainTest.Mirror.OlderBatch, %{batch: :old}},
    setup: {ChainTest.Conformance.Setup.State, %{sequence: :corrupt}}
  }),
  # R5 and R19 accept what T4.R3 refuses but for the gap or the source:
  # without the rollback refusal working, their acceptance says nothing.
  Map.merge(accepted, %{
    id: "R5",
    gate: "T4.R3",
    description:
      "The state holds a sequence 40 below the current batch: gaps are allowed, it is accepted.",
    transform: {ChainTest.Mirror.Identity, %{}},
    setup: {ChainTest.Conformance.Setup.State, %{sequence: {:below, 40}}},
    after: %{state_sequence: :snapshot, installed: :snapshot}
  }),
  Map.merge(refused.("batch stale", :not_exercised), %{
    id: "R7",
    description:
      "Freeze: the client's clock is 25 hours past the current batch's issue; refused as stale.",
    transform: {ChainTest.Mirror.Identity, %{}},
    client_config: %{clock_offset_seconds: {:age, 25 * 3600}}
  }),
  # "clock is before": the floor check's own reason, not the future-issue
  # one ("clock: batch issued at ..."). A clock before the shipped root's
  # issue is refused there first, without a batch, so the clock is just
  # after it, and still before the library's build.
  Map.merge(refused.("clock is before", :not_exercised), %{
    id: "R12",
    description:
      "The client's clock is an hour after its root's issue, before the library was built: refused, and everything compiles.",
    transform: {ChainTest.Mirror.Identity, %{}},
    client_config: %{clock_offset_seconds: {:root_age, 3600}}
  }),
  # Freshness is checked before expiry, so a clock weeks ahead reads as
  # stale, not expired. The signing key list (30 days) bounds the jump.
  Map.merge(refused.("batch stale", :not_exercised), %{
    id: "R13",
    description:
      "The client's clock is an hour before the signing key list expires, weeks past the batch's issue: refused as stale, and everything compiles.",
    transform: {ChainTest.Mirror.Identity, %{}},
    client_config: %{clock_offset_seconds: {:keys_left, 3600}}
  }),
  Map.merge(accepted_previous, %{
    id: "R19",
    gate: "T4.R3",
    description:
      "Two sources: one's state holds the current sequence, the other is served the batch before it; accepted there, the first source's state untouched.",
    transform: {ChainTest.Mirror.OlderBatch, %{batch: :previous, hits: true, mirrors: 2}},
    setup: {ChainTest.Conformance.Setup.State, %{sequence: :snapshot, source: :second}},
    after: %{
      state_sequence: :previous,
      other_states: :unchanged,
      installed: :snapshot,
      second_mirror: :untouched
    }
  }),
  # Layer 1: manifests, files, the network and the cache, real bytes.
  Map.merge(none_installed.({:fail, "manifest hash differs from batch"}), %{
    id: "M1",
    description:
      "One byte of every manifest changed: each fails the hash the batch names, and nothing is installed.",
    transform: {ChainTest.Mirror.ManifestBytes, %{change: :flip_byte}}
  }),
  Map.merge(none_installed.({:fail, "manifest hash differs from batch"}), %{
    id: "M2",
    description:
      "Each dep's manifest is another dep's real one: refused on the hash, nothing installed.",
    transform: {ChainTest.Mirror.ManifestBytes, %{change: :swap}}
  }),
  %{
    id: "M3",
    description:
      "A real manifest an older batch names, and the current one does not, served under the current batch: refused on the hash.",
    transform: {ChainTest.Mirror.OlderManifest, %{}},
    client: %{default: :older_manifest, deps: %{}},
    harness: %{},
    after: %{state_sequence: :snapshot, installed: :older_manifest, cache: :verified}
  },
  Map.merge(none_installed.({:held, {:fail, "sha256 mismatch"}}), %{
    id: "F1",
    description:
      "One byte of every file changed, its size kept: refused on the sha256, nothing installed or cached.",
    transform: {ChainTest.Mirror.FileBytes, %{change: :flip_byte}}
  }),
  # A declared length the body falls short of is a transport error to the
  # client, before any size check; F2-short reaches the size check.
  Map.merge(none_installed.({:held, {:fail, "file not available:"}}), %{
    id: "F2-truncated",
    description:
      "Every file cut one byte short of the length it declares: refused, nothing installed or cached.",
    transform: {ChainTest.Mirror.FileBytes, %{change: :truncate}}
  }),
  Map.merge(none_installed.({:held, {:fail, "size mismatch"}}), %{
    id: "F2-short",
    description:
      "Every file one byte short, sent whole without a declared length: refused on the manifest's size, nothing installed or cached.",
    transform: {ChainTest.Mirror.FileBytes, %{change: :short}}
  }),
  Map.merge(none_installed.({:held, {:fail, "file larger than declared size"}}), %{
    id: "F2-larger",
    description:
      "Every file one byte larger than the manifest's size: refused at the size cap, nothing installed or cached.",
    transform: {ChainTest.Mirror.FileBytes, %{change: :larger}}
  }),
  Map.merge(none_installed.({:held, {:fail, "file larger than declared size"}}), %{
    id: "F2-endless",
    description:
      "Every file an endless stream without a length: refused at the size cap, nothing installed or cached.",
    transform: {ChainTest.Mirror.FileBytes, %{change: :endless}}
  }),
  none_installed.({:held, {:fail, "file not available:"}})
  |> Map.merge(%{
    id: "N1",
    description:
      "Every file redirected to another origin, a second mirror with the right bytes: refused as cross-origin, never followed.",
    transform: {ChainTest.Mirror.Redirect, %{paths: :files, mirrors: 2}}
  })
  |> Map.update!(
    :after,
    &Map.merge(&1, %{second_mirror: :untouched, log: "redirect to another host refused"})
  ),
  none_installed.({:miss, "manifest unavailable: redirect to another host refused"})
  |> Map.merge(%{
    id: "N1-manifest",
    description:
      "Every manifest redirected to another origin: refused as cross-origin, never followed, nothing installed.",
    transform: {ChainTest.Mirror.Redirect, %{paths: :manifests, mirrors: 2}}
  })
  |> Map.update!(:after, &Map.put(&1, :second_mirror, :untouched)),
  Map.merge(no_batch, %{
    id: "N1-batch",
    client: %{default: {:fail, "batch unavailable: redirect to another host refused"}, deps: %{}},
    description:
      "batch.json redirected to another origin: refused as cross-origin, never followed, and the reason says so.",
    transform: {ChainTest.Mirror.Redirect, %{paths: :batch, mirrors: 2}},
    after:
      Map.merge(no_batch.after, %{
        second_mirror: :untouched,
        log: "redirect to another host refused"
      })
  }),
  # The client gives up on a request after 300 s whatever trickles in; the
  # mirror's cap is set past it (330 s), so only the client's own deadline
  # can end this case before the mirror does.
  Map.merge(no_batch, %{
    id: "N4",
    description:
      "batch.json dripped one byte every 2 seconds: the client gives up at its own deadline and compiles everything.",
    transform: {ChainTest.Mirror.Drip, %{paths: :batch, stream_max_ms: 330_000}}
  }),
  Map.merge(no_batch, %{
    id: "N5-batch",
    description:
      "The mirror answers 503 for batch.json: no batch, nothing installed, everything compiles.",
    transform: {ChainTest.Mirror.Status, %{paths: ["batch.json"], status: 503}}
  }),
  # C0, the control for the cache cases: the client must read its cache
  # for C1's and R15's results to say anything. jason's files are in the
  # cache and the mirror answers 404 for them, so jason is a hit only from
  # the cache. A trap transform: the mirror changing nothing is the
  # expected outcome.
  %{
    id: "C0",
    description:
      "The control: the cache holds jason's files, the mirror answers 404 for them; jason is installed from the cache.",
    transform: {ChainTest.Mirror.Status, %{files_of: "jason", status: 404}},
    setup: {ChainTest.Conformance.Setup.Cache, %{plant: :all_files, deps: ["jason"]}},
    client: %{default: :snapshot, deps: %{}},
    harness: %{},
    after: %{state_sequence: :snapshot, installed: :snapshot, cache: :verified}
  },
  %{
    id: "C1",
    gate: "C0",
    description:
      "The cache holds every file with one byte changed, its size kept: each is fetched again, and only the right bytes are installed and cached.",
    transform: {ChainTest.Mirror.Identity, %{}},
    setup: {ChainTest.Conformance.Setup.Cache, %{plant: :corrupt_files}},
    client: %{default: :snapshot, deps: %{}},
    harness: %{},
    after: %{state_sequence: :snapshot, installed: :snapshot, cache: :verified}
  },
  Map.merge(none_installed.({:held, {:fail, "cache refused"}}), %{
    id: "C2-entry",
    description:
      "Each cache entry is a symlink out of the cache, to the right bytes: refused, the links and their targets left alone.",
    transform: {ChainTest.Mirror.Identity, %{}},
    setup: {ChainTest.Conformance.Setup.Cache, %{plant: :link_entries}},
    after: %{state_sequence: :snapshot, installed: :none, cache: :untouched, outside: :untouched}
  }),
  Map.merge(none_installed.({:held, {:fail, "cache refused"}}), %{
    id: "C2-dir",
    description:
      "The cache dir itself is a symlink out of the home: refused, nothing written through it.",
    transform: {ChainTest.Mirror.Identity, %{}},
    setup: {ChainTest.Conformance.Setup.Cache, %{plant: :link_dir}},
    after: %{state_sequence: :snapshot, installed: :none, cache: :untouched, outside: :untouched}
  }),
  # R15 with real bytes: the cache holds every file, and the batch does not
  # vouch for them (refused), or does not lead to them (jason's manifest is
  # not served). A build dropped from a signed batch needs a test key:
  # layer 2.
  Map.merge(refused.("batch signature invalid", :not_exercised), %{
    id: "R15-refused",
    gate: "C0",
    description:
      "The cache holds every file of every build, the batch is refused: nothing is installed from the cache.",
    transform: {ChainTest.Mirror.BatchSignatures, %{change: :flip_bit}},
    setup: {ChainTest.Conformance.Setup.Cache, %{plant: :all_files}}
  }),
  %{
    id: "R15-unserved",
    gate: "C0",
    description:
      "The cache holds every file of every build, jason's manifest is not served: jason is not installed from the cache.",
    transform: {ChainTest.Mirror.Status, %{paths: ["manifests/jason.json"], status: 404}},
    setup: {ChainTest.Conformance.Setup.Cache, %{plant: :all_files}},
    client: %{default: :snapshot, deps: %{jason: {:miss, "no manifest"}}},
    harness: %{},
    after: %{state_sequence: :snapshot, installed: {:without, ["jason"]}, cache: :untouched}
  },
  # R16 builds twice: first cold from the current batch, then, over that
  # warm _build and with a fresh home, against the batch before it, which
  # names another manifest (or none) for a dep the first build installed.
  %{
    id: "R16",
    description:
      "A warm _build holds a dep installed from a manifest the served batch no longer names: it is removed and compiled.",
    runs: 2,
    transform: {ChainTest.Mirror.OlderBatch, %{batch: :previous, recheck: true}},
    client: %{default: :recheck, deps: %{}},
    harness: %{"build/sequence" => :rerun},
    after: %{state_sequence: :previous, installed: :recheck}
  },
  # N2: an http source outside loopback disables the client before any
  # fetch. The build's HTTP_PROXY is the case mirror (`proxy: :mirror`), so
  # a plain-http request to any host would show in its log; N2-proxy, the
  # control, shows that route works for the real client (a loopback
  # source, which the client allows, reaches the mirror as a proxied
  # request it answers 400).
  Map.merge(no_list, %{
    id: "N2-proxy",
    description:
      "The control: a loopback http source, fetched through the case mirror as HTTP proxy, which logs each request and answers 400.",
    transform: {ChainTest.Mirror.Identity, %{}},
    proxy: :mirror,
    client_config: %{source: "http://localhost:1"},
    after: Map.put(no_batch.after, :proxied, :requested)
  }),
  %{
    id: "N2",
    gate: "N2-proxy",
    description:
      "An http source outside loopback: the client is disabled before any fetch, no request leaves the build, and everything compiles.",
    transform: {ChainTest.Mirror.Identity, %{}},
    proxy: :mirror,
    client_config: %{source: "http://chain-n2.invalid"},
    # No client: no report line, no report.json, so steps 3 and 4 have no
    # hit to check and no reported miss to explain what compiled.
    client: %{default: :none, deps: %{}},
    harness:
      Map.merge(
        Map.new(hits, &{"build/hit:#{&1}", :fail}),
        Map.new(never, &{"build/never:#{&1}", :not_exercised})
      )
      |> Map.merge(%{
        "build/sequence" => :not_exercised,
        "integrity/integrity" => :not_exercised,
        "compiled/compiled_here" => :fail
      }),
    after: %{
      proxied: :none,
      state_sequence: :absent,
      installed: :none,
      cache: :untouched,
      log: "source must be https (http only on loopback), disabled"
    }
  },
  # N3 and N6 over the TLS mirror, a new certificate per case
  # (ChainTest.TestCert). TLS-T0, the control, gives the client the case's
  # test CA through its own CA option, PRECOMPILED_CACERTS_PATH, as
  # its only trusted one (`trust_ca: true`), and must install as T0 does; the cases
  # that need a trusted mirror are gated on it. The N3 cases that test
  # trust itself never get the CA.
  Map.merge(accepted, %{
    id: "TLS-T0",
    description:
      "The control: the snapshot over HTTPS, its test CA the build's only trusted one; the same hits as T0.",
    transform: {ChainTest.Mirror.Identity, %{tls: :ip, trust_ca: true}},
    after: %{state_sequence: :snapshot, installed: :snapshot, tls: :clean}
  }),
  Map.merge(no_list, %{
    id: "N3-self-signed",
    description:
      "HTTPS with a self-signed certificate for 127.0.0.1: every handshake refused, nothing fetched, everything compiles.",
    transform: {ChainTest.Mirror.Identity, %{tls: :self_signed}},
    after: Map.put(no_batch.after, :tls, {:rejected, :bad_certificate})
  }),
  Map.merge(no_list, %{
    id: "N3-wrong-host",
    description:
      "HTTPS with a certificate for another host, from a CA the client does not know: every handshake refused.",
    transform: {ChainTest.Mirror.Identity, %{tls: :wrong_host}},
    # Its CA is unknown to the client: that is the alert, before any
    # hostname check.
    after: Map.put(no_batch.after, :tls, {:rejected, :unknown_ca})
  }),
  Map.merge(no_list, %{
    id: "N3-hostname",
    gate: "TLS-T0",
    description:
      "HTTPS with a certificate for another host from the CA the build trusts (TLS-T0's): refused on the hostname alone.",
    transform: {ChainTest.Mirror.Identity, %{tls: :wrong_host, trust_ca: true}},
    # The CA is trusted, so only the hostname check can refuse it: an
    # :unknown_ca here would mean the CA never reached the build.
    after: Map.put(no_batch.after, :tls, {:rejected, :bad_certificate})
  }),
  none_installed.({:held, {:fail, "file not available:"}})
  |> Map.merge(%{
    id: "N6",
    gate: "TLS-T0",
    description:
      "Every file redirected from https to http on the same host and port: refused as another origin, never followed.",
    transform: {ChainTest.Mirror.Downgrade, %{paths: :files, tls: :ip, trust_ca: true}}
  })
  |> Map.update!(
    :after,
    &Map.merge(&1, %{tls: :clean, log: "redirect to another host refused"})
  ),
  none_installed.({:miss, "manifest unavailable: redirect to another host refused"})
  |> Map.merge(%{
    id: "N6-manifest",
    gate: "TLS-T0",
    description:
      "Every manifest redirected from https to http on the same host and port: refused, never followed, nothing installed.",
    transform: {ChainTest.Mirror.Downgrade, %{paths: :manifests, tls: :ip, trust_ca: true}}
  })
  |> Map.update!(:after, &Map.put(&1, :tls, :clean))
] ++
  (
    # Layer 2: a compromised portal. Each case runs against a copy of the
    # snapshot signed with throwaway keys made for this run
    # (ChainTest.TestKey), the client pinned to a test root through
    # `client_config: %{root: {:test_root, name}}`, never the real one. The
    # control L2-T0 must pass first: without it no refusal below says
    # anything about the client.
    #
    # P7 (a forged entry claiming this target and toolchain but carrying
    # another target's .so) is known, not testable: the client cannot tell,
    # it trusts the signed claim; only the device smoke call catches it
    # (ChainTest.Report.known_gaps/0).
    test_root = %{root: {:test_root, :v1}}
    l2 = fn c -> Map.update(c, :client_config, test_root, &Map.merge(test_root, &1)) end
    l2_refused = fn reason -> l2.(refused.(reason, :not_exercised)) end
    l2_accepted = fn post -> l2.(Map.put(accepted, :after, post)) end
    fresh = %{state_sequence: :snapshot, installed: :snapshot}

    # A refusal over ScopedFloor's planted 10^12 floor: the client leaves it,
    # and the sequence check reads it as a batch newer than the snapshot's.
    planted = &put_in(&1, [:harness, "build/sequence"], :rerun)

    # A forged manifest for jason signed into the test batch: jason is
    # refused (`expect`), nothing of it installed, every other dep a hit.
    forged = fn id, kind, expect, description ->
      class = if match?({:miss, _}, expect), do: :miss, else: :fail

      l2.(%{
        id: id,
        description: description,
        transform: {ChainTest.Mirror.Forge, %{forge: kind}},
        client: %{default: :snapshot, deps: %{jason: expect}},
        harness: %{"build/hit:jason" => class},
        after: %{state_sequence: :snapshot, installed: {:without, ["jason"]}, cache: :verified}
      })
    end

    # A forged manifest the client must never even consider: everything
    # installs as in L2-T0, nothing more.
    # The client must not even ask for the manifests of `names`.
    ignored = fn id, kind, names, description ->
      unrequested = for n <- names, do: "manifests/#{n}.json"

      l2.(
        Map.merge(accepted, %{
          id: id,
          description: description,
          transform: {ChainTest.Mirror.Forge, %{forge: kind}},
          after: Map.put(fresh, :unrequested, unrequested)
        })
      )
    end

    # The client's reason names the entry's path: no other refusal (a 404,
    # a hash, a staging crash) can stand in for it.
    unsafe = &{:fail, "unsafe path or mode (#{inspect(&1)})"}
    # The client's reasons for a file in ebin that is neither the dep's own
    # .app nor a beam (another app's .app), and for colliding paths.
    foreign = {:fail, "foreign path"}
    collision = {:fail, "path collision"}

    [
      l2_accepted.(fresh)
      |> Map.merge(%{
        id: "L2-T0",
        description:
          "The control: the snapshot's batch signed by the test key, served unchanged to a client pinned to the test root; the same hits as T0.",
        transform: {ChainTest.Mirror.Identity, %{}}
      }),
      Map.merge(l2_refused.("batch signature invalid"), %{
        id: "T2",
        description: "The batch signed by a key the signing key list does not name: refused.",
        transform: {ChainTest.Mirror.TestBatch, %{signers: [:outside]}}
      }),
      # T3-duplicated's gate: the same root accepts two distinct keys.
      l2_accepted.(fresh)
      |> Map.merge(%{
        id: "T3-pair",
        description:
          "Under the threshold-2 root, the signing key list signed by both of its intermediate keys: accepted, so T3-duplicated's refusal is the duplicate's.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l1_pair}},
        client_config: %{root: {:test_root, :threshold_2}}
      }),
      # Threshold counted per key id: one key's signature twice is one.
      Map.merge(l2_refused.("signing key list signature invalid"), %{
        id: "T3-duplicated",
        description:
          "Under a root whose intermediate role needs two signatures, the signing key list carries one key's signature twice: refused.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l1_twice}},
        client_config: %{root: {:test_root, :threshold_2}},
        gate: "T3-pair"
      }),
      # T7's gate: the same request shape with a validly chained v2, so T7's
      # refusal is the broken chain's.
      l2_accepted.(Map.put(fresh, :root_version, 2))
      |> Map.merge(%{
        id: "T7-chained",
        description:
          "The mirror serves a root v2 that v1 signed, and a signing key list only v2's intermediate key signed: v2 is adopted, the batch accepted.",
        transform: {ChainTest.Mirror.TestBatch, %{root: :rotated, list: :l_i2}}
      }),
      l2_refused.("signing key list signature invalid")
      |> Map.merge(%{
        id: "T7",
        gate: "T7-chained",
        description:
          "The mirror serves a root v2 that v1 did not sign, and a signing key list only v2's intermediate key signed: v2 is not adopted, the list and every dependency refused.",
        transform: {ChainTest.Mirror.TestBatch, %{root: :unchained, list: :l_i2}}
      })
      |> Map.update!(:after, &Map.put(&1, :root_version, :absent)),
      Map.merge(l2_refused.("batch lifetime"), %{
        id: "T8",
        description: "A batch expiring ten years after its issue: refused for its lifetime.",
        transform: {ChainTest.Mirror.TestBatch, %{lifetime: 3650 * 86_400}}
      }),
      Map.merge(l2_refused.("clock: batch issued at"), %{
        id: "R9",
        description: "A batch issued an hour ahead of the client's clock: refused.",
        transform: {ChainTest.Mirror.TestBatch, %{issued_ahead: 3600}}
      }),
      l2_accepted.(fresh)
      |> Map.merge(%{
        id: "R10",
        description:
          "A batch issued five minutes ahead of the client's clock, the tolerance: accepted.",
        transform: {ChainTest.Mirror.TestBatch, %{issued_ahead: 300}}
      }),
      # The lifetime is the client's cap, so only freshness can refuse it.
      Map.merge(l2_refused.("batch stale"), %{
        id: "R11",
        description:
          "A batch that lives 30 days, the client's clock 25 hours past its issue: refused as stale, its expiry does not keep it alive.",
        transform: {ChainTest.Mirror.TestBatch, %{lifetime: 30 * 86_400}},
        client_config: %{clock_offset_seconds: {:age, 25 * 3600}}
      }),
      # The reason R13 cannot give with real 24-hour batches: within the
      # freshness bound, past the expiry.
      Map.merge(l2_refused.("batch expired at"), %{
        id: "T5-expired",
        description:
          "A batch that lives one hour, the client's clock two hours past its issue: fresh, but refused as expired.",
        transform: {ChainTest.Mirror.TestBatch, %{lifetime: 3600}},
        client_config: %{clock_offset_seconds: {:age, 2 * 3600}}
      }),
      l2_accepted.(Map.put(fresh, :root_version, 2))
      |> Map.merge(%{
        id: "R17",
        description:
          "The client adopted root v2 earlier; the mirror serves only v1 and a signing key list only v2's intermediate key signed: v2 is kept, the batch accepted.",
        transform: {ChainTest.Mirror.TestBatch, %{list: :l_i2}},
        setup: {ChainTest.Conformance.Setup.AdoptedRoot, %{}}
      }),
      # Known gap, pinned: the client cannot learn of a rotation it is not
      # shown, so a fresh home keeps trusting the shipped root's intermediate key.
      l2_accepted.(Map.put(fresh, :root_version, :absent))
      |> Map.merge(%{
        id: "R18",
        description:
          "Known gap, pinned: a fresh home, the mirror withholds every newer root (root.json a 404) and serves a signing key list the shipped root's intermediate key signed: the shipped root is used and the batch accepted.",
        transform: {ChainTest.Mirror.TestBatch, %{root: :withheld}}
      }),
      # Client 1.0: the root walk, the expired root in use, root dates.
      l2_accepted.(Map.put(fresh, :root_version, 2))
      |> Map.merge(%{
        id: "R21",
        description:
          "The client's shipped test root expired a month ago; the mirror serves a v2 that v1 signed and a signing key list only v2's intermediate key signed: v2 is adopted, the batch accepted.",
        transform: {ChainTest.Mirror.TestRoots, %{root: :rotated_v2, list: :l_i2}},
        client_config: %{root: {:test_root, :v1_expired}}
      }),
      l2_refused.("root document at ")
      |> Map.merge(%{
        id: "R21-expired-final",
        gate: "R21",
        description:
          "As R21, but the served v2 has expired too: not adopted, every dependency refused for the expired root.",
        transform: {ChainTest.Mirror.TestRoots, %{root: :expired_v2, list: :l_i2}},
        client_config: %{root: {:test_root, :v1_expired}}
      })
      |> Map.update!(:after, &Map.put(&1, :root_version, :absent)),
      l2_accepted.(Map.put(fresh, :root_version, 3))
      |> Map.merge(%{
        id: "R22",
        description:
          "The mirror serves roots/2.json (the root keys change), roots/3.json (signed by v2's root key only) and root.json = v3, and a signing key list only v3's intermediate key signed: the client walks to v3 and accepts the batch.",
        transform:
          {ChainTest.Mirror.TestRoots,
           %{root: :chain_v3, roots: %{2 => :chain_v2, 3 => :chain_v3}, list: :l_i2}}
      }),
      l2_refused.("signing key list signature invalid")
      |> Map.merge(%{
        id: "R22-gap",
        gate: "R22",
        description:
          "As R22 with roots/2.json withheld (404): the walk cannot start, v3 is not adopted, the list and every dependency refused.",
        transform:
          {ChainTest.Mirror.TestRoots,
           %{root: :chain_v3, roots: %{2 => :withheld, 3 => :chain_v3}, list: :l_i2}}
      })
      |> Map.update!(:after, &Map.put(&1, :root_version, :absent)),
      l2_accepted.(Map.put(fresh, :root_version, 3))
      |> Map.merge(%{
        id: "R23",
        gate: "R22",
        description:
          "As R22 with an expired roots/2.json: an expired intermediate root does not stop the walk; v3 is adopted, the batch accepted.",
        transform:
          {ChainTest.Mirror.TestRoots,
           %{root: :chain_v3, roots: %{2 => :chain_v2_expired, 3 => :chain_v3}, list: :l_i2}}
      }),
      l2_refused.("signing key list signature invalid")
      |> Map.merge(%{
        id: "T11",
        gate: "R17",
        description:
          "The client adopted v2, which replaced the intermediate key; the mirror serves v1 and a signing key list only v1's intermediate key signed: refused, root version 2 kept.",
        # The test snapshot already serves v1 and list 1: the setup is the change.
        transform: {ChainTest.Mirror.Identity, %{}},
        setup: {ChainTest.Conformance.Setup.AdoptedRoot, %{}}
      })
      |> Map.update!(:after, &Map.put(&1, :root_version, 2)),
      l2_accepted.(Map.put(fresh, :root_version, 2))
      |> Map.merge(%{
        id: "T12-pair",
        description:
          "Under a test root whose root role needs 2 of 3 keys, a v2 two of them signed and a signing key list v2's intermediate key signed: v2 adopted, the batch accepted.",
        transform: {ChainTest.Mirror.TestRoots, %{root: :t12_two, list: :l_i2}},
        client_config: %{root: {:test_root, :root_threshold_2}}
      }),
      l2_refused.("signing key list signature invalid")
      |> Map.merge(%{
        id: "T12",
        gate: "T12-pair",
        description:
          "As T12-pair, the v2 signed by one of the three root keys only: not adopted, the list and every dependency refused.",
        transform: {ChainTest.Mirror.TestRoots, %{root: :t12_one, list: :l_i2}},
        client_config: %{root: {:test_root, :root_threshold_2}}
      })
      |> Map.update!(:after, &Map.put(&1, :root_version, :absent)),
      Map.merge(planted.(l2_refused.("batch sequence")), %{
        id: "T13-floor",
        description:
          "The client's floor sits far above the snapshot's sequence, set by signing key s1; the mirror serves list 1 (s1 active) and a batch s1 signed: refused as older.",
        transform: {ChainTest.Mirror.TestBatch, %{signers: [:s1]}},
        setup: {ChainTest.Conformance.Setup.ScopedFloor, %{}}
      }),
      Map.merge(planted.(l2_refused.("batch sequence")), %{
        id: "T13-added",
        gate: "T13-floor",
        description:
          "The same floor; the mirror serves a list that adds s2 beside s1 and a batch s2 signed at the snapshot's sequence: refused as older, adding a key does not reset the floor.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l2, signers: [:s2]}},
        setup: {ChainTest.Conformance.Setup.ScopedFloor, %{}}
      }),
      l2_accepted.(fresh)
      |> Map.merge(%{
        id: "T13",
        gate: "T13-floor",
        description:
          "The same floor; the mirror serves a list that revokes s1 for s2 and a batch s2 signed at the snapshot's sequence: accepted, the revoked key's floor does not bind the new key.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l3, signers: [:s2]}},
        setup: {ChainTest.Conformance.Setup.ScopedFloor, %{}}
      }),
      Map.merge(planted.(l2_refused.("batch issued at")), %{
        id: "T26",
        gate: "T13",
        description:
          "The same floor, set by s1 alone (a mirror stripped s2's signature from a dual-signed batch), with the newest issued seen 10 minutes after the snapshot batch's; list 3 revokes s1 and the mirror replays the snapshot batch s2 signed: refused, the issued floor never resets with the keys.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l3, signers: [:s2]}},
        setup: {ChainTest.Conformance.Setup.ScopedFloor, %{issued_after: 600}}
      }),
      l2_accepted.(fresh)
      |> Map.merge(%{
        id: "T26-skew",
        gate: "T13",
        description:
          "As T26, with the newest issued seen 200 seconds after the snapshot batch's (two portal nodes a little out of order): accepted.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l3, signers: [:s2]}},
        setup: {ChainTest.Conformance.Setup.ScopedFloor, %{issued_after: 200}}
      }),
      l2_refused.("signing key list signature invalid")
      |> Map.merge(%{
        id: "T14",
        gate: "T7-chained",
        description:
          "A v2 that v1 signed, but expiring 100 years after its issue: refused by the 400-day cap, not adopted, the list v2's intermediate key signed refused.",
        transform: {ChainTest.Mirror.TestRoots, %{root: :long_v2, list: :l_i2}}
      })
      |> Map.update!(:after, &Map.put(&1, :root_version, :absent)),
      # Signing key lists (client 1.0).
      l2_refused.("batch signature invalid")
      |> Map.merge(%{
        id: "T15",
        description:
          "Cross-kind replay: the mirror serves the test signing key list's envelope as batch.json: refused.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l1, at: "batch.json"}}
      }),
      l2_refused.("signing key list signature invalid")
      |> Map.merge(%{
        id: "T15-list",
        gate: "T15",
        description:
          "Cross-kind replay the other way: the test batch's envelope served as keys/signing.json to a fresh home: no list, every dependency refused.",
        transform: {ChainTest.Mirror.TestBatch, %{list_from_batch: true}}
      }),
      # T15 and T15-list are refused on the signer's role; these two on the
      # prefix alone: s1 is a listed signing key.
      l2_refused.("batch signature invalid")
      |> Map.merge(%{
        id: "T15-prefix",
        description:
          "The test batch signed by s1, a listed signing key, over the signing key list's prefix: refused.",
        transform: {ChainTest.Mirror.TestBatch, %{prefix: :signing_keys}}
      }),
      l2_refused.("batch signature invalid")
      |> Map.merge(%{
        id: "T15-unprefixed",
        description:
          "The test batch signed by s1, a listed signing key, over the raw payload without a prefix: refused.",
        transform: {ChainTest.Mirror.TestBatch, %{prefix: :none}}
      }),
      l2_accepted.(
        Map.put(fresh, :log, [
          "signing key list update failed (signing key list version 1 is older than 2); using version 2"
        ])
      )
      |> Map.merge(%{
        id: "R24",
        description:
          "List rollback: the home stored list version 2; the mirror serves version 1: refused with a warning, the stored list used, the batch accepted.",
        # The test snapshot already serves list 1: the stored list is the change.
        transform: {ChainTest.Mirror.Identity, %{}},
        setup: {ChainTest.Conformance.Setup.StoredList, %{list: :l2}}
      }),
      l2_accepted.(
        Map.put(fresh, :log, ["signing key list version 2 conflicts with the stored one"])
      )
      |> Map.merge(%{
        id: "T16",
        description:
          "List conflict: the home stored version 2; the mirror serves another version 2: refused with a warning, the stored list used.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l2_conflict}},
        setup: {ChainTest.Conformance.Setup.StoredList, %{list: :l2}}
      }),
      l2_refused.("signing key list expired at ")
      |> Map.merge(%{
        id: "R25",
        description:
          "An expired list on a fresh home: every dependency refused for the expired list.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l_expired}}
      }),
      l2_refused.("signing key list expires too far ahead")
      |> Map.merge(%{
        id: "R26",
        description: "A list that expires 36 days ahead: refused, nothing installed.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l_far}}
      }),
      l2_refused.("batch signature invalid")
      |> Map.merge(%{
        id: "T17",
        description:
          "Revoked signer: the mirror serves list 3 (s1 revoked) and a batch only s1 signed: refused.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l3, signers: [:s1]}}
      }),
      l2_refused.("batch signature invalid")
      |> Map.merge(%{
        id: "T20",
        description: "A batch signed by a P-256 key no list ever named: refused.",
        transform: {ChainTest.Mirror.TestBatch, %{signers: [:s3]}}
      }),
      # T21's gate: the list that marks root keys active is itself accepted.
      l2_accepted.(fresh)
      |> Map.merge(%{
        id: "T21-s1",
        description:
          "The list that marks the root key and the intermediate key active, and a batch s1 signed: accepted, so T21's refusal is the root keys'.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l_root_key, signers: [:s1]}}
      }),
      l2_refused.("batch signature invalid")
      |> Map.merge(%{
        id: "T21",
        gate: "T21-s1",
        description:
          "A list that marks the root key and the intermediate key active, and a batch those keys signed: refused; s1 alone still counts.",
        transform:
          {ChainTest.Mirror.TestKeyList, %{list: :l_root_key, signers: [:root_batch_signer]}}
      }),
      l2_refused.("signing key list signature invalid")
      |> Map.merge(%{
        id: "T22",
        description:
          "A list envelope with 17 signature entries, one of them valid: signed by nothing.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l_seventeen}}
      }),
      # The client caps the list at 65,536 bytes and calls a list over it
      # a bad list, not a missing one.
      l2_refused.("signing key list signature invalid")
      |> Map.merge(%{
        id: "T23",
        description:
          "A list over 65,536 bytes: not read, every dependency refused for the list.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l_big}}
      }),
      l2_refused.("batch signature invalid")
      |> Map.merge(%{
        id: "T24",
        description:
          "A hostile walk: roots/2.json and root.json a tiered v2 the test root key signed without a prefix, naming another intermediate: not adopted.",
        transform:
          {ChainTest.Mirror.TestRoots,
           %{root: :unprefixed_v2, roots: %{2 => :unprefixed_v2}, signers: [:s3]}}
      })
      |> Map.update!(:after, &Map.put(&1, :root_version, :absent)),
      l2_accepted.(fresh)
      |> Map.merge(%{
        id: "T25",
        description:
          "KMS-shaped signatures: the batch re-signed by s1 until its DER signature is 70 bytes (short r and s): accepted.",
        transform: {ChainTest.Mirror.KmsShaped, %{der_bytes: 70}}
      }),
      l2_accepted.(fresh)
      |> Map.merge(%{
        id: "T25-71",
        gate: "T25",
        description: "As T25 with a 71-byte DER signature: accepted.",
        transform: {ChainTest.Mirror.KmsShaped, %{der_bytes: 71}}
      }),
      # The intermediate key replaced in the documented order: no miss at
      # any step, warm or fresh.
      l2_accepted.(Map.put(fresh, :root_version, 2))
      |> Map.merge(%{
        id: "R27-a",
        description:
          "Intermediate rotation, step 1: root v2 names i1 and i2; the list is still i1-signed: accepted, v2 adopted.",
        transform: {ChainTest.Mirror.TestRoots, %{root: :i_both_v2, list: :l1, signers: [:s1]}}
      }),
      l2_accepted.(Map.put(fresh, :root_version, 2))
      |> Map.merge(%{
        id: "R27-b",
        gate: "R27-a",
        description:
          "Step 2, warm: the home stored the i1-signed list; root v2 and the list re-signed by i2 (version 4): accepted.",
        transform:
          {ChainTest.Mirror.TestRoots, %{root: :i_both_v2, list: :l_i2, signers: [:s1]}},
        setup: {ChainTest.Conformance.Setup.StoredList, %{list: :l1}}
      }),
      l2_accepted.(Map.put(fresh, :root_version, 2))
      |> Map.merge(%{
        id: "R27-b-fresh",
        gate: "R27-a",
        description:
          "Step 2, fresh: root v2 and the list re-signed by i2, nothing stored: accepted.",
        transform:
          {ChainTest.Mirror.TestRoots, %{root: :i_both_v2, list: :l_i2, signers: [:s1]}}
      }),
      l2_accepted.(Map.put(fresh, :root_version, 3))
      |> Map.merge(%{
        id: "R27-c",
        gate: "R27-b",
        description:
          "Step 4: root v3 names i2 only and raises min_signing_keys_version to 2; the i2-signed list: accepted.",
        transform:
          {ChainTest.Mirror.TestRoots,
           %{
             root: :i2_only_v3,
             roots: %{2 => :i_both_v2, 3 => :i2_only_v3},
             list: :l_i2,
             signers: [:s1]
           }},
        setup: {ChainTest.Conformance.Setup.StoredList, %{list: :l_i2}}
      }),
      l2_refused.("signing key list signature invalid")
      |> Map.merge(%{
        id: "T18",
        description:
          "The intermediate replaced the wrong way: a root naming only i2 while the list is i1-signed: a miss, never a false hit.",
        transform:
          {ChainTest.Mirror.TestRoots, %{root: :i2_only_v2, list: :l1, signers: [:s1]}}
      })
      |> Map.update!(:after, &Map.put(&1, :root_version, 2)),
      # After an intermediate compromise: the attacker's i1 list (version
      # 1,000,000, s3 active) is already stored; the recovery root names i2
      # and sets min_signing_keys_version to 1,000,001.
      l2_refused.("signing key list signature invalid")
      |> Map.merge(%{
        id: "T19",
        description:
          "After an intermediate compromise: the warm home stored the attacker's i1 list; the recovery root names i2; the attacker's list again and a batch s3 signed: refused, the stored list no use.",
        transform:
          {ChainTest.Mirror.TestRoots, %{root: :recovery_v2, list: :l_i1_high, signers: [:s3]}},
        setup: {ChainTest.Conformance.Setup.StoredList, %{list: :l_i1_high}}
      })
      |> Map.update!(:after, &Map.put(&1, :root_version, 2)),
      l2_refused.("signing key list version 4 is older than 1000001")
      |> Map.merge(%{
        id: "T19-min",
        description:
          "The recovery root and an honest i2 list below its min_signing_keys_version: refused.",
        transform:
          {ChainTest.Mirror.TestRoots,
           %{root: :recovery_v2, roots: %{2 => :recovery_v2}, list: :l_i2, signers: [:s1]}}
      })
      |> Map.update!(:after, &Map.put(&1, :root_version, 2)),
      l2_accepted.(Map.put(fresh, :root_version, 2))
      |> Map.merge(%{
        id: "T19-recovered",
        description:
          "The recovery root and an honest i2 list at exactly its min_signing_keys_version, the attacker's list stored: accepted.",
        transform:
          {ChainTest.Mirror.TestRoots,
           %{root: :recovery_v2, list: :l_i2_recovered, signers: [:s1]}},
        setup: {ChainTest.Conformance.Setup.StoredList, %{list: :l_i1_high}}
      }),
      l2_accepted.(Map.put(fresh, :root_version, 2))
      |> Map.merge(%{
        id: "T19-pin",
        description:
          "The attacker's i1 list (version 1,000,000) stored; a root naming only i2 and an honest i2 list of version 4: accepted, a list the root in use does not verify pins no version.",
        transform: {ChainTest.Mirror.TestRoots, %{root: :i2_only_v2, list: :l_i2, signers: [:s1]}},
        setup: {ChainTest.Conformance.Setup.StoredList, %{list: :l_i1_high}}
      }),
      # A signing key rotation s1 -> s2, seen by warm and fresh homes.
      l2_accepted.(fresh)
      |> Map.merge(%{
        id: "R28-warm",
        description:
          "Rotation, warm: the home stored list 2 (s1, s2) and a batch both signed; the mirror serves list 3 (s1 revoked) and a batch s2 signed: accepted.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l3, signers: [:s2]}},
        setup: {ChainTest.Conformance.Setup.StoredList, %{list: :l2, signers: [:s1, :s2]}}
      }),
      l2_accepted.(fresh)
      |> Map.merge(%{
        id: "R28-fresh",
        gate: "R28-warm",
        description: "Rotation seen by a fresh home: list 3 and a batch s2 signed: accepted.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l3, signers: [:s2]}}
      }),
      Map.merge(planted.(l2_refused.("batch sequence")), %{
        id: "R28-floor",
        gate: "R28-warm",
        description:
          "Rotation with a floor far above the snapshot set by s1 and s2 together; list 3 revokes s1 and a batch s2 signed at the snapshot's sequence: refused as older, s2 still holds the floor.",
        transform: {ChainTest.Mirror.TestKeyList, %{list: :l3, signers: [:s2]}},
        setup: {ChainTest.Conformance.Setup.ScopedFloor, %{keys: [:s1, :s2]}}
      }),
      # Two client releases that ship different roots share one home (the
      # state dir is named by the smallest root key id, the same in both):
      # v2 adds a root key, v3 keeps only the new one and names i2. Each
      # case is one client's run over what the other one left.
      l2_accepted.(Map.merge(fresh, %{root_version: 3, roots_kept: [2, 3]}))
      |> Map.merge(%{
        id: "R29-newer",
        description:
          "A client shipping v2 runs in a home where a client shipping v1 already walked to v3: it folds on to v3, accepts the batch and keeps v2 on file for the other client.",
        transform:
          {ChainTest.Mirror.TestRoots,
           %{root: :shared_v3, roots: %{2 => :shared_v2, 3 => :shared_v3}, list: :l_i2}},
        setup: {ChainTest.Conformance.Setup.SharedHome, %{roots: [:shared_v2, :shared_v3]}},
        client_config: %{root: {:test_root, :shared_v2}}
      }),
      l2_accepted.(Map.merge(fresh, %{root_version: 3, roots_kept: [2, 3]}))
      |> Map.merge(%{
        id: "R29-older",
        description:
          "A client shipping v1 runs in a home where a client shipping v2 adopted v3 and kept only v3 on file: it walks v2 and v3 again, accepts the batch and keeps both on file.",
        transform:
          {ChainTest.Mirror.TestRoots,
           %{root: :shared_v3, roots: %{2 => :shared_v2, 3 => :shared_v3}, list: :l_i2}},
        setup: {ChainTest.Conformance.Setup.SharedHome, %{roots: [:shared_v3]}}
      }),
      # A root key change at the newer client's own shipped root: v3 adds
      # r_new, v4 keeps only r_new.
      l2_accepted.(Map.merge(fresh, %{root_version: 4, roots_kept: [2, 3, 4]}))
      |> Map.merge(%{
        id: "R29-keychange",
        description:
          "A client shipping v3 runs in a home where a client shipping v1 adopted v2; v4 drops the old root key: it walks to v4, accepts the batch and keeps v2, v3 and v4 on file, so the v1 client still folds.",
        transform:
          {ChainTest.Mirror.TestRoots,
           %{
             root: :keychange_v4,
             roots: %{2 => :keychange_v2, 3 => :keychange_v3, 4 => :keychange_v4},
             list: :l_i2
           }},
        setup: {ChainTest.Conformance.Setup.SharedHome, %{roots: [:keychange_v2]}},
        client_config: %{root: {:test_root, :keychange_v3}}
      }),
      forged.(
        "P1-dotdot",
        :dotdot,
        unsafe.("ebin/../../chain_forged.beam"),
        "jason's build names a file at ebin/../..: refused, nothing of jason installed."
      ),
      forged.(
        "P1-absolute",
        :absolute,
        unsafe.("/tmp/chain_forged.beam"),
        "jason's build names a file at an absolute path: refused, nothing of jason installed."
      ),
      forged.(
        "P1-outside",
        :outside_dirs,
        unsafe.("lib/chain_forged.beam"),
        "jason's build names a file outside ebin/ and priv/: refused, nothing of jason installed."
      ),
      forged.(
        "P2-setuid",
        :setuid,
        unsafe.("ebin/jason.app"),
        "jason's .app with a setuid mode: refused, only 644 and 755 are allowed."
      ),
      forged.(
        "P2-0777",
        :mode_777,
        unsafe.("ebin/jason.app"),
        "jason's .app with mode 0777: refused, only 644 and 755 are allowed."
      ),
      forged.(
        "P3-escape",
        :escape_app_dir,
        unsafe.("ebin/../../chain_fixture/ebin/chain_fixture.app"),
        "jason's build names a file in the project's own app dir: refused."
      ),
      forged.(
        "P3-app",
        :project_app,
        foreign,
        "jason's build carries the project's .app name in its ebin, ahead of the project's own on the code path: refused."
      ),
      forged.(
        "P4-checksum",
        :package_checksum,
        {:miss, "package checksum differs from mix.lock"},
        "jason's build claims another package checksum than the lock's: a miss, jason compiled."
      ),
      forged.(
        "P4-deps",
        :deps_lock,
        {:miss, "built against"},
        "jason's build was made against another checksum of a locked dep: a miss, jason compiled."
      ),
      ignored.(
        "P5-path",
        :path_dep,
        ["chain_path_dep"],
        "The batch names a build for the fixture's path dep chain_path_dep, at its own version and identity: never precompiled, its manifest never even asked for. A path dep is never in mix.lock, so the client's lock check stops it before its git/path rule (as for P9); never precompiled holds for every path dep."
      ),
      forged.(
        "P6-name",
        :app_name,
        {:fail, "downloaded .app names"},
        "jason's served .app names another application: refused."
      ),
      forged.(
        "P6-version",
        :app_version,
        {:fail, "downloaded .app names"},
        "jason's served .app names another version: refused."
      ),
      # The laptop's file system folds case and Unicode normalisation: the
      # second entry would overwrite the first.
      forged.(
        "P8-duplicate",
        :duplicate,
        collision,
        "jason's build names one beam path twice, with other bytes: refused."
      ),
      forged.(
        "P8-case",
        :case_variant,
        collision,
        "jason's build names a beam path and its lower-case variant: refused."
      ),
      forged.(
        "P8-unicode",
        :unicode_variant,
        collision,
        "jason's build names one priv path precomposed and decomposed: refused."
      ),
      ignored.(
        "P9",
        :unlocked_package,
        ["chain_absent"],
        "The batch names a build for a package the project does not lock: nothing installed for it, its manifest never asked for."
      )
    ]
    # Last, so a case's own client_config (a clock, the threshold-2 root)
    # keeps the test root.
    |> Enum.map(l2)
  )
