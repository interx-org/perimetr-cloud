#!/bin/bash
# Builds the server package and its install script from this checkout.
#   server/package/build.sh OUTPUT_FOLDER [--url BASE]
# Runs on our side only. Needs Docker, curl, unzip, xz, dpkg-deb and the network.
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd -P)
server=$(dirname "$here")
out=${1:?output folder}
version=$(sed -n 's/^ *version: "\([0-9.]*\)",$/\1/p' "$server/base/mix.exs")
latest=https://github.com/interx-org/perimetr-cloud/releases/latest/download
url=https://github.com/interx-org/perimetr-cloud/releases/download/v$version
if [ "${2-}" = --url ]; then latest=${3:?}; url=$3; fi
cache=${PERIMETR_BUILD_CACHE:-$HOME/.cache/perimetr-build}

# Everything that is not in this repository is pinned by content.
# Elixir 1.20.5, OTP 29.2, Debian 12: its C library is older than that of Ubuntu 24.04.
elixir=hexpm/elixir@sha256:bd1b5148ad2d59acb23ec591357dca36e6061133081decba9ef7c24a8a556c21
postgres=https://repo1.maven.org/maven2/io/zonky/test/postgres/embedded-postgres-binaries-linux-amd64/18.7.0/embedded-postgres-binaries-linux-amd64-18.7.0.jar
postgres_sha=10a1954a80519c634b59a9c452c3a4c5ea24c409fa0a65ba28b76f36157edecc
# pg_dump and pg_restore are not in that build. The archive keeps versions that apt has dropped.
client=pool/main/p/postgresql-18/postgresql-client-18_18.7-1.pgdg22.04%2B5_amd64.deb
client_sha=c1473661308e16e154e4f2d7b5506562fab418a0f145cc2a7b4445394eab8fbd

stop() { echo "Build failed: $1" >&2; exit 1; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
[ -n "$version" ] || stop "no version in mix.exs"
[ ! -e "$out" ] || stop "the output folder already exists"
mkdir -p "$cache" "$out"
out=$(cd "$out" && pwd -P)
work=$(mktemp -d "$out/.work-XXXXXX")
# A build that failed leaves nothing behind.
trap 'rm -rf "$work" "$cache"/*.part; [ -e "$out/install.sh" ] || rm -f "$out"/*.tar.gz; rmdir "$out" 2>/dev/null || :' EXIT
root=$work/perimetr-cloud
mkdir "$root"

echo "1/4 PostgreSQL"
jar=$cache/postgres.jar
if [ ! -f "$jar" ] || [ "$(sha "$jar")" != "$postgres_sha" ]; then
  curl -fsSL --proto '=https' --retry 3 -o "$jar.part" "$postgres"
  [ "$(sha "$jar.part")" = "$postgres_sha" ] || stop "PostgreSQL does not match its pinned hash"
  mv "$jar.part" "$jar"
fi
mkdir "$work/pg" "$root/postgres"
unzip -q -p "$jar" postgres-linux-x86_64.txz | tar -xJ -C "$work/pg"
(
  cd "$work/pg/lib"
  # Headers of other languages and static libraries are never used here.
  rm -rf ./*.a pkgconfig libecpg* libpgtypes* postgresql/pgxs
  rm -f postgresql/*plperl* postgresql/*plpython* postgresql/pltcl.so
  # Each library once, under the name the programs ask for.
  for link in $(find . -maxdepth 1 -type l); do
    case $link in *.so) ;; *) cp -L "$link" "$link.file" ;; esac
  done
  for link in $(find . -maxdepth 1 -type l); do rm -f "$(readlink "$link")" "$link"; done
  for file in ./*.file; do mv "$file" "${file%.file}"; done
)
cp -r "$work/pg/bin" "$work/pg/lib" "$work/pg/share" "$root/postgres/"
tools=$cache/postgres-client.deb
if [ ! -f "$tools" ] || [ "$(sha "$tools")" != "$client_sha" ]; then
  curl -fsSL --proto '=https' --retry 3 -o "$tools.part" "https://apt.postgresql.org/pub/repos/apt/$client" ||
    curl -fsSL --proto '=https' --retry 3 -o "$tools.part" "https://apt-archive.postgresql.org/pub/repos/apt/$client"
  [ "$(sha "$tools.part")" = "$client_sha" ] || stop "the PostgreSQL client does not match its pinned hash"
  mv "$tools.part" "$tools"
fi
mkdir -p "$work/client" "$root/dump/bin"
dpkg-deb --fsys-tarfile "$tools" | tar -x -C "$work/client"
for tool in pg_dump pg_restore; do
  install -m 700 "$work/client/usr/lib/postgresql/18/bin/$tool" "$root/dump/bin/$tool"
done

echo "2/4 Server application"
docker pull -q "$elixir" >/dev/null
tar -c -C "$server" --exclude=_build --exclude=deps --exclude=tmp --exclude=test base drive |
  docker run --rm -i --memory=2g -e MIX_ENV=prod -e HOME=/tmp -e LANG=C.UTF-8 "$elixir" sh -c '
    set -e
    mkdir /src; tar -x -C /src; cd /src/base
    { mix local.hex --force; mix local.rebar --force
      mix deps.get --only prod --check-locked; mix release --quiet; } >/tmp/log 2>&1 ||
      { tail -c 4000 /tmp/log >&2; exit 1; }
    mkdir /tmp/licenses
    for file in deps/*/LICENSE*; do cp "$file" "/tmp/licenses/$(basename "$(dirname "$file")").txt"; done
    _build/prod/rel/perimetr_base/bin/perimetr_base eval "
      alias PerimetrCloud.Office.{Sandbox, Vendor}
      source = Vendor.source()
      for {name, value} <- [
            ENGINE: Vendor.name(), ENGINE_SIZE: source.size, ENGINE_SHA256: source.sha256,
            ENGINE_URLS: Enum.join(source.urls, \" \"), ISOLATION: Enum.join(Sandbox.isolation(), \" \"),
            LIMITS: Enum.join(Sandbox.limits(), \" \")
          ], do: IO.puts([to_string(name), 61, to_string(value)])" >/tmp/office-engine
    mkdir /tmp/compat; cp -L /usr/lib/x86_64-linux-gnu/libsctp.so.1 /tmp/compat/
    tar -c -C _build/prod/rel perimetr_base -C /tmp licenses office-engine compat' |
  tar -x -C "$work"
field() { sed -n "s/^$1=//p" "$work/office-engine"; }
engine=$(field ENGINE)
[[ $engine =~ ^[0-9.]+-[0-9a-f]{12}$ && $(field ENGINE_SHA256) =~ ^[0-9a-f]{64}$ ]] || stop "no name of the document editor"
cp -r "$work/perimetr_base/." "$work/compat" "$root/"
rm -f "$root/releases/COOKIE" "$root"/bin/*.bat "$root"/releases/*/*.bat

echo "3/4 Presentation thumbnails"
# From the same package of the vendor that the servers of our clients will download.
deb=$cache/onlyoffice.deb
if [ ! -f "$deb" ] || [ "$(sha "$deb")" != "$(field ENGINE_SHA256)" ]; then
  urls=$(field ENGINE_URLS)
  curl -fsSL --proto '=https' --retry 3 -o "$deb.part" "${urls%% *}"
  [ "$(sha "$deb.part")" = "$(field ENGINE_SHA256)" ] || stop "the document editor does not match its pinned hash"
  mv "$deb.part" "$deb"
fi
themes=$cache/themes-$({ field ENGINE_SHA256; cat "$here/themes.sh"; } | sha256sum | cut -c1-24).tar
if [ ! -f "$themes" ]; then
  docker run --rm -i --memory=2g --network=none -v "$deb:/editor.deb:ro" "$elixir" sh -s <"$here/themes.sh" >"$themes.part"
  [ "$(tar -tf "$themes.part" | wc -l)" -gt 100 ] || stop "thumbnails are missing"
  mv "$themes.part" "$themes"
fi
cp "$themes" "$root/office-themes.tar"
echo "$engine" >"$root/office-engine"

echo "4/4 Package"
cp "$here/perimetr" "$root/bin/"
chmod 700 "$root/bin/perimetr"
echo "$latest/install.sh" >"$root/update-url"
mkdir "$root/licenses"
cp "$here"/licenses/*.txt "$work"/licenses/*.txt "$root/licenses/"
cp "$here/THIRD-PARTY-NOTICES.md" "$here/../../LICENSE" "$root/"

cd "$root"
[ -z "$(find . -type l)" ] || stop "a link in the package"
[ -z "$(find . -name '*["\]*' -o -name '*
*')" ] || stop "an odd file name in the package"
[ -z "$(find . -name COOKIE -o -name '*.key' -o -name 'setup.code' -o -name 'credentials.json' -o -name '*.py' -o -name '*_test.exs')" ] ||
  stop "a file that must not be in the package"
{
  printf '{"format":1,"target":"ubuntu-amd64","version":"%s","files":{' "$version"
  find . -type f -printf '%P\n' | LC_ALL=C sort | tr '\n' '\0' | xargs -0 sha256sum |
    sed 's/^\([0-9a-f]*\)  \(.*\)$/"\2":"\1"/' | paste -sd,
  printf '}}'
} | tr -d '\n' >"$work/manifest.json"
mv "$work/manifest.json" .
cd "$work"
name=perimetr-cloud-$version-ubuntu-amd64.tar.gz
tar -c --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 perimetr-cloud | gzip -9n >"$out/$name"
size=$(du -sm perimetr-cloud | cut -f1)
# The names and options of the editor come from the code that uses them.
sed -e "s|@VERSION@|$version|" -e "s|@SHA256@|$(sha "$out/$name")|" -e "s|@URL@|$url/$name|" \
  -e "$(sed 's/^\([A-Z0-9_]*\)=\(.*\)$/s|@\1@|\2|/' "$work/office-engine")" "$here/install.sh" >"$out/install.sh"
! grep -q '@[A-Z0-9_]*@' "$out/install.sh" || stop "an open field in install.sh"
echo "Ready: $out/$name ($(du -m "$out/$name" | cut -f1) MB, unpacked $size MB)"
