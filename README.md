# Abyssal

Immutable, compressed dataset storage built on **ZFS** and **DwarFS**.

Abyssal packages large directory trees into immutable dataset artifacts (such as `.dwarfs`) stored on ZFS pools, combining aggressive compression with strong integrity guarantees.

The system focuses on **reproducible datasets**, efficient storage usage, and predictable performance when working with very large data collections.

---

# Getting Started

Abyssal is a single Elixir service (`manager/`) plus its gRPC contract
(`proto/`). It owns the dataset lifecycle, the external API, DwarFS FUSE
mounts, and ZFS monitoring (extends
[jgtux/grpc-zfs-monitor-demo](https://github.com/jgtux/grpc-zfs-monitor-demo)).
DwarFS itself is used through its stable CLIs (`mkdwarfs` to build
archives, the `dwarfs` FUSE driver to mount them), not a native binding.

Requirements: Elixir ≥ 1.20 on OTP ≥ 29 (manifest signing uses
`:crypto`'s `mldsa65`, which older OTP releases don't ship),
[DwarFS](https://github.com/mhx/dwarfs)
(`mkdwarfs`, `dwarfs`, `dwarfsck`; distro package or an upstream static
release, CI pins one), and `fuse3`. The `zfs` CLI is an additional
requirement only for the ZFS release store described under Release Store
below.

```sh
# Terminal 1: the manager. Mounts go under ABYSSAL_MOUNT_ROOT
# (default /mnt/abyssal, which must be writable by this user).
cd manager && mix deps.get
ABYSSAL_MOUNT_ROOT=/tmp/abyssal-mnt mix run --no-halt

# Terminal 2: the CLI, driving the manager over gRPC
cd manager && mix escript.build && ./abyssal demo
```

`demo` publishes `testdata/hello/` as a dataset (which mounts it), reads a
byte range back out through the API, and compares it against the source
file. `demo --encrypt` runs the same check against an
encrypted dataset, verifying the raw key, recovery phrase, and Shamir
shares each independently decrypt correctly; see Encryption below.

---

# Release Store

Published artifacts live under `<release root>/<name>/<version>/`. What
that directory *is* depends on `ABYSSAL_RELEASE_BACKEND`:

| Backend | `name/version` is | Needs |
|---------|-------------------|-------|
| `dir` (default) | a plain directory under `ABYSSAL_RELEASE_ROOT` | a writable path |
| `zfs` | a ZFS dataset `<parent>/<name>/<version>` | a pool, `zfs` on PATH, root or `zfs allow` |

The default is `dir` because it needs no pool. `zfs` is what makes the
Immutability claim mechanical rather than a convention. One-time setup:

```sh
# the parent dataset releases live under; its mountpoint becomes the
# release root, so every <name>/<version> path resolves inside the pool
zfs create -o mountpoint=/srv/abyssal tank/abyssal

# then point the manager at it
ABYSSAL_RELEASE_BACKEND=zfs \
ABYSSAL_RELEASE_ZFS_DATASET=tank/abyssal \
mix run --no-halt
```

The parent must already exist and must have a managed mountpoint —
`mountpoint=legacy` or `none` is refused rather than guessed at, since a
path ZFS does not manage would put a dataset's contents outside the
dataset.

On this backend a publish does three things beyond building the archive:

- `zfs create -p <parent>/<name>/<version>` — one dataset per published
  version (the `<name>` container is created on the way)
- `zfs set compression=<...>` from the compression profile: `lz4` for
  Balanced, `off` for Hot and Archive — the `.dwarfs` artifact is already
  compressed by `mkdwarfs`, so ZFS compressing it again mostly buys a
  decompression on every read
- `zfs snapshot <dataset>@published`, after the artifact and manifest are
  written

Publishing a name/version that already exists is refused with
already_exists on this backend, because a ZFS dataset cannot be rewritten
in place. The `dir` backend keeps its overwrite behavior. A publish that
fails after the dataset was created destroys it again, so the retry is not
blocked by a name squat.

The manifest records `zfs_dataset` and `zfs_snapshot` so the dataset is
findable from the manifest alone — the intended source for a future
`zfs send` replication.

---

# Philosophy

Abyssal is built around a few core principles.

## Immutability

Datasets are published as immutable artifacts.
Once a dataset version is published, it cannot be modified.

This enables:

- reproducible experiments
- deterministic pipelines
- safe replication
- efficient caching

## Compression-first storage

Datasets are packaged using **DwarFS**, enabling strong compression and deduplication-like benefits across similar files.

ZFS may optionally apply additional compression depending on the selected storage strategy.

## Integrity over convenience

ZFS provides strong guarantees for storage integrity.

Key mechanisms include:

- end-to-end checksums
- ARC / L2ARC caching
- background scrubbing
- snapshotting
- replication

Abyssal treats ZFS as the **source of truth for storage reliability**.

On top of that, every mount checks the artifact against the manifest: the
published `archive_sha256` (the hash of the bytes actually stored, so
ciphertext for an encrypted dataset) is recomputed before the dwarfs
driver is handed the file, and a mismatch is refused as `data_loss` with
nothing mounted. This is what covers the `dir` release backend, where no
ZFS scrub is watching. `ABYSSAL_VERIFY_ON_MOUNT=false` turns it off for a
store whose storage layer already verifies; a publish skips it right
after hashing the same bytes itself.

This is a **corruption** check, not authenticity: a digest stored next to
the data it describes cannot prove who wrote either. A tampered archive
plus a rewritten manifest would verify. Provenance comes from the manifest
signature instead — see Authenticity below for how signing and trusted
keys work.

```sh
./abyssal verify --name mydata --version v1 [--key <hex> | --phrase "words..." | --shares ...]
```

is the on-demand form, and it adds the check the digest cannot do:
DwarFS's own per-block checksums via `dwarfsck --check-integrity`, which
names the failing section instead of just "this file differs". An
encrypted archive's integrity is its AES-GCM tag, which needs the key, so
there `blocks` is reported `unverified` without key material (the digest
still is checked) and the tag is verified when a key is supplied.

At startup every plaintext dataset is verified before it is mounted; that
scan runs in its own process, so the manager keeps answering RPCs while it
hashes its store.

Reads are time-boxed (`ABYSSAL_READ_TIMEOUT_MS`, default 10000): a corrupt
block behind a FUSE mount makes a read hang rather than fail, and the
deadline is what keeps that from pinning a gRPC handler.

---

# Architecture

Abyssal separates the system into several logical layers.

```
Application / Client
        │
        ▼
Abyssal Manager
        │
        ▼
Filesystem Access Layer
(VFS → FUSE → DwarFS)
        │
        ▼
ZFS Storage Layer
(checksums, ARC cache, snapshots)
        │
        ▼
      Disk
```

In this architecture:

- **DwarFS** exposes compressed datasets as filesystems
- **ZFS** provides integrity, caching, and storage management
- **Abyssal** orchestrates dataset lifecycle and publishing

---

# Dataset Lifecycle

A dataset goes through several stages before it becomes available.

```
Raw dataset
    │
    ▼
Artifact build
(DwarFS packaging)
    │
    ▼
Published artifact
(.dwarfs + manifest)
    │
    ▼
Stored in ZFS releases dataset
    │
    ▼
Consumed through mount or API
```

Artifacts are immutable once published.

---

# Encryption

Dataset encryption is **opt-in** (`publish --encrypt`) and per-dataset: each
publish generates its own random AES-256-GCM key, and the whole `.dwarfs`
archive is encrypted at rest under that key.

The manager never stores keys. At publish time it prints the raw key once:
save it, or one of the recovery forms below, or the dataset becomes
unreadable:

- **Recovery phrase**: a 24-word BIP39-style mnemonic encoding the key
  directly (no PBKDF2 stretching; this recovers one fixed key, not a wallet
  seed tree).
- **Key splitting**: Shamir's Secret Sharing, k-of-n threshold (default
  3-of-5). Any `k` of the `n` shares reconstruct the key; fewer than `k`
  reveal nothing about it.

Recovery isn't a separate "disaster" code path: every `read-range` and
`mount` call supplies key material in one of three equivalent forms
(`--key`, `--phrase`, or `--shares`), and the manager resolves whichever
was given down to the raw key. A wrong key and an insufficient set of
shares are caught the same way: the AES-GCM authentication tag fails and
the request is rejected. (A mistyped phrase is usually caught even
earlier, by the phrase's own checksum.)

Encrypted datasets are never mounted automatically. Mounting one decrypts
the archive into `ABYSSAL_DECRYPT_ROOT` (RAM-backed tmpfs by default:
`/dev/shm/abyssal`, mode `0700`/`0600`), so plaintext never touches
persistent storage, for as long as it stays mounted. The key therefore
gates *mounting*: while mounted, anything allowed into the mountpoint can
read it. API reads still require the key on every call, checked against
the key it was mounted with. `unmount`, or stopping the manager, wipes the
decrypted copy; a crashed manager's leftovers are cleaned up on its next
start.

Known limitation: the whole archive is one AES-GCM message, so mounting
an encrypted dataset briefly needs about twice its size in RAM (OTP's
`:crypto` has no streaming AEAD) on top of the tmpfs copy. A chunked
format is the fix if datasets outgrow that.

```sh
./abyssal publish --name mydata --version v1 --source ./data \
  --encrypt --recovery both --shamir-threshold 3 --shamir-shares 5

./abyssal read-range --name mydata --version v1 --entry file.txt \
  --offset 0 --length 100 --key <hex from publish>

./abyssal mount --name mydata --version v1 --phrase "24 words..."
./abyssal unmount --name mydata --version v1

./abyssal recover-key --shares <share1> --shares <share2> --shares <share3>
```

---

# Authenticity

A digest or a checksum can say the bytes are intact. It cannot say *who*
published them: whoever can rewrite the archive can rewrite the manifest
too. That is what a manifest signature is for, and it is what makes
the difference between "this dataset is unchanged" and "this dataset is
still the one you published".

Signing is **opt-in**, one ML-DSA-65 identity per manager (NIST FIPS 204,
via OTP's own `:crypto` -- no dependency, no external binary):

```sh
# once, on the manager host: generate an identity. Prints the key id
# (sha256 of the public key, hex) and writes the public key next to it.
./abyssal keygen --identity-key ~/.abyssal/id_ml-dsa-65

# run the manager with that identity, and a place verifiers trust keys from
ABYSSAL_IDENTITY_KEY=~/.abyssal/id_ml-dsa-65 \
ABYSSAL_TRUSTED_KEYS_DIR=~/.abyssal/trusted \
mix run --no-halt

./abyssal publish --name mydata --version v1 --source ./data --sign
```

`publish --sign` with no identity configured is refused (`failed_precondition`),
not silently downgraded to an unsigned publish.

**What is signed:** the canonical JSON of *every* manifest field except the
signature fields themselves -- `archive_sha256`, `entries`, the encryption
fields, `compression_profile`, the ZFS fields and `signer_key_id`. Change
any claim after signing and the signature fails even if the archive is
untouched. (Entries keep their order: it is part of the claim.)

**What trust means:** a verifier trusts a key by having its `.pub` file in
`ABYSSAL_TRUSTED_KEYS_DIR` (default `~/.abyssal/trusted`), matched by
content -- sha256 of the key -- whatever the file is called. Nothing inside
a manifest can make a key trusted; copying the file in is the trust
decision, and you should have gotten it from the publisher out of band.

```sh
./abyssal verify --name mydata --version v1 [--require-signature]
```

reports one of:

| `signature:` | meaning |
|---|---|
| `ok (<key id>)` | the manifest verifies under a trusted key |
| `unsigned` | no signature at all |
| `untrusted` | signed, but by a key this verifier has not been told to trust |
| `failed` | signed and the signature does not match the manifest |

`--require-signature` turns `unsigned` into a failed verification. Without
it, `verify` checks integrity and reports the signature status but still
succeeds on an unsigned dataset -- most datasets are unsigned.

To make that the manager's policy rather than a per-command flag, run it with
`ABYSSAL_REQUIRE_SIGNATURE=true`: then `verify` reports an unsigned dataset as
`signature: required`, and the manager refuses to publish one (`publish --sign`
is required, `failed_precondition` otherwise) or to mount one (a signed
manifest from an untrusted key is `permission_denied`, a bad signature
`data_loss`). This is the control for the downgrade below: without it there
is nothing that separates "never signed" from "signature stripped".

Rotating the identity is a trusted-keys operation, not a code change: publish
under the new key, give verifiers its `.pub` file *before* switching the
manager over (`ABYSSAL_IDENTITY_KEY` is a path -- point it at the new key),
and keep the old `.pub` in the trusted set for as long as datasets signed by
it exist. The trusted set holds any number of keys; removing a `.pub` is the
only revocation there is, and it makes *every* dataset that key ever signed
`untrusted`. `abyssal keygen` and `Identity.load_private/1` warn when the
private key file is readable by group/others -- chmod 600 it.

The private key file can be passphrase-encrypted (PBKDF2-HMAC-SHA256, 600k
iterations, then AES-256-GCM; the KDF parameters travel in the file):

```sh
./abyssal keygen --identity-key ~/.abyssal/id_ml-dsa-65 --passphrase-file ~/.abyssal/pass
ABYSSAL_IDENTITY_PASSPHRASE_FILE=~/.abyssal/pass mix run --no-halt
```

Prefer the `_FILE` form to `ABYSSAL_IDENTITY_PASSPHRASE`: `/proc/<pid>/environ`
is readable by the same user and an env var leaks into crash dumps and
child processes. A locked key is never a silent skip: `publish --sign` is
refused with `failed_precondition` naming the passphrase variable.

Known limits: one identity per manager (every publish from it is signed by
the same key); no rotation or revocation, so a leaked key can only be
trusted or distrusted by editing the trusted keys directory; and a
signature proves who published a manifest, not that the publisher's
machine was uncompromised.

Two attack shapes worth knowing about, both covered by tests:

- **Stripping the signature is a downgrade.** Delete the three signature
  fields and what is left is a valid unsigned manifest: the verifier has no
  memory of "this dataset was supposed to be signed". Only
  `--require-signature` (or a policy that checks the signature column)
  separates "never signed" from "had its signature stripped". There is no
  per-dataset expectation of which key should have signed it — the trusted
  set is global to the verifier.
- **A manifest cannot be replayed as another dataset.** The manifest's
  name/version must match the release directory it was loaded from
  (`manifest_mismatch` otherwise), and the version fields are inside the
  signed payload — so a signature from `hello@v1` cannot be re-pointed at
  `hello@v2` either.

---

# Network Exposure

The gRPC API has no transport security (plaintext HTTP/2, no TLS). Two
defaults bound who can reach it:

- it binds **127.0.0.1** unless `ABYSSAL_BIND_IP` says otherwise (e.g.
  `ABYSSAL_BIND_IP=0.0.0.0` to expose it deliberately);
- with `ABYSSAL_AUTH_TOKEN` set, every RPC must carry
  `authorization: Bearer <token>` in its metadata or is rejected
  `unauthenticated`. The CLI sends it from the same env var.

What that does and doesn't buy: with no token and a non-loopback bind,
anyone who can reach the port can publish and can read any *plaintext*
dataset (encrypted datasets still require their key on every call). The
token is one static shared secret sent in the clear -- it stops a local
process, a port forward or a misconfigured firewall, and is not a
substitute for TLS on an untrusted network. The honest deployments are:
loopback, or a trusted network plus the token.

---

# Post-Quantum Cryptography

> **Partly built, partly designed.** Manifest signing is real as of
> Authenticity (above): ML-DSA-65 (`:crypto`'s `mldsa65`) over the manifest,
> opted in per publish with `publish --sign`, checked by `verify`. What is
> still design only below: `--kem-wrap`, `--hybrid-kem`, PQC-aware recovery
> phrases, and the manifest fields that would carry a wrapped key. There is
> no `--verify` command as this section describes it — verification lives
> in `abyssal verify`, whose signature column reports the result.

AES-256-GCM remains secure against quantum computers (Grover's algorithm reduces its effective security to 128 bits, still safe). The risk is **key distribution**: a quantum attacker who captures a dataset key today could decrypt the archive later. PQC hardens the key layer without touching the performant AES-GCM data path.

## ML-KEM key wrapping

When a key must leave the manager (shared with a collaborator, backed up to a remote vault, or stored in a manifest), wrap it under ML-KEM-768 instead of exposing the raw AES key.

```sh
./abyssal publish --name mydata --version v1 --source ./data \
  --encrypt --kem-wrap --recovery both --shamir-threshold 3 --shamir-shares 5
```

The AES key is encrypted to an ephemeral ML-KEM public key. The ML-KEM secret key is split via Shamir's Secret Sharing (default 3-of-5). To read, a caller reconstructs the ML-KEM secret from shares, decapsulates the AES key, and decrypts as usual.

```sh
./abyssal read-range --name mydata --version v1 --entry file.txt \
  --offset 0 --length 100 --kem-shares <s1> --kem-shares <s2> --kem-shares <s3>
```

## Hybrid mode (recommended during transition)

Combine X25519 + ML-KEM-768 via HKDF so that breaking either primitive alone is insufficient:

$$K_{\text{final}} = \text{HKDF-SHA-256}(K_{\text{X25519}} \parallel K_{\text{ML-KEM-768}} \parallel \text{context})$$

Enable with `--hybrid-kem`.

## ML-DSA manifest signatures

Sign the dataset manifest at publish time to prove provenance and prevent manifest tampering.

```sh
./abyssal publish --name mydata --version v1 --source ./data \
  --encrypt --sign --identity-key ~/.abyssal/id_ml-dsa-65
```

```sh
./abyssal read-range --name mydata --version v1 --entry file.txt \
  --verify --identity-key <publisher-pubkey> \
  --kem-shares <s1> --kem-shares <s2> --kem-shares <s3>
```

ML-DSA-65 (NIST Level 3) produces ~3.3 KB signatures stored in the manifest, not per-block.

## Recovery phrases

PQC-aware recovery extends the existing BIP39 mnemonic to encode both the AES key and the ML-KEM secret key seed, or derives both deterministically from a single master seed via HKDF. One phrase still recovers everything.

## Migration

| Phase | Action |
|-------|--------|
| Now | Audit where AES keys are transmitted or stored outside the manager |
| Next | Add `--kem-wrap` and `--hybrid-kem` options |
| Later | Add `--sign` / `--verify` for manifest provenance |
| Post-2030 | Make PQC wrapping the default |

PQC fields in the manifest are optional: older clients ignore them and fall back to legacy key material.

---

# Compression Profiles

Abyssal allows selecting compression strategies when publishing datasets.

Profiles define how artifacts are built and how they are stored.

## Hot

Optimized for **read throughput and low CPU overhead**.

- **DwarFS:** `-l 4` (`zstd:11`, 4 MiB blocks)
- **ZFS:** `off`

Best for:

- frequently accessed datasets
- ML training workloads
- active research environments

This profile prioritizes **fast decompression and minimal read latency**.

## Balanced

General-purpose profile providing **good compression with moderate CPU cost**.

- **DwarFS:** `-l 8` (`lzma:9`, 16 MiB blocks)
- **ZFS:** `lz4`

Best for:

- regularly accessed datasets
- internal research data
- most production workloads

Balanced is intended to be the **default profile**, offering a compromise between storage efficiency and read performance.

## Archive

Optimized for **maximum storage efficiency**.

- **DwarFS:** `-l 9` (`lzma:9`, 64 MiB blocks)
- **ZFS:** `off`

Best for:

- rarely accessed datasets
- historical archives
- long-term storage

Using **LZMA** can significantly reduce dataset size but increases decompression time and CPU usage.  
It is therefore recommended only for datasets that are **rarely accessed**.

`mkdwarfs -l` is not a dial: each level bundles a different compression
algorithm *and* block size, which is why Balanced is `-l 8` rather than the
midpoint `-l 7` — at 64 MiB of text, `-l 7` takes 18.6 s for 7.2x while
`-l 8` takes 12.9 s for 7.6x. See Benchmarking.

---

# Dynamic Compression Behavior

Automatic selection stays at **balanced** at any pool usage. An earlier
design escalated to stronger profiles as a pool filled (70% → stronger,
85% → archive); it was removed after measuring what that actually bought:

```
Pool usage < 70% → balanced    (unchanged)
Pool usage > 70% → balanced    (was: archive)
```

On 64 MiB of text, level 9 over level 8 is 3% of archive size for 3.8x the
publish CPU; on a 30%-incompressible dataset it is 0% for 2.6x. Ratio
saturates while the cost per extra point explodes, and capacity is the wrong
lever anyway — compression level saves kilobytes where retention or another
pool saves gigabytes. Existing artifacts remain immutable, and a stronger
profile is always available explicitly per publish.

A capacity-aware policy would have to look at the artifact's own
compressibility (manifest `entries` vs. archive size) rather than the pool,
which is where this goes if it comes back.

---

# Benchmarking

`manager/bench/publish_read.exs` measures what the profiles cost and buy:
publish time, archive size, cold mount time, sequential/random/small-file
read latency, through the real mkdwarfs + FUSE + pread path.

```sh
cd manager
mix run --no-start bench/publish_read.exs --size-mb 128 --mix text
```

`--mix` picks the dataset shape: `mixed` (default, 30% incompressible),
`text` (what the profiles are for), `random` (the floor no compression
level can beat). `--no-start` keeps it off a running manager's roots and
port; everything happens in a throwaway directory that is removed at the
end.

Two things to read the numbers with. The corpus is synthetic and its ratios
are *not* a prediction for your data: the text mix is a 25-word vocabulary
with a ~11x entropy ceiling and measures 5.8x/7.6x/7.7x for hot/balanced/
archive, where a real 342 MiB directory (an emacs tree: elisp, byte-code,
images) measures 2.1x/2.2x/2.3x. And it must be dedup-free or it measures
dedup instead of compression — the harness hashes every 64 KiB slice and
refuses to report if fewer than 99% are distinct.

Run it against a real directory before quoting a ratio anywhere.

# Access Modes

Abyssal supports two ways of accessing datasets.

## Mounted mode

Datasets are mounted via **FUSE + DwarFS**, one mount per published
version:

```
/mnt/abyssal/<name>/<version>/
```

Applications can use normal filesystem operations. Plaintext datasets are
mounted when published and again whenever the manager starts; encrypted
ones only via `mount` with key material (see Encryption).

Best for:

- POSIX tools
- scripts
- compatibility

## On-demand mode

Datasets are accessed via API (gRPC `ReadRange` today; HTTP range reads
planned). The client retrieves only the required portions of the dataset.
Reads are served straight from the dataset's mount with `pread`, so they
share the DwarFS block cache with mounted-mode readers.

Advantages:

- avoids filesystem metadata overhead
- efficient remote access
- better control over caching

---

# Observability

Abyssal aims to expose operational metrics for monitoring and performance analysis.

Potential metrics include:

- read operations per second
- dataset access frequency
- compression ratios
- ARC cache hit ratio
- storage pool usage
- latency statistics

These metrics can be integrated with systems such as:

- Prometheus
- Grafana

---

# Storage Maintenance

Recommended operational practices include:

- periodic **ZFS scrubs**
- monitoring pool health (SMART + `zpool status`)
- replication using `zfs send` / `zfs receive`
- dataset retention policies

---

# Project Status

Abyssal is currently in **early experimental development**.

Working today: publish a directory as a dataset (via `mkdwarfs`), mount
it via the DwarFS FUSE driver, and read byte ranges back out of it over
gRPC; see Getting Started above. Optional per-dataset encryption
(AES-256-GCM) with recovery via a BIP39-style phrase and/or Shamir's Secret
Sharing; see Encryption above. Compression profiles (Hot/Balanced/Archive)
can be selected explicitly per publish, or left to the default-balanced
automatic policy (see Compression Profiles and Dynamic Compression Behavior
above — there is no capacity-based escalation, deliberately). The release
store can be a plain directory or
real per-version ZFS datasets with a `@published` snapshot each; see
Release Store above.

Not yet built: HTTP range reads, retention/replication (`zfs send`
receive), the PQC key layer described under Post-Quantum Cryptography.

Current focus areas:

- DwarFS + FUSE performance testing
- compression strategy evaluation
- replication and retention on top of the ZFS release store

---

# License

This project is licensed under the **BSD-3 Clause license**.

See the `LICENSE` file for full details.

---

# Logo Concept

Planned logo:

A **bacteriophage-inspired creature** with subtle abyssal horns, referencing the FreeBSD Beastie while evoking a deep-storage organism that attaches to datasets.
