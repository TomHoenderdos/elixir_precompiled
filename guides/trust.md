# Trust

`precompiled` puts code from the internet into your build, so it has to be
sure that code is exactly what the portal built and signed. This page
shows how each byte is checked before it is used, and what happens when a
check fails.

The short version: **nothing unsigned or unhashed is ever installed, and
every failed check falls back to compiling from source.** The one
exception is a relocated build: its verified files are rewritten to your
paths before they are installed (see
[Relocated installs](#relocated-installs-0-9-0)).

## The chain

Each step is verified by the one above it:

```
root.json          shipped in this library (priv/precompiled/root.json)
   │ names the intermediate key of
   ▼
keys/signing.json  the signing key list, re-signed every week
   │ names the signing keys of
   ▼
batch.json         signed index, published every 15 minutes
   │ names the SHA-256 of
   ▼
manifest           one per package: its builds and their files
   │ names the SHA-256 and size of
   ▼
file               a beam, .app or priv file
```

- The root this release ships (version 3) names three Ed25519 root keys,
  threshold 2, one ECDSA P-256 intermediate key and one Ed25519 offline
  key. It lives at most 400 days and is re-signed every six months.
- Every signature covers a prefix that names the kind of document, then
  the payload: `precompiled-root\n` for a root, `precompiled-signing-keys\n`
  for the signing key list, `precompiled-batch\n` for a batch and
  `precompiled-offline\n` for a bundle's `offline.json`. A signature made
  for one kind never counts for another, and a signature with no prefix
  (as releases before 1.0 made them) never counts at all.
- A signature is Ed25519 or ECDSA P-256 with SHA-256, by the key its
  `keyid` names. An envelope with more than 16 signatures is refused
  before any is checked, and each key counts once.
- Plain `http` sources are refused, except on loopback.

## Relocated installs (0.9.0)

A relocated build is the one exception to "the files on disk are the signed
files". Its signed files are fetched and verified like any other; then, in
staging and before anything reaches `_build`, the beams its record names are
rewritten in this VM: each occurrence of the builder's deps or build path
becomes yours, the literal re-encoded, the atom or line-table file name
replaced in place, a path in a persisted attribute (`Attr`) rewritten and
the whole `Attr` chunk encoded again, the module's md5, each fun's
`old_uniq` and a default `vsn` taken again. Nothing else in the files
changes; `CInf`, `Dbgi` and `Docs` keep the builder's paths, as in every
served build.

The record is signed, but the client does not take it on trust. Its three
roots must be the builder's own layout, byte for byte, as this library
ships it; every served beam must have been compiled from the package's own
dir under the record's deps path (its `CInf` source); the client derives
the occurrences from the served beams itself and installs nothing unless
they are exactly the record's and no other file holds the builder's path.
The installed beams then no longer hash to the manifest's `sha256`: the
provenance records their own hashes with the paths they were rewritten to,
and a later run checks the disk against those.

## Where the source and root come from

The source is the portal's API,
`https://compatibility.nerves-project.org/api/precompiled`, and the root
is the `root.json` this library ships. Only code in your project can
change them, or add mirrors: `config :precompiled, source: ..., root: ...,
content: [...]` on the host, `config :precompiled, :device, ...` with the
same keys in a firmware.
No option, call or environment variable can, because a pasted snippet or
a stray variable is easy to miss:

- a source or mirror sees which dependencies you ask for, so a lookalike
  URL (`nervs-project.org`) would learn them;
- a root decides whose signatures count, so together with a source it
  would run someone else's code in your build.

So `Precompiled.Host.install/2` raises on `:source`, `:root` and
`:content`, there is no `PRECOMPILED_SOURCE`, and on a device a call may
name only a `file://` bundle (`{:error, {:source_not_allowed, source}}`
otherwise) and no content origins (`{:error, {:content_not_allowed,
origins}}`).
`PRECOMPILED_HOME` and `:home` move only the trust state, which starts
again from the shipped root.

## Mirrors and redirects

A batch may name content origins (a CDN) to fetch files and manifests
from before the source itself. You can override them with `:content`,
in config only.

- Everything from a mirror is checked against the hashes in the signed
  batch and manifests. A bad mirror can only cause a fallback to the
  source, or a miss. It can never cause a wrong install.
- Redirects are followed only within the same origin, or to a listed
  content origin.
- A content origin, even one a signed batch names, can cost availability
  or see which hashes a client fetches, but cannot change what is
  installed: every file and by-sha manifest is used only if it matches the
  hash the signed chain names, and only `https` origins are taken from a
  batch.

## The signing key list

The root does not name the keys that sign batches. It names an
intermediate key, and that key signs a short list,
`keys/signing.json` under the source, of the keys that may sign a batch.
The rules are the ones the Hex registry uses for its own key list.

- Each key in the list is `active` or `revoked`. A batch counts only
  signatures by an `active` key of a known type. Any other status, and a
  key that the root itself names in any role, can never sign a batch.
- The list carries a `version`, which only goes up, and `issued` and
  `expires` times. The portal re-signs it every week, valid for 30 days
  or less. The client refuses a list valid for more than 35 days, so
  there is a margin for clock skew.
- The client fetches the list together with the root: at most once an
  hour, and once more when a batch fails to verify. When it has no usable
  list stored, it fetches the root and the list before the batch. The
  list it took is stored in the trust state dir and revalidated with its
  ETag.
- A stored list counts only when the intermediate keys of the root in
  use verify it. A list that an old or replaced intermediate key signed
  neither sets the version a new list must reach nor signs anything.
- A root may raise `min_signing_keys_version`: from then on a list below
  that version is refused, whatever is stored.

**Revocation without a release.** When a signing key is retired or lost,
the portal's operator signs a new list that marks it `revoked`. An online
client takes that list within the hour, and from then on refuses every
batch only that key signed. No client release and no new root is needed,
and no root key is used. Replacing the intermediate key itself needs a
new root, signed by two of the three root keys.

When an update fails but the stored list is still usable (not expired,
and verified by the root in use), the client keeps using it and prints:

```
precompiled: signing key list update failed (<why>); using version N
```

With no usable list, the update's error is the reason every batch is
refused. Each one is a FAIL or MISS line, and the dependency compiles
from source:

| Message | When | Clock refusal |
| --- | --- | --- |
| `signing key list unavailable: <why>` | the fetch failed, and no usable list is stored | no |
| `signing key list signature invalid` | not signed by the root's intermediate keys to their threshold; more than 16 signatures; a bad key entry; over 65,536 bytes | no |
| `signing key list version N is older than M` | older than the stored list, or below the root's `min_signing_keys_version` | no |
| `signing key list version N conflicts with the stored one` | the same version as the stored list, with other contents | no |
| `signing key list expired at T` | past its `expires` | yes |
| `clock: signing key list issued at T is in the future` | `issued` more than 5 minutes ahead of your clock | yes |
| `signing key list expires too far ahead (T)` | valid for more than 35 days past `issued`, or past now | yes |
| `batch signature invalid` | no `active` key of the list signed the batch, also after one refresh of the root and the list | no |

A clock refusal names your clock as the likely cause. A machine whose
clock is behind gets `clock: signing key list issued at T is in the
future` for a new list; while its stored list is usable it keeps working,
with the warning above. On a device, an online install that meets a
clock refusal before NTP has answered returns
`{:error, {:clock_unsynchronized, now}}` (see
[Trust on the device](#trust-on-the-device)); once NTP has set the clock,
the same call works.

## Batch checks

A batch must pass all of these, on top of its signature:

| Check | Refused when | Message |
| --- | --- | --- |
| Signature | not signed over the batch prefix by an `active` key of the signing key list | `batch signature invalid` |
| Expiry | past its `expires` | `batch expired at ...` |
| Sequence | older than one this machine already saw, while a key that signed that one is still usable | `batch sequence N is older than M` |
| Issued order | `issued` more than 5 minutes before the newest batch this machine accepted | `batch issued at ... is older than the newest seen ...` |
| Staleness | `issued` more than 24 hours ago | `batch stale: ...` |
| Future | `issued` more than 5 minutes ahead of your clock | `clock: ...` |
| Lifetime | valid for more than 30 days past `issued` | `batch lifetime over 30 days ...` |
| Format | `issued` does not parse, `sequence` is not a positive integer, or a `manifests` entry is not a package name with a lowercase hex SHA-256 | `batch malformed` |
| Manifest format | carries `manifests_v2`: signed by a portal before the single manifest format | `batch is from a portal before the single manifest format` |
| Your clock | earlier than the moment this library was built | `clock is before ...` |

A batch the source never delivered (a network error, a 4xx or 5xx, a
refused redirect) is reported as `batch unavailable: <why>`.

Every refusal falls back to compiling.

The client keeps two floors from the batches it accepted:

- The sequence floor belongs to the signing keys whose signatures set
  it. It binds while one of them is still an `active` key of the list in
  use. So a floor that a stolen key pushed up stops refusing honest
  batches once the list revokes that key. When every key that set it is
  revoked or retired, the sequence floor resets to the next batch it
  accepts. A mirror can remove a signature from a batch it relays, so the
  keys that set the floor are not always every key that signed it.
- The issued floor is the newest `issued` of the batches it accepted. It
  never resets: not when a key is added, revoked or retired. A batch
  issued more than 5 minutes before it is refused, so an older batch
  cannot come back after a key change. A stolen key can push it at most 5
  minutes past your clock (a batch issued later is refused), so honest
  batches are accepted again within minutes. A floor more than 5 minutes
  ahead of your clock (stored while the clock ran ahead) does not apply
  until real time reaches it: the 24-hour rule and the sequence floor
  decide meanwhile, so correcting the clock never locks you out. It is
  kept, so a device that boots with an old clock does not lose it.

Both floors are kept in one file of the state dir, written atomically.
The `offline.json` of a bundle has its own sequence floor and no issued
floor.

### Caching and going offline

- The verified batch is kept in the state dir and revalidated with its
  ETag. A cached batch passes exactly the same checks as a fresh one.
- The served root and the signing key list are checked at most once an
  hour, and whenever a batch fails to verify. A root rotation or a new
  list reaches a warm client within that hour.
- **The source can't be reached** (transport error, 5xx, the run's
  deadline): a cached batch that still passes every check is used, and
  one line says so.
- **The source answered, but the answer was refused** (bad signature,
  older sequence, expired): it never falls back to the cache.

## Builds you already have

Every run, `Precompiled.Host.install/2` included, rechecks what an earlier
run installed against the current batch:

| The installed build… | What happens |
| --- | --- |
| is no longer in the batch | removed, compiled from source |
| still passes every rule of [What matches](matching.md) with exactly the files on disk | kept as it is, even if a newer portal run made the same build again |
| anything else | replaced or removed |
| is newly listed in `:except` | removed, compiled from source (also without a batch) |

When no batch is available (offline, or refused), installed builds are
left alone and the run prints one warning instead of a FAIL line each:

```
precompiled: no fresh batch (<reason>); N installed builds kept, not rechecked
```

Dependencies Mix is about to compile still get their own FAIL line.
`report.json` lists each kept build as `fail`, with a detail ending in
`(installed build kept)`.

## What an install may contain

Before anything is placed, every path in a build is checked:

- a plain relative path, inside the dependency's own build dir, with a
  safe mode (`unsafe path or mode (...)`);
- no two paths may collide, including case and Unicode-normalisation
  variants (`path collision: ...`);
- `ebin/` holds only `.beam` files, `<dep>.app` and `<dep>.appup`
  (anything else, such as another app's `.app`, is `foreign path: ...`);
- the `.app` lists exactly the beams that ship.

Cache entries are never followed through symlinks.

## Root rotation

Rotation follows [TUF](https://theupdateframework.io):

- each new root must be signed over the root prefix by the previous
  root's root keys, up to its threshold, and carry a higher version;
- only the root in use must be unexpired, so an old root that expires
  after a newer one was adopted does not break the chain.
- when the served root is more than one version ahead, the client walks
  `roots/{N}.json` upward first (at most 64 steps); a missing step is
  reported in one line:

  ```
  precompiled: the source serves root version 4, but roots/3.json is missing or does not follow root version 2; staying on root version 2
  ```

- every root after version 1 carries `issued`; one that lives more than
  400 days, or is issued more than 5 minutes ahead of the clock, is
  refused.

This release reads roots of one shape only: an `intermediate` role and no
`batch` role. The portal's roots 1 and 2 have a `batch` role and are
signed without a prefix, for releases before 1.0; this release never
reads them, and refuses a root of that shape after one of its own. A root
that names both an `intermediate` and a `batch` role is refused too. A
root with more than 32 keys, or an envelope over 65,536 bytes, is
refused. A key that a root names in two roles never counts for its
`intermediate` or `offline` role, and never signs a batch.

Once a root is adopted, its version becomes a floor. If the stored roots
go missing (deleted, truncated, rolled back), the client first fetches
them again and walks from the root it ships. When that walk cannot reach
the adopted version, the run reports an error instead of quietly
accepting an older root:

```
root version N is older than M, the version this home already adopted (<path>): the roots in between are missing and could not be fetched again
```

A state file that exists but doesn't parse (batch sequence or root
version) is logged as a warning and treated as 0. A batch floor file
that doesn't parse is logged as a warning, and the older state files of
an earlier 1.0 build, when present, decide instead.

### One home, many releases

The trust state dir lives in the home (the user cache dir or
`PRECOMPILED_HOME` on a host, the store's `.trust` on a device) and is
named by the source (on a device, one name for every source) and by the
lowest keyid of the shipped root's `root` role. So the releases of this
library that run with one home share one `roots.json`, one root version
floor, one signing key list and one batch sequence floor, as long as
their shipped roots have that keyid in common.

- No release drops a root from `roots.json` that another release needs.
  An honest rotation never locks a release out, whichever root it ships.
- A known limit: a fork of the root chain, signed by root keys that were
  later retired, up to their threshold, reaches every release in that
  home. A release whose shipped root still names those keys follows the
  fork, and the shared floor then keeps the other releases on it until
  the honest chain passes the fork's version. This needs retired root
  keys at threshold; no online key can do it.

## Who you are trusting today

The root this release ships names three kinds of key:

- **Three root keys**, kept offline in three places. Any two of them
  together sign a new root; one alone signs nothing. No portal host holds
  one.
- **One intermediate key**, in a hardware security module, apart from
  the portal's hosts. It signs only the signing key list, once a week and
  when a key changes. It cannot sign a root or a batch.
- **One offline key**, kept offline like the root keys, which signs only
  the `offline.json` of an offline bundle, honoured from a `file://`
  source only (see
  [Bundles](device.md#bundles-installing-with-no-network)). It cannot
  sign a root, a list or a batch.

The keys that sign batches are named by the signing key list, not by the
root. They are in a hardware security module too, and the portal host
asks it for a signature every 15 minutes; the host never holds the key.
Whoever controls that host can have batches signed while they keep that
control and the key stays `active`. The next list revokes the key with
no release and no root key, and online clients take that list within an
hour. They cannot sign a root or a list, so they cannot keep their access
past the revocation or change which keys a release trusts.

Whoever controls the intermediate key can sign a list that names a key of
their own, until a new root, signed by two root keys, names another
intermediate key; online clients follow it within an hour. That root
can also set `min_signing_keys_version`, so every list below that
version is refused from then on.

A root lives at most 400 days and is re-signed every six months. A
release keeps working past its shipped root's expiry as long as the
source serves the signed successors.

## Trust on the device

The device checks the same chain as the host: the root this library ships
(or the firmware's `root`), the signing key list, the signed batch, each
manifest by hash, and each file by hash and size.

1. A file is staged, verified, and only then moved into the store.
2. Just before loading, the loader hashes the `.app`, every beam and
   every `priv` file once more.
3. The beams are loaded from those verified bytes.

A manifest or systems table that the device keeps in its store (see
[The cache](device.md#the-cache)) is used only when its bytes hash to the
sha256 the verified batch names, as a download is; the batch itself is
never kept there.

The trust state (`.trust` in the store: the adopted roots, the signing
key list and its ETag, the cached batch and its ETag, and the floors) is
on the device's writable partition, as on a host
it is in the user's cache. Someone who can write that partition can put
back an older batch this device saw, paired with the ETag the source
serves now and with a lower floor: the source then answers 304, and the
device takes that batch, online or offline, kept documents or not, while
it passes the batch checks above. For a batch from the network source
the 24 hour staleness rule bounds that window: one issued more than 24
hours ago is refused. A `file://` bundle's batch is exempt from that
rule: its own expiry decides (see
[Bundles](device.md#bundles-installing-with-no-network)).
This is not new with the document cache, which holds only documents a
verified batch names by sha256.

Nothing unsigned is ever loaded, nothing is compiled, and no fallback
skips a check. An online batch must pass the batch checks above, judged
against the device clock.

A device does not wait for NTP before an online install: right after
boot, NervesTime's saved or estimated time is usually close, and the
checks above decide. That is a trade-off. While the clock is not
NTP-synchronized and runs behind, a batch that has already expired in
real time can still be accepted. The 24 hour freshness rule bounds how
old such a batch can be against the device's own clock, and the sequence
floor keeps it from being older than one this device already saw. When a
check does refuse the batch or the signing key list for the clock (a
clock refusal in the tables above) before NTP has answered, the call says
to wait for NTP and returns `{:error, {:clock_unsynchronized, now}}`. A
device whose clock is behind a new list's `issued` gets this; once NTP
has set the clock, the same call works. A synchronized clock keeps the
full protection.

## CA certificates

An `https` source is verified with the first of these that exists:

1. `cacerts_path` in the config;
2. the file in `PRECOMPILED_CACERTS_PATH` or `HEX_CACERTS_PATH`;
3. the system's own store (`:public_key.cacerts_get/0`);
4. the `castore` package's bundle, when it is in the firmware.

With none of them, the call fails with `no CA certificates`.

Many Nerves systems ship their own store (`nerves_system_qemu_aarch64`
does). Add `castore` for a system whose store is empty, or to not depend
on it. `mix igniter.install precompiled --device` adds `castore` unless
the project already depends on it.
