# Third-party software in the Perimetr Cloud server package

Perimetr Cloud itself is licensed under the GNU Affero General Public License,
version 3 (`LICENSE`). The package also contains the software below, unchanged.
Full licence texts lie in the folder `licenses`.

| Software | Licence | Text |
|---|---|---|
| Erlang/OTP | Apache-2.0 | `Apache-2.0.txt` |
| Elixir | Apache-2.0 | `Apache-2.0.txt` |
| Bandit, Thousand Island, WebSock, WebSockAdapter | MIT | `bandit.txt`, `thousand_island.txt`, `websock.txt`, `websock_adapter.txt` |
| Phoenix, Phoenix HTML, LiveView, PubSub, Template | MIT | `phoenix*.txt` |
| Plug, Plug Crypto, MIME, Telemetry, Jason, Decimal, HPAX, Mint, Mint WebSocket | Apache-2.0 | `plug.txt`, `plug_crypto.txt`, `mime.txt`, `telemetry.txt`, `jason.txt`, `decimal.txt`, `hpax.txt`, `mint*.txt` |
| Ecto, Ecto SQL, Postgrex, DBConnection | Apache-2.0 | `Apache-2.0.txt` |
| libsctp 1 (lksctp-tools, from Debian 12) | LGPL-2.1 | `LGPL-2.1.txt` |
| PostgreSQL 18.7 (build of zonky embedded-postgres-binaries) | PostgreSQL | `PostgreSQL.txt` |
| pg_dump, pg_restore 18.7 (Ubuntu: build of apt.postgresql.org; Windows: build of EnterpriseDB) | PostgreSQL | `PostgreSQL.txt` |
| OpenSSL 1.1 (in PostgreSQL) | OpenSSL and SSLeay | `OpenSSL-1.1.txt` |
| ICU 60 (in PostgreSQL) | Unicode | `ICU.txt` |
| libxml2, libxslt (in PostgreSQL) | MIT | `libxml2.txt`, `libxslt.txt` |
| zlib (in PostgreSQL) | zlib | `zlib.txt` |
| liblzma (in PostgreSQL) | public domain | - |
| OSSP uuid (in PostgreSQL) | MIT | `OSSP-uuid.txt` |

## The document editor

Documents are edited in **ONLYOFFICE Docs** (ONLYOFFICE Document Server 10.0.0) of
Ascensio System SIA. It is not in this package. The installer downloads the
unmodified package from its vendor, checks its SHA-256 and runs it as a separate
program. Its name and logo stay visible in the editor.

- Licence: AGPL-3.0, with the additional terms in `LICENSE.txt` of that package.
- Source: https://github.com/ONLYOFFICE/DocumentServer/tree/v10.0.0
- Other software in it: `3rd-Party.txt` of that package. After the installation both
  files lie in `engine/<version>/var/www/onlyoffice/documentserver`.

`office-themes.tar` in this package holds small pictures of the presentation themes
of ONLYOFFICE Docs, drawn by its own tools (AGPL-3.0).

bubblewrap, which keeps the editor apart from other programs, comes from Ubuntu.
