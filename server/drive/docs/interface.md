# Provisional Drive and Base interface

The only accepted Base adapter version is `perimetr.base.drive/0.2.0-qa.1` (exact match).
Drive targets the 0.1 track. This is a local QA proposal with synthetic fixtures on
both sides. The adjacent Base QA build pins this version. Before any incompatible
change, version both fixtures and coordinate a separate parent task. On rollback keep the enrolled database offline. An unflagged Base restart must fail after enrollment. Do not drop data or fall back to
cached identities. No migration from a previous product is supported.

The parent supplies a trusted Ecto PostgreSQL repo module and a server-side
adapter module to `PerimetrDrive.new(repo, adapter)`. Never deserialize the handle
or adapter from request data. The adapter implements the following functions.

* `interface()` returns the exact string above.
* `current_principal(repo, session)` validates an opaque nonempty binary session
  against current Base state, including expiry, account status and workspace
  membership. The server obtains the session from the authentication layer.
  A user ID or client-supplied role is never a session.
* `active_account(repo, workspace_id, account_id)` checks a proposed recipient
  against live accounts and membership in this exact workspace.

Both lookups return `{:ok, %{workspace_id: w, account_id: a, active: true, member: true,
external: e}}` or `{:error, :denied}`. `e` is `false` for an employee and `true` for a
person from outside, see the last section. Any other value denies access. IDs are stable, non-reusable ASCII binaries of 1–128
letters, digits, underscores or hyphens. Additional fields convey no rights.
Lookups use the injected repo in the caller's transaction without starting
another transaction or retaining a cache. Adapter errors and invalid responses
must deny access. Base owns identities and sessions. Drive never provisions them.

## Drive API

Every operation takes the handle and session first. The following arguments
come after them. IDs of Drive nodes are 32 lowercase hex digits. Pass a folder
ID as a parent, or nil for the workspace root. A link is nil or exactly
`%{type: id, id: id}` with the same syntax as Base IDs. Only folders carry links.
A link is opaque metadata. The caller must authorize the referenced object
separately. Drive never follows it.

| Operation | Remaining arguments | Success |
| --- | --- | --- |
| create_folder | parent, name, optional link | {:ok, node} |
| upload | folder, name, bytes | {:ok, node} at version 1 |
| upload_version | file, expected_head, bytes | {:ok, node} |
| restore | file, source_version, expected_head | {:ok, node} at a new head |
| download | file, optional version (default :latest) | {:ok, %{name: name, version: n, bytes: binary}} |
| versions | file, optional after_version (default 0) | {:ok, [%{version: n, size: bytes_count}]} |
| list | optional parent (default nil), optional after_id | {:ok, [node]} |
| linked_folders | link, optional after_id | {:ok, [node]} |
| search | query, optional after_id | {:ok, [node]} |
| grant | root, account_id, :read or :write | :ok |
| revoke | root, account_id | :ok |

For people from outside `grant` and `revoke` take a subfolder or a file instead of a root.

A node has exactly `id, root_id, parent_id, kind, name, version, link` as atom
keys. Kind is :file or :folder. Folder versions are nil. Pages contain at most
50 items in ascending ID or version order. Resume after the last returned key.
Each page checks access afresh and is not a snapshot. Failures are
`{:error, reason}` with :unauthorized, :unavailable, :not_found (including
invisible nodes), :forbidden, :invalid_account, :invalid_name, :invalid_input,
:too_large, :already_exists or :conflict. Versions start at 1 and fit positive
PostgreSQL integers. Restore and append require an exact integer head.

## QA-3 additions

Existing node fields, adapter callbacks, interface pin, API limits and
pagination stay unchanged. The following additions take the same server
handle and opaque session first.

* `stat(d,s,id)` returns `{:ok,node}`. `rights(d,s,id)` returns
  `{:ok,{node,level}}` with the effective tree permission.
* `device(d,s,root,digest_or_disconnect)` replaces the caller's one DAV
  digest in the accessible tree, or removes it with `:disconnect`.
  Base generates the secret and supplies its uppercase SHA-256 hex digest.
  An optional trusted principal field `:dav_root` restricts a device to
  DAV operations for exactly that root. It confers no tree permission.
* `path(d,s,root,parts,action,conditions \\ %{})` accepts a root node ID
  and up to 64 decoded UTF-8 components starting below it. Lookup uses
  indexed child keys. The action, checks and writes share one transaction.
  `:stat`, `:mkdir`, `{:put,bytes}` and `{:move,new_parts}` return
  `{:ok,node}`. `:get` returns `{:ok,%{node: node, bytes: data}}`.
  `:properties` and `:children` return a list inside `{:ok,list}` with
  the target first, plus direct children for the latter, enriched with
  `size`, `modified` (Unix seconds) and `locked`. The store is read in pages
  of 50. The list is always complete, never cut, because a client would take a
  missing entry for a deleted one. `:delete` returns `:ok`, hiding
  the item while retaining immutable history. A nonempty folder requires
  a covering lock token. The mount root cannot be moved or removed through
  DAV. See the conditional MOVE rules below.
* `:lock` and `:refresh` return `{:ok,%{token: t, node: n, created: bool}}`.
  A new lock on an absent file creates an empty first version. An exclusive
  lease lasts 300 seconds, covers descendants and requires the same account
  and token to write. `:unlock` returns `:ok`. Web writes cannot bypass it.
* Optional condition keys are `:match` or `:none` (one quoted `etag(node)`
  or `"*"`), `:token`, `:collection` (trailing slash), and `:depth`
  for locks. PUT and DELETE on an existing file require the exact current
  ETag in `:match` or the caller's active file or ancestor lock token.
  A wildcard or `:none` alone fails with `:precondition`. A covering lock
  still requires its token even with a current tag (`:locked`), and a stale
  tag still fails with `:precondition` even with a valid token.
  Additional failures include `:precondition`, `:locked`, `:missing_parent`,
  `:too_many` and `:no_space`. Re-read after conflicts and ambiguous transport failures.

## Full folders and a full disk

A folder takes at most `max_children()`, 2000, entries. The entry is counted in
the transaction that adds it, under the lock of the workspace, so writers cannot
pass the limit together. Upload, `:mkdir`, `:put`, `:lock` on an absent name,
`:move` from another folder, `undelete` and `publish` answer `:too_many`.
`begin_upload` answers it before any byte is sent. The roots of a workspace are in
no folder and are not counted. New versions, renames inside the folder and
replacement of an existing file always work. A folder that already has more
entries opens as usual and takes new ones again below the limit.

`{:beside,file}` never fails because of one full folder. The copy goes to the
nearest folder above that has room. All of them have the same root and, for
employees, the same rights. `:too_many` is left only if all of them up to the root are
full. The version of `file` has to be one that the file had, otherwise it is a `:conflict`.

`:no_space` means that the disk or a quota is full and nothing new was stored.
The optional field `space` of the handle is a function of one argument, the number
of new bytes, that answers whether they still fit. It is asked for new content
only, so reading, moving, the bin and the publication of stored blocks go on. The
parent should keep a reserve, because PostgreSQL stops when its log finds no
space. `no_space?(error)` recognizes the same reason in an error of the database.

`abandon(d,s,target,total,id)` drops a staged upload of DAV or of a version. DAV
calls it after every failed transfer, because it never resumes one.

## Stage 1 file transfers and recovery

Install `drive/priv/schema.sql` once in a fresh isolated database. Keep existing
schema usage, SELECT and INSERT on all Drive tables and the earlier mutation
grants. The full mutation grants for the application role are below. Substitute
the parent-provisioned role for `app_role`.

```sql
GRANT UPDATE (head, modified, content_key, parent_id, owner_id, name, name_key, removed, removed_by)
  ON perimetr_drive.nodes TO app_role;
GRANT UPDATE (received, expires, published), DELETE ON perimetr_drive.uploads TO app_role;
GRANT UPDATE (access_level), DELETE ON perimetr_drive.grants TO app_role;
GRANT UPDATE (account_id, token, expires), DELETE ON perimetr_drive.locks TO app_role;
GRANT DELETE ON perimetr_drive.devices TO app_role;
```

Leave versions and chunks insert-only with read access. An upload references
the live file or parent folder. An immutable version references either its
inline bytes or a sealed upload. Version restore and conditional replacement
reuse sealed content by reference. The old binary APIs stay limited to 1 MiB
and return `:too_large` for a larger object.

* `begin_upload(d,s,target,total,mode \\ :resume)` returns an upload ID,
  next offset and lowercase digest. Targets are `{:new,folder,name}`,
  `{:version,file,expected}` and `{:dav,root,parts,conditions}`. Only DAV may
  omit total. DAV always starts fresh. The object ceiling is 1 TiB.
* `chunk(d,s,id,offset,bytes,root \\ nil)` accepts the next 1 MiB or a shorter
  final block. Each operation checks current identity and permissions. Writes
  are serialized per workspace. Operations that only read run side by side, but
  never beside a write. No network read or send holds that lock.
* `publish(d,s,target,total,id)` rechecks the destination, version, rights,
  length, DAV conditions and covering lock. The file becomes visible only at
  commit. Inactive uploads expire after 24 hours. Each successful start
  removes up to eight expired uploads in that workspace by cascade. There is
  no background worker. Monitor free space, including WAL and retained history.
* Browser scripts POST URL-encoded `op=start`, `fresh` or `finish` with the
  existing CSRF token, target fields and decimal byte size to `/drive/transfer`.
  Finish includes `upload`. Binary POSTs to `/drive/chunk` require the signed
  session and `X-CSRF-Token`, `Upload-Id` and decimal `Upload-Offset` headers.
  On reselection the browser verifies the saved prefix locally using SHA-256
  of the previous raw digest followed by each block, starting with an empty
  digest. A mismatch or lack of Web Crypto starts fresh. No file data or
  resume identifier is persisted by the script.
* `open_file(d,s,file,version \\ :latest)` gives a node pinned to a version
  with byte size. DAV uses path properties for the same purpose.
  `read_chunk(d,s,file,version,offset,count,root \\ nil)` checks live access and
  returns at most one block up to its boundary. Advance by bytes returned.
  GET and HEAD accept one inclusive, open-ended or suffix byte range. The
  HTTP layer returns 206 or 416, honors strong If-Range ETags, and sends
  bodies over 1 MiB with Plug streaming. HEAD reads metadata only.
* For MOVE into an existing file, send a tagged DAV If list for the destination
  with its current ETag or the actor's live lock token. An active lock always
  needs its token. Source guards apply separately. Overwrite F refuses replacement.
  Success appends to the destination, keeps its lock and recycles the temporary
  source atomically. Untagged blind replacements fail. Unsupported If lists
  fail closed. The DAV implementation supports the methods listed by OPTIONS.
* On a folder page or file history page, expand the recycle control.
  `trash(d,s,id,expected)` requires the current file version or nil for a
  folder. Writers can recycle descendants. Only the owner can recycle a root,
  which clears its shares and devices. `bin(d,s,cursor \\ nil)` lists writable
  deletion groups with live parents, plus the caller's deleted roots.
  `undelete(d,s,id)` refuses normalized name collisions and locked parents.
  Independently deleted descendants remain deleted. Shares and devices are
  never restored.

### Parent acceptance

1. After provisioning, run `drive/test/parent/postgres.exs` in the isolated
   parent test environment with `:perimetr_drive, :qa_repo` set to the running
   test repo. Run the Base suite with `BASE_DRIVE_QA=1`, including
   `test/pilot_test.exs` and `test/drive_wire_test.exs`.
2. With parent TLS enabled, interrupt an upload larger than 4 GiB and reselect
   it. Check the first resumed byte, download checksum, suffix and cross-block
   ranges, HEAD length, history, restore and process memory. Try replacing the
   same file and revoking access during transfer. Verify stale publication fails.
3. Mount an isolated root in Finder and Windows WebClient. Exercise PROPFIND,
   LOCK, refresh, guarded PUT, temporary MOVE, UNLOCK and guarded DELETE. Verify
   destination history and browser recovery. Record any client that sends
   blind writes, unsupported If syntax or rejects chunked responses. Keep
   write guards enabled. Recycle and restore the root and verify previous
   device access and grants remain revoked.

## Words inside of documents

`find(d,s,index,question,page \\ 1)` finds words in names and in the text of
documents. `search` stays as it was and knows names and small text files only.

`index` is `%{schema: name, kinds: extensions}`. The parent creates that schema
from `PerimetrDrive.Search.ddl/1` in the same database, and may drop it at any
time: everything in it is made from the files. Drive never reads a document by
itself. The parent asks `Search.due/5` for files whose current version has not
been read, counts the attempt with `Search.claim/4`, takes the text out of
`Search.bytes/2` and stores it with `Search.put/4`.

The answer is `{:ok, %{total: n, waiting: n, items: items}}`. A page has 50 items
and there are at most 20 pages, the best matches first. `waiting` counts visible
files whose text is still to be read. An item has the fields of a node without
`link`, and in addition:

* `path`, the names from the top folder down to the item;
* `state`: `:done`, `:waiting`, `:empty` for a file without text, `:protected`,
  `:large`, `:failed`, or nil when files of its kind are not read;
* `snippet`, a list of `{:text, text}` and `{:hit, text}`. It is the text of a
  document. Escape it.

Rights, the recycle bin and the current version are checked by the statement that
searches. What an account cannot see changes neither the items nor the numbers.
A device principal gets `{:error, :unauthorized}`.

## People from outside

A client of the company is no employee and never gets a whole top folder. The owner of
a top folder can open single subfolders and files inside of it to such a person. All
rules are in `PerimetrDrive.Guests`.

* Only Base says who is from outside, in the field `external`. Neither the caller nor the
  kind of a stored right does. An employee has no use of a right from here, a person from
  outside none of a share.
* A right on a folder is for everything in it, now and later. A right on a file stays with
  new versions, a new name and another place. The strongest of several counts. There are
  no prohibitions.
* A right goes along with its node. What came from the folders above changes with the
  place. In the bin everything is closed at once, and open as before when it comes back.
  Of a file that replaces another one the rights of the replaced one remain.
* Folders above something open can be passed: `rights` answers the level `:path`. They
  show their name, and in a list only what is open or leads there. They are not found by
  a search. A link is always nil.
* What is closed answers like what does not exist, `:not_found`.
* While the owner of the top folder is not an active employee, everything in it is closed.
  The rights stay and count again afterwards.

They can use `list`, `stat`, `rights`, `search`, `find`, `open_file`, `download`,
`read_chunk` and, with the right to write, `upload`, `upload_version`, `begin_upload`,
`chunk`, `publish` and `abandon`. Every other operation, the targets and scopes of DAV
included, answers `:forbidden` before it looks at anything. In the code, `run_for_all/4` and
`read_for_all/4` are the only way in. A new function needs a line in the table of
`test/support/outside.exs`.

* Only the current version can be read, others are `:not_found`. That also ends a download
  while somebody saves.
* `{:beside,file}` works with the right on the file alone. The copy is kept for the company
  in the folder of the file. Its author gets no right by that, and the answer has no
  `parent_id` if the author cannot see the copy. In a folder where the author may not write
  it is not counted as an entry, so it takes no place of the employees. It also comes back
  from the bin into a full folder.
* One person has at most `max_copies()`, 20, such copies of one file outside the bin. One
  more is `:too_many_copies`, before any byte is sent and again at the publication. The
  caller keeps the edit and tells the person.
* `{:beside,file,extension}` needs the right to write into the folder.

For the owner of the top folder there are also `viewers` and `openings`, and for every
employee who may write into it `move_preview`:

* `viewers(d,s,id)`, who sees this node: a list of `%{account_id: a, active: bool, level:
  :write | :read | :path, from: [%{id: id, name: name, level: level}]}`. `from` are the
  rights that count, from the top down, and for `:path` the ones below that lead here. Of
  something in the bin it says who will see it once it is back.
* `openings(d,s,account_id)`, all rights of one person in the caller's own folders: the
  fields of a node without `link`, `level`, `path` and `removed`. What is `removed` lies in
  the bin, itself or with a folder above. It is open to nobody now, but will be again when
  it comes back.
* `revoke` takes back a right in the bin too. After it was called for all `openings` of a
  person, nothing is open to them, and nothing comes back.
* `move_preview(d,s,id,to,name \\ nil)`, what a move into the folder `to` would change:
  `%{gain: people, lose: people, change: people, replaces: id}`. Each of the people has
  `account_id`, `active`, `before` and `after`, a level or nil. Without a `name` the node
  keeps its own. When a file in that folder has the name, the move can only replace it,
  and `replaces` is its number: whoever sees that file will see the new content. `to` can
  be that file itself. Two folders or a folder and a file of one name are
  `:already_exists`, like the move. `names` is a list of `%{account_id: a, active: bool,
  folders: [%{id: id, name: name}]}`: folders whose names become visible, because the way
  to something open leads through them. It is not a reservation. A move over WebDAV asks
  nobody.

The answer of `undelete` has the `viewers`, who from outside sees it again, for everybody
who may take it out of the bin. `undelete_preview(d,s,id)` answers the same list before.

`dated(d,s,id,except \\ [])` has up to fifty `%{id: id, name: name}` of files in a folder, or the
file itself, whose names end like those of copies: with the name of an author, a date and a
time. Copies by one of the authors `except` are left out.

`browse(d,s,folder_id,from \\ nil)` is open to everybody. It answers `%{nodes: nodes, more:
bool}`: up to fifty entries, folders first, in the order of their names with numbers as
numbers, each with the `level` of the caller. `from` is the `kind`, `name` and `id` of the last entry of the part before, which
need not exist any more. `named(d,s,folder_id,name)` finds one entry of a folder where the
caller may write.

`begin_upload` knows one more mode, `:only`: it goes on with an unfinished upload like
`:resume` and ends all others of this person for the same place.

The parent creates the schema `perimetr_drive_guests` from `Guests.ddl/0` in the same
database. A restored copy has the rights of its time: what was taken back since has to be
taken back once more. The shares of employees still end with a restored copy. An earlier
release does not know the schema and leaves it as it is.
