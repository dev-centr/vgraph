<div id="readme-top"></div>

<div align="center">

<a href="https://github.com/dev-centr/vgraph/graphs/contributors"><img src="https://img.shields.io/github/contributors/dev-centr/vgraph.svg?style=for-the-badge" alt="Contributors"></a>
<a href="https://github.com/dev-centr/vgraph/network/members"><img src="https://img.shields.io/github/forks/dev-centr/vgraph.svg?style=for-the-badge" alt="Forks"></a>
<a href="https://github.com/dev-centr/vgraph/stargazers"><img src="https://img.shields.io/github/stars/dev-centr/vgraph.svg?style=for-the-badge" alt="Stars"></a>
<a href="https://github.com/dev-centr/vgraph/issues"><img src="https://img.shields.io/github/issues/dev-centr/vgraph.svg?style=for-the-badge" alt="Issues"></a>
<a href="https://github.com/dev-centr/vgraph/blob/main/LICENSE"><img src="https://img.shields.io/github/license/dev-centr/vgraph.svg?style=for-the-badge" alt="License"></a>

<h3 align="center">vgraph</h3>

<p align="center">
In-memory scratchpad workspace for AI agents that isolates speculative file edits until reviewed and flushed cleanly to disk.
<br /><br />
<a href="https://github.com/dev-centr/vgraph/issues">Report Bug</a>
&middot;
<a href="https://github.com/dev-centr/vgraph/issues">Request Feature</a>
</p>

</div>

<p align="center">
  <img src="docs/architecture.svg" alt="Four-layer vgraph architecture separating the RAM VFS, Vgraph CoW overlay engine, hash-chained event log, and reconstructive chat journal outside the target repository until signed-off flush" />
</p>

<details>
<summary>Table of Contents</summary>

- [In Plain English](#in-plain-english)
- [How It Works (Technical)](#how-it-works-technical)
- [Benchmark](#benchmark-vgraph-bench---edits-50)
- [CLI Usage](#cli-usage)
- [Build & Test](#build--test)
- [Built With](#built-with)
- [License](#license)

</details>

## In Plain English

When several AI agents experiment on a codebase at once, writing every half-baked draft straight to your project folder triggers file-watcher storms, leaves stray edits behind, and slows everything down with repeated disk writes.

`vgraph` gives agents a fast **in-memory scratchpad** outside your repo. Agents can try ideas, compare versions, and record what changed in a tamper-evident log while your real files stay completely untouched. Only after a version is approved (or explicitly forced) does `vgraph` write the final files safely to disk in one clean batch.

It is distinct from:

- [`dev-centr/repo-drive`](https://github.com/dev-centr/repo-drive), which mounts Git history and remote repositories for browsing.
- `connectome-fs/connectome-fs`, which is a persistent GUID graph filesystem substrate.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## How It Works (Technical)

`vgraph` is an experimental high-throughput **in-RAM worktree VFS**, **copy-on-write Vgraph overlay engine**, **append-only hash-chained event log**, and **reconstructive chat-delta journal** written in D with [tgc](https://github.com/dlang-supplemental/tgc) thread-local garbage collection.

### 1. Why Blobs Stay Outside Graph Nodes

Graph structures excel at traversing relationships (`file` -> `symbol`, `file` -> `depends_on`, `file` -> `authored_by`, `agent` -> `signed_off`, `cross_repo_link`). Embedding raw file contents or large binary payloads inside graph nodes causes serialization bloat, index write amplification, and memory overhead on every structural query.

In `vgraph`:

- **`source/vgraph/vfs.d` (`RamVfs` + `BlobStore`)** stores raw file bytes in a SHA-256 content-addressed RAM store (deduplicated across repeated edits or identical files).
- **`source/vgraph/graph.d` (`VgraphEngine`)** stores only metadata, structural edges, `content_sha256`, and `snapshot_version` (enforcing a 4 KB attribute cap so blobs cannot leak into graph nodes).
- Every `verify-log` and `overlay diff` checks strict ID/version/digest alignment between VFS entries and Vgraph file/symbol nodes to catch silent drift.

### 2. RAM Speed vs. External Tool Compatibility

Keeping mutable working state in an external workspace directory (`%LOCALAPPDATA%\vgraph\workspaces\<hash16>` on Windows or `$XDG_STATE_HOME/vgraph/workspaces/<hash16>` on POSIX) guarantees **zero directory pollution** in `<repo_root>` during speculative edits and avoids IDE/watcher storms and repeated intermediate `fsync` calls.

The deliberate trade-off:

- Compilers, linters, debuggers, `git`, and external agent harnesses **cannot see uncommitted RAM overlay edits** until `vgraph flush <overlay> --to-disk` materializes them atomically (sibling temp file + `fsync` + atomic replace/rename).
- Sign-off is enforced **per snapshot version**: editing an overlay advances `currentVersion`, invalidating prior approvals; any explicit `rejected` sign-off on that version vetoes flush unless `--force` is supplied.
- The opt-in `VersionGatedAsyncWriter` (using a `tgc.Region` for cross-thread payload safety) rejects stale background writes whose version lags either live RAM state or the highest already-flushed disk version.

### 3. Durability Tiers & Honest Reconstruction

| Tier | What Is Persisted | Crash / Loss Semantics |
| --- | --- | --- |
| `ephemeral_ram` | In-RAM blobs, Vgraph overlay, and optional in-RAM event chain (used on hot benchmark loops) | Fastest; volatile micro-edits lost on crash |
| `hash_and_chat_journal` | Append-only SHA-256 hash-chained `event-log.jsonl` + unified-diff `chat-journal.jsonl` + persisted state outside `<repo_root>` | Tamper/bit-rot/order detectable; unpersisted or omitted patches reported as `unrecoverable` |
| `flushed_snapshot` | Signed-off (or explicitly forced) changes materialized atomically into `<repo_root>` via temp + `fsync` + rename | Durable on disk and visible to external tools |

`vgraph reconstruct` replays `chat-journal.jsonl` deltas **strictly from base `<repo_root>`** (never consulting the VFS blob cache) into `--out-dir DIR` and verifies resulting SHA-256 digests against `event-log.jsonl`. It reports each path honestly as:

- `exact_match` — replayed bytes match the hash-chained event log SHA-256 digest.
- `diverged` — patch applied, but resulting SHA-256 differs from the event log expectation.
- `unrecoverable` — missing journal record, `patch_status=omitted`/`binary_omitted`, `before_hash` mismatch, or failed hunk apply.
- `reconstructed_unverified` — replayed from journal with no matching event log expectation.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Benchmark (`vgraph bench --edits 50`)

Measured on Windows (LDC 1.42.0, `debug` build, 50 edits across 5 files with 4 repeated payloads):

| Metric | In-RAM VFS + Vgraph + 1 Flush | Direct Real-Disk Atomic Writes |
| --- | --- | --- |
| Wall-clock total | `12.47 ms` (`2.64 ms` edits + `9.83 ms` flush) | `97.98 ms` |
| Flush batches / writes | `1` batch (`5` files written) | `50` individual writes |
| `fsync` / `FlushFileBuffers` calls | `5` | `50` |
| Unique blobs / dedup hits | `46` unique / `4` dedup hits | n/a |
| Speedup | **7.86x** | baseline |
| Integrity & final SHA-256 match | `OK` (`overlay`, `log_verify`, `alignment`, `final_hashes_match`) | baseline |

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## CLI Usage

```sh
vgraph init <repo_root> [--state-dir DIR] [--json]
vgraph overlay create|list|diff|drop|merge <name> [--into TARGET] [--repo DIR] [--state-dir DIR] [--agent ID] [--json]
vgraph edit <overlay> <rel_path> (--from-file F | --content S | --delete) [--agent ID] [--tool-summary S] [--prose-ref S] [--repo DIR] [--state-dir DIR] [--json]
vgraph signoff <overlay> --agent ID [--status approved|rejected] [--note S] [--repo DIR] [--state-dir DIR] [--json]
vgraph flush <overlay> --to-disk [--require-signoff] [--force] [--async] [--no-fsync] [--repo DIR] [--state-dir DIR] [--json]
vgraph verify-log [--overlay NAME] [--repo DIR] [--state-dir DIR] [--json]
vgraph reconstruct <overlay> --out-dir DIR [--repo DIR] [--state-dir DIR] [--json]
vgraph bench [--edits 50] [--state-dir DIR] [--json]
```

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Build & Test

Requires LDC (`ldc2`), `dub`, and the sibling checkout `../../dlang-supplemental/tgc` (matching `dev-centr/harness/dub.sdl` conventions).

```sh
dub test --compiler=ldc2 --config=unittest
dub build --compiler=ldc2 --config=application
```

Note: For publishing to the DUB registry later, switch the local `tgc` path dependency in `dub.sdl` to the published registry version (`version="~>0.2.1"`). `vgraph` stays MIT-licensed with only `tgc` (BSL-1.0) as a dependency.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Built With

- **Runtime:** D (`ldc2`), `tgc` (thread-local GC, BSL-1.0)

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## License

MIT License — see [LICENSE](LICENSE).
