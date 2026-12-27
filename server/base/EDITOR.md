# Synthetic document editing pilot

## DocsAPI mode

Set both `CLOUD_DOCS_KEY` (64 hex characters) and `CLOUD_DOCS_ORIGIN` (`https://<private IPv4>:<port>`) together with `BASE_DRIVE_QA=1`. Any other combination stops startup. Drive then shows one `form[action="/drive/docs"]` for DOCX, XLSX, PPTX and PDF and hides the field editor button. The response posts a single `cap` field to `<origin>/start`.

Base listens on a random 127.0.0.1 port and writes it to `BASE_DATA/docs.port`. A normal stop removes the file. After a forced stop it stays until the next start, so read it again after a failed connection. Each socket carries one request and one reply, UTF-8 JSON with a four-byte big-endian length prefix, at most 2,000,000 bytes. All requests carry `key`, `op` and `cap`.

| `op` | Extra request fields | Reply besides `ok: true` |
| --- | --- | --- |
| `open` | | `id`, `version`, `name`, `user`, `label`, `edit`, `lang`, `data` |
| `check` | | The same without `data` |
| `info` | | The same as `check` plus `size` in bytes |
| `read` | `offset` | `data` |
| `begin` | `expected`, `total` | `upload` |
| `chunk` | `upload`, `offset`, `data` | `offset`, the next position |
| `finish` | `upload`, `expected`, `total` | `version` |
| `save` | `expected`, `data` | `version` |

`data` is padded Base64. `open` and `save` carry a whole file of at most 1 MiB. `open` answers `too_large` above that. Use the block operations for any size up to the Drive limit of 1 TiB.

To read, call `info`, then `read` from offset 0. Advance by the number of decoded bytes until `size`. A reply holds at most 1,048,576 bytes and can be shorter. An offset at or past the end is `invalid_input`. If `version` changes during the read, start again.

To save, call `begin` with the current version and the exact size, then `chunk` in order from offset 0, then `finish` with the same `expected` and `total`. Every chunk is exactly 1,048,576 bytes except the last. Nothing is visible in Drive before `finish`, which publishes the version and its audit entry in one transaction. An upload belongs to the capability that began it. A second `begin` on that capability abandons the first upload, and a new head version abandons all of them. Later calls for an abandoned upload return `conflict`. If the reply to `chunk` is lost, start again with `begin`. After `locked` from `finish`, the same `finish` can be repeated.

A failure is `{"ok":false,"error":…}` with `forbidden`, `unauthorized`, `not_found`, `conflict`, `locked`, `too_large`, `unsupported`, `invalid_input`, `busy` or `unavailable`. After `unavailable` or a lost reply to `save` or `finish`, call `check`. A higher `version` means the save may have been published, so do not repeat it blindly.

A capability expires after 20 minutes without a successful call. Every successful call, including `check`, renews it, so the gateway must call `check` regularly for each open editor. Failed calls do not renew it. It ends earlier on logout, expiry of the account session (eight hours after sign-in, not extended by editing), Base restart, rename, move or a version published outside DocsAPI. Save before then, or the edits cannot be published. After `save` or `finish`, all capabilities for the same file and version move to the new version. PDF and read-only capabilities never become editable. Base checks only the ZIP signature of saved Office files.

Base handles these calls one at a time. Staged blocks of an unfinished upload stay in the database for up to 24 hours after the last chunk and are deleted by later uploads in the same workspace.

The sections below describe the field editor used without these variables.

## Deployment contract

Use the bounded browser editor. The launcher Docker callable takes one byte buffer and returns stdout only after process exit. It cannot stream DocsAPI WebSockets. Base serves the controls under its existing HTTPS origin and CSP. There is no second browser listener, reverse proxy, document URL, callback, editor cookie, live collaboration or autosave. DocumentServer JWT settings are untouched.

Package `launcher/editor.py` and `launcher/editor_worker.py` together beside `office.py`. Enter `editor.service(run, image, host, clients, state)` after the preview context. Pass the same local Docker callable and verified architecture digest from `office.IMAGES`. Base handles host and client restrictions and TLS, so the final three parameters are unused. Merge the two returned strings `CLOUD_EDITOR_PORT` and `CLOUD_EDITOR_KEY` into the Base process environment. Keep these out of logs and client responses. Closing the context closes the loopback listener and waits for active work.

Each open and save runs a new foreground container labeled `perimetr.editor=<random 32 hex>` with no network, no published ports, no host mounts and no pull. The worker runs as ds, with a read-only root, 128 MiB temporary filesystem, 1 GiB memory and one CPU. Native x2t converts OOXML to Editor.bin and back. On save the worker stages the changes in memory, verifies the native output against the entire requested field set and returns that output. Failures publish nothing. Each job has a 38-second worker alarm and a 42-second Docker timeout. Cleanup on failure requires an exact fresh label and full container ID. No preview container is reused.

The private RPC uses one connection to 127.0.0.1 per job. Both directions have a four-byte unsigned big-endian length prefix excluding the prefix itself. Request body is the 64 ASCII hex key, one byte W or X, a four-byte unsigned big-endian JSON length, that many UTF-8 bytes, then the exact pinned source. Zero JSON bytes means open. Save sends a flat JSON object containing every field name and string value. Response is O followed by a JSON array of field/value pairs for open or O followed by the saved ZIP for save. I means unsupported, B busy and E failed. The preview protocol is unchanged.

## Browser checks

Use only synthetic data. In a writable folder or history page, select `form[action="/drive/edit"] button`. Both forms use POST and the current signed employee session.

| Route | Form fields | Expected result |
| --- | --- | --- |
| `/drive/edit` | `_csrf_token`, `id`, `expected` | HTML containing `#drive-editor` |
| `/drive/save` | Same fields, `ticket` and all displayed values | 303 to `/drive/history?id=…` |

Edit `#drive-editor textarea[name="p1"]` for the first paragraph or `#drive-editor input[name="A1"]` for cell A1. Submit with `#drive-editor form[action="/drive/save"] button`. Reopen the latest version and check changed values. Compare the original download byte for byte and verify the writer's name in history. Attribution uses the existing audit actor and version target in the same append transaction. History resolves the current display name.

Tickets expire after 15 minutes and bind the session, file, name and head version. Expect 403 for a reader or invalid ticket, 404 for lost visibility, 409 for stale or replayed publication, 423 for a DAV lock, 413 for oversized source, 422 for unsupported or unchanged values, 429 for busy and 503 for engine failure. Preview allows one active request per employee across sessions and two total. Editing allows one engine job at a time. No database transaction spans conversion.

## Limits

* One MiB input and output, 96 ZIP entries, eight MiB expanded, 1–64 fields, 1,024 characters per field, 8,192 UTF-8 bytes combined. Single-line values only.
* DOCX supports simple paragraphs with at most one run and text node each. No tables, tracked edits, drawings or embedded content.
* XLSX supports existing nonempty text and decimal cells on one visible sheet, A1 through ZZ9999. Keep each type unchanged. No formulas, merges, protected sheets or rich text. Decimal values must survive the engine exactly.
* External relationships, macros, unsupported parts, changed sheet identity or types, and conversions that alter field values fail closed. Formatting and metadata can change. The original remains in history. Synthetic data is an operational restriction. The editor cannot infer whether data is real.

## Tests

Run offline Python tests with `python3 -B launcher/editor_test.py`. For the parent’s physical test, set `CLOUD_TEST_EDITOR_IMAGE` to the locally installed pinned image and run the same command. It exercises open, save and reopen for both formats. The test never pulls an image.

In the isolated Base PostgreSQL harness with `BASE_DRIVE_QA=1`, run `mix test test/drive_slots_test.exs test/pilot_test.exs`. With the launcher editor environment present, the pilot suite also runs the real router and engine test. The remaining database checks inject conversion results to exercise revocation, replay, locking and history independently of the native binary.
