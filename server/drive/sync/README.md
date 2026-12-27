# Perimetr Drive offline folder · isolated QA

This foreground Python 3.9+ client uses the standard library on Linux and
macOS. It needs a private local filesystem with stable inode numbers,
descriptor-relative operations, directory locking and sync, and exclusive
rename via libc (`renameat2` on Linux or `renameatx_np` on macOS). It stops
if those operations fail. Windows is unsupported. There is no installer,
service, login item or background process.

## Start explicitly

Use a fresh synthetic Base QA fixture with a writable root. The endpoint must
be the trusted Base listener on the same machine. From the Drive checkout,
substitute the fixture's root ID and choose a **nonexistent** sandbox under a
private physical parent directory. Each invocation prompts without echo.

```sh
box="$HOME/drive-qa-1"
root=0123456789abcdef0123456789abcdef
url=http://127.0.0.1:47631/dav/
sync/drive_sync.py init "$box" qa_alice "$root" "$url"
sync/drive_sync.py once "$box" qa_alice "$root" "$url"
sync/drive_sync.py run  "$box" qa_alice "$root" "$url" 30
```

`init` only creates local state. It refuses **any** existing target, including
an empty directory. Use the same device password from the first invocation.
Add and edit synthetic content only inside `$box/files/`, including while
offline. Everything there, including hidden files, participates. `once` does
one pass. `run` starts immediately, waits 1–3600 seconds between successful
passes (default 30) and stops on the first error or Ctrl-C. Restart explicitly
after checking a failure. Messages are in Russian.

For the integration runner, supply the password from the synthetic provisioning
step as ASCII bytes in memory. This example opens an anonymous pipe per command.

```python
import subprocess

def drive_pass(box, account, root, url, device_bytes):
    for command in ("init", "once"):
        subprocess.run(["sync/drive_sync.py", command, str(box), account, root, url],
                       input=device_bytes + b"\n", check=True)
```

Use only a hidden terminal prompt or one password line on a pipe. Never put
the password in command arguments, environment variables, files, shell history
or logs. Disable request logging and tracing in the lab. A regular input file
and an echoing prompt fallback are rejected.

## Identity and wire contract

Base QA-3 uses the [Drive interface](../docs/interface.md) at
`perimetr.base.drive/0.1.0-qa.1`. The wire assumptions follow the adjacent
Base checkout's `docs/drive-qa.md`, `dav.ex` and `drive_wire.ex`.

* Only literal `http://127.0.0.1:PORT/dav/` with canonical decimal port
  1024–65535. Each request opens a direct HTTP connection with a ten-second
  socket timeout. No proxy lookup, forwarding, redirect following, cookies,
  URL credentials or discovery. Plain loopback HTTP cannot authenticate the
  listening process. Control the port and trust the local host.
* HTTP Basic on every request uses the 32 lowercase hex root ID and the
  43-character device password from the Base Finder flow (ASCII letters,
  digits, underscore and hyphen). Never use a Base login password or session.
  The local account label uses 1–128 ASCII letters, digits, underscores or
  hyphens. DAV exposes no employee ID. The runner must pair the right label
  with the issued device. The journal MAC uses an in-memory key derived by
  HMAC-SHA256 from that device password, the format version, label, exact
  URL, root and sandbox directory identities. Changing even just the device
  on a shared root fails before connecting. Rotation, a mistyped initial
  password or a new fixture requires a fresh sandbox.
* Paths start at `/dav/` and use NFC UTF-8 components with uppercase percent
  escapes outside the URI unreserved set. Collections end in a slash.
  Empty-body PROPFIND with Depth 1 requests the expected collection ETag
  via If-Match, except the first read after MKCOL. Expect 207 UTF-8 DAV
  multistatus with the target first and only immediate children. Each response
  must have a canonical href, one successful propstat (`HTTP/1.1 200 OK`) and
  Base's fixed property set. Validate displayname, resourcetype, getcontenttype,
  getcontentlength and getetag. Require getlastmodified, supportedlock and
  lockdiscovery fields but leave lock enforcement to Base. Reject DTDs, duplicate
  identities, unexpected paths, conflicting names and incomplete scans.
* Strong ETags are quoted `"id-version"` with a 32-digit lowercase hex node
  ID, zero for folders and 1–2147483647 for files. GET with exact If-Match
  requires 200, the same tag and the listed byte count. Successful responses
  require a single Content-Length (optional on 204), no transfer or content
  encoding and no ranges.
* Create with If-None-Match `*`. Empty MKCOL requires 201 followed by a
  checked listing. PUT requires 201 and version 1. Edit by PUT with the exact
  If-Match and require 204, unchanged ID and version incremented by one.
  MOVE uses the exact source If-Match, an absolute `/dav/…` Destination and
  Overwrite F. Expect 201. All successful mutation responses have empty bodies.
  There is no DELETE, lock acquisition, overwrite MOVE or unconditional PUT.

## Reconciliation and recovery

The sandbox is exclusively locked. New directories use 0700 and new files
0600. Use a private parent, no symlink components or `..`, and no trailing
slash on the sandbox argument. Only owned directories and single-link regular
files on the same device are eligible. Group or world writable entries,
symlinks, special files and nested sandbox layouts are refused. The sibling
combination `files`, `journal` and `recovery` is reserved. Do not move, copy,
edit or roll back the journal. It holds paths, ETags, file digests, inodes,
pending observations and a MAC, with no password, Basic header or file bodies.

* Each pass scans the remote tree and local files before reconciliation.
  No cached authorization. A failed or revoked request stops further work.
  Already delivered bytes stay local. Successful operations checkpoint
  individually. A pass spans multiple transactions and cannot freeze either
  tree. A final local rescan catches edits made during transfer.
* A one-sided edit advances the other copy. If both changed to different
  bytes, the server version keeps the original name. The local edit is
  preserved on both sides under a deterministic `Конфликт-…` sibling before
  installing the incoming file. Matching copies are reused on retry.
* A simple file rename between known directories requires a fresh destination
  and unchanged file. Local detection uses inode and digest. Remote detection
  uses node ID, ETag and verified content. Ambiguous moves, folder renames,
  rename plus edit, case-only changes, type replacements and missing tracked
  paths stop the pass. No deletion propagation or automatic resurrection.
* A new remote sighting or outgoing create is recorded before local publication
  or submission. A lost create reply followed by absence blocks further sync.
  A definitive 401, 403 or 423 on the create itself permits a later fresh
  attempt. A lost edit or MOVE reply is reconciled against a fresh scan.
  Failed transfers keep local changes. Recheck the fixture before retrying.
* Downloads stage in private `recovery/`. The previous inode moves to a
  random `.old` name and is checked again before exclusive publication.
  Replaced files retain their original mode inside that private directory.
  A crash or race may leave the original path empty, a `.new` file or a
  journal temporary. Stop editors and inspect both folders and the server
  before recovering manually. Preserve the old sandbox and start a fresh
  one if the result is uncertain. Never discard the journal to force upload.
  Do not run untrusted same-user processes or keep writers open during sync.
  A writer holding a replaced inode can continue writing into recovery.
* Limits are 1 MiB per file, 255 UTF-8 bytes per NFC component, 64 levels,
  8192 encoded bytes below the mount, 2000 children per directory and 2048
  entries across the combined tree. The journal is capped at 8 MiB, XML at
  6 MiB per response and 32 MiB per pass. Recovery holds up to 2048 entries
  before manual attention. Case-fold collisions and unsafe NFC or compatibility
  forms stop the pass. Metadata, links, ACLs, extended attributes, merges,
  automatic cleanup and general-purpose WebDAV interoperability are outside QA.

| Exit | Meaning |
| --- | --- |
| 0 | Initialized, completed a pass (possibly with preserved conflicts), or displayed help |
| 2 | Usage, platform or credential input error |
| 3 | DAV 401, 403 or 404, including revocation or invisible resources |
| 4 | Safety stop, binding mismatch, local error, malformed response, redirect, limit, lock or precondition failure |
| 5 | Transport failure or server 5xx other than 507 |
| 130 | Interrupted by the user |

## Offline evidence

Run `python3 -B -W error -m unittest discover -s sync -v` from the checkout.
The tests use temporary synthetic trees, an in-process DAV peer and a fake
socket for HTTP serialization. No listener or real account is required.

On 2026-12-21 the initial scenarios failed to import the absent client.
Later failing tests exposed a replay after a lost create, missed concurrent
edits and sandbox replacement, a blocked retry after explicit refusal and a
nested sandbox upload. The final Linux run on Python 3.14.4 passed 45 tests.
Python 3.9 grammar was checked separately. Baseline and final Drive HEAD
are both `58de24fd1e29f2899b979da8cbe6ae194183c276`. This step is uncommitted.
The existing staged changes were left intact.

The approved QA request and repository guardrails define this step. No separate
release plan was present. Live Base, macOS, Python 3.9 runtime, independent
reviews, CI, offline assembly, integration, upgrade, recovery and owner
sign-off remain unverified.

## Language

Keep `messages.json` and `sync_messages.py` next to the client. Use `python3 sync/drive_sync.py --lang tr --help` or set `PERIMETR_LANG` (e.g. `pt-BR`). The explicit option takes priority; without either setting the legacy CLI uses Russian. Supported: ru, en, tr, zh, fr, de, es, pt, ar. UI language never changes conflict names, remote paths or journal keys.
