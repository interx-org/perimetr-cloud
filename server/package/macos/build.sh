#!/bin/bash
# Builds the server package for macOS (Apple silicon, arm64) and its install script.
#   server/package/macos/build.sh OUTPUT_FOLDER [--url BASE]
# Runs on our side only, on an arm64 Mac with Erlang/OTP 29, Elixir 1.20 and Xcode tools.
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd -P)
pkg=$(dirname "$here")
server=$(dirname "$pkg")
out=${1:?output folder}
version=$(sed -n 's/^ *version: "\([0-9.]*\)",$/\1/p' "$server/base/mix.exs")
latest=https://github.com/interx-org/perimetr-cloud/releases/latest/download
url=https://github.com/interx-org/perimetr-cloud/releases/download/v$version
if [ "${2-}" = --url ]; then latest=${3:?}; url=$3; fi
cache=${PERIMETR_BUILD_CACHE:-$HOME/.cache/perimetr-build-mac}
export COPYFILE_DISABLE=1

# Everything that is not in this repository is pinned by content.
postgres_url=https://github.com/theseus-rs/postgresql-binaries/releases/download/18.7.0/postgresql-18.7.0-aarch64-apple-darwin.tar.gz
postgres_sha=86456c0ed99d2466524eaa074db6580cf7d748b91042e252c83eaca9a9d216e7
linux_img=hexpm/elixir@sha256:bd1b5148ad2d59acb23ec591357dca36e6061133081decba9ef7c24a8a556c21
browser_fonts_sha=1fabbacd021466e66667432fbf6ddd5726a788d12df68e0103fe2376b86d3005

# Must match PerimetrCloud.Office.VendorMac.sources/0.
node_url=https://nodejs.org/dist/v24.24.0/node-v24.24.0-darwin-arm64.tar.gz
node_sha=a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14
oo_server_url=https://github.com/ONLYOFFICE/server/archive/refs/tags/v10.0.0.169.tar.gz
oo_server_sha=6658c860e330c0c0e89394e217aa493fb1d675e9caea53fc86fbc9679e6004ae
oo_desktop_url=https://github.com/ONLYOFFICE/DesktopEditors/releases/download/v10.0.0/ONLYOFFICE-arm.dmg
oo_desktop_sha=9095cc8c46f1206237d690c7e146fada0d72dbf7f40c035cd5fd218b680c2deb

stop() { echo "Build failed: $1" >&2; exit 1; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] ||
  stop "macOS on Apple silicon (arm64) is required"
[ -n "$version" ] || stop "no version in mix.exs"
[ ! -e "$out" ] || stop "the output folder already exists"
mkdir -p "$cache" "$out"
out=$(cd "$out" && pwd -P)
work=$(mktemp -d "$out/.work-XXXXXX")
dmg_mount=
cleanup() {
  if [ -n "$dmg_mount" ] && [ -d "$dmg_mount" ]; then hdiutil detach "$dmg_mount" -quiet 2>/dev/null || :; fi
  rm -rf "$work" "$cache"/*.part
  [ -e "$out/install-mac.sh" ] || rm -f "$out"/*.tar.gz
  rmdir "$out" 2>/dev/null || :
}
trap cleanup EXIT
root=$work/perimetr-cloud
mkdir "$root"

fetch() {
  file=$cache/$1
  expected=$2
  from=$3
  desc=$4
  if [ ! -f "$file" ] || [ "$(sha "$file")" != "$expected" ]; then
    curl -fsSL --proto '=https' --retry 3 -o "$file.part" "$from"
    [ "$(sha "$file.part")" = "$expected" ] || stop "$desc does not match its pinned hash"
    mv "$file.part" "$file"
  fi
  printf '%s\n' "$file"
}

echo "1/5 PostgreSQL"
pg_tgz=$(fetch postgres.tar.gz "$postgres_sha" "$postgres_url" "PostgreSQL")
for tool in mix erl hdiutil install_name_tool codesign tar; do
  command -v "$tool" >/dev/null 2>&1 || stop "missing build tool: $tool"
done
mkdir -p "$work/pg" "$root/postgres" "$root/dump/bin" "$root/dump/lib"
tar -xzf "$pg_tgz" -C "$work/pg" --strip-components=1
rm -f "$work/pg/bin/ecpg"
(
  cd "$work/pg/lib"
  # Headers of other languages, bundled Python, LLVM JIT (jit = off) and static libraries are never used here.
  rm -rf ./*.a pkgconfig pgxs postgresql/pgxs python* Python* bitcode
  rm -f libecpg* libpgtypes* libLLVM* llvmjit* ./*plperl* ./*plpython* ./*pltcl*
  rm -f postgresql/*plperl* postgresql/*plpython* postgresql/*pltcl*
  # Each library once, under the name the programs ask for, with no symlinks.
  for link in $(find . -maxdepth 1 -type l); do
    base=$(basename "$link")
    case $base in
      lib*.[0-9]*.dylib) cp -L "$link" "$link.file" ;;
      *) ;;
    esac
  done
  for link in $(find . -maxdepth 1 -type l); do
    target=$(readlink "$link")
    rm -f "$link"
    case $target in */*) ;; *) [ -e "$link.file" ] && rm -f "$target" || : ;; esac
  done
  for file in ./*.file; do
    [ -e "$file" ] || continue
    mv "$file" "${file%.file}"
  done
  find . -type l -delete
)
cp -R "$work/pg/bin" "$work/pg/lib" "$work/pg/share" "$root/postgres/"
chmod 700 "$root/postgres/bin/"*
for tool in pg_dump pg_restore; do
  install -m 700 "$work/pg/bin/$tool" "$root/dump/bin/$tool"
done
for lib in libpq.5.dylib libcrypto.3.dylib libssl.3.dylib liblz4.1.dylib libzstd.1.dylib; do
  [ -f "$root/postgres/lib/$lib" ] || stop "missing PostgreSQL library $lib"
  cp -L "$root/postgres/lib/$lib" "$root/dump/lib/$lib"
done

echo "2/5 Server application"
mkdir -p "$work/src"
tar -c -C "$server" --exclude=_build --exclude=deps --exclude=tmp --exclude=test base drive |
  tar -x -C "$work/src"
(
  cd "$work/src/base"
  export MIX_ENV=prod LANG=C.UTF-8 ELIXIR_ERL_OPTIONS='+fnu'
  mix deps.get --only prod --check-locked >/dev/null
  mix release --quiet --path "$work/rel"
  mkdir "$work/licenses"
  for file in deps/*/LICENSE*; do
    cp "$file" "$work/licenses/$(basename "$(dirname "$file")").txt"
  done
  "$work/rel/bin/perimetr_base" eval '
    alias PerimetrCloud.Office.{Vendor, VendorMac}
    source = Vendor.source()
    sources = VendorMac.sources()
    for {name, value} <- [
          ENGINE: Vendor.name(), ENGINE_SIZE: source.size, ENGINE_SHA256: source.sha256,
          ENGINE_URLS: Enum.join(source.urls, " "),
          NODE_SHA: sources.node, SERVER_SHA: sources.server, DESKTOP_SHA: sources.desktop
        ], do: IO.puts([to_string(name), 61, to_string(value)])' >"$work/office-engine"
)
field() { sed -n "s/^$1=//p" "$work/office-engine"; }
[ "$(field NODE_SHA)" = "$node_sha" ] && [ "$(field SERVER_SHA)" = "$oo_server_sha" ] &&
  [ "$(field DESKTOP_SHA)" = "$oo_desktop_sha" ] || stop "VendorMac.sources changed; update macos/build.sh"
engine=$(field ENGINE)
[[ $engine =~ ^[0-9.]+-[0-9a-f]{12}$ && $(field ENGINE_SHA256) =~ ^[0-9a-f]{64}$ ]] || stop "no name of the document editor"
cp -R "$work/rel/." "$root/"
rm -f "$root/releases/COOKIE" "$root"/bin/*.bat "$root"/releases/*/*.bat

echo "3/5 Presentation thumbnails and font lists"
urls=$(field ENGINE_URLS)
deb=$(fetch onlyoffice.deb "$(field ENGINE_SHA256)" "${urls%% *}" "the document editor")
themes_key=$({ field ENGINE_SHA256; cat "$pkg/themes.sh"; } | shasum -a 256 | cut -c1-24)
themes=$cache/themes-$themes_key.tar
fonts_tar=$cache/fonts-$themes_key.tar
if [ ! -f "$themes" ] || [ ! -f "$fonts_tar" ]; then
  command -v docker >/dev/null 2>&1 || stop "missing build tool: docker (needed when themes/fonts cache is empty)"
  docker pull --platform linux/amd64 -q "$linux_img" >/dev/null
  docker run --rm --platform linux/amd64 -i --memory=3g --network=none -v "$deb:/editor.deb:ro" "$linux_img" sh -s <"$pkg/themes.sh" >"$themes.part"
  [ "$(tar -tf "$themes.part" | wc -l | tr -d ' ')" -gt 100 ] || stop "thumbnails are missing"
  docker run --rm --platform linux/amd64 -i --memory=3g --network=none -v "$deb:/editor.deb:ro" "$linux_img" sh -c '
    set -e
    exec 3>&1 1>&2
    dpkg-deb -x /editor.deb /
    doc=/var/www/onlyoffice/documentserver
    export LD_LIBRARY_PATH=$doc/server/FileConverter/bin
    mkdir -p /out/images /tmp/web /tmp/ignore
    "$doc/server/tools/allfontsgen" --input="$doc/core-fonts" \
      --allfonts-web=/out/browser.js --allfonts=/tmp/ignore/conv.js \
      --images=/tmp/ignore --selection=/tmp/ignore/sel.bin --output-web=/tmp/web \
      --use-system=false --use-system-user-fonts=false
    mv "$doc" /e
    export LD_LIBRARY_PATH=/e/server/FileConverter/bin
    /e/server/tools/allfontsgen --allfonts-web=/tmp/ignore/web.js \
      --allfonts=/out/converter.js --images=/out/images \
      --selection=/out/font_selection.bin --output-web=/tmp/web \
      --use-system=false --use-system-user-fonts=false
    tar -C /out -cf - converter.js browser.js font_selection.bin images >&3
  ' >"$fonts_tar.part"
  mv "$themes.part" "$themes"
  mv "$fonts_tar.part" "$fonts_tar"
fi
cp "$themes" "$root/office-themes.tar"
echo "$engine" >"$root/office-engine"

echo "4/5 macOS editor runtime and converter"
node_tgz=$(fetch node.tar.gz "$node_sha" "$node_url" "Node.js")
oo_srv_tgz=$(fetch oo-server.tar.gz "$oo_server_sha" "$oo_server_url" "ONLYOFFICE server")
oo_dmg=$(fetch oo-desktop.dmg "$oo_desktop_sha" "$oo_desktop_url" "ONLYOFFICE Desktop Editors")

mkdir -p "$root/office-tools/fonts" "$work/node" "$work/oosrv" "$work/server/server"
tar -xf "$fonts_tar" -C "$root/office-tools/fonts"
[ "$(sha "$root/office-tools/fonts/browser.js")" = "$browser_fonts_sha" ] ||
  stop "browser.js does not match Assets.pins"
tar -xzf "$node_tgz" -C "$work/node" --strip-components=1
install -m 700 "$work/node/bin/node" "$root/office-tools/node"

server_cache=$cache/server-$oo_server_sha-$oo_desktop_sha.tar
if [ ! -f "$server_cache" ]; then
  tar -xzf "$oo_srv_tgz" -C "$work/oosrv" --strip-components=1
  (
    export PATH="$work/node/bin:$PATH"
    cd "$work/oosrv"
    for part in Common DocService FileConverter; do
      npm ci --omit=dev --ignore-scripts --no-audit --no-fund --prefix "./$part" >/dev/null
      cp -R "./$part" "$work/server/server/$part"
    done
    for extra in info license schema welcome package.json; do
      [ -e "./$extra" ] && cp -R "./$extra" "$work/server/server/$extra" || :
    done
  )
  rm -rf "$work/server/server/Common/config" "$work/server/server/FileConverter/bin"
  defs="$work/server/server/Common/sources/commondefines.js"
  sed -e "s/const buildVersion = '[^']*';/const buildVersion = '10.0.0';/" \
      -e "s/const buildNumber = [0-9]*;/const buildNumber = 169;/" "$defs" >"$defs.tmp"
  mv "$defs.tmp" "$defs"
  grep -q "const buildVersion = '10.0.0';" "$defs" && grep -q "const buildNumber = 169;" "$defs" ||
    stop "commondefines.js version stamp failed"
  mkdir -p "$work/server/server/FileConverter/bin" "$work/debcfg"
  dmg_mount=$work/dmg
  mkdir "$dmg_mount"
  hdiutil attach -nobrowse -readonly -quiet -mountpoint "$dmg_mount" "$oo_dmg"
  app_bundle=$(find "$dmg_mount" -maxdepth 2 -name "ONLYOFFICE.app" -type d | head -n 1)
  [ -n "$app_bundle" ] || stop "ONLYOFFICE.app not found in DMG"
  cp -R "$app_bundle/Contents/Resources/converter/." "$work/server/server/FileConverter/bin/"
  hdiutil detach "$dmg_mount" -quiet
  dmg_mount=
  rm -f "$work/server/server/FileConverter/bin/DoctRenderer.config"
  /usr/bin/tar -xf "$deb" -C "$work/debcfg" data.tar.xz
  /usr/bin/tar -xf "$work/debcfg/data.tar.xz" -C "$work/server/server/FileConverter/bin" \
    --strip-components 8 ./var/www/onlyoffice/documentserver/server/FileConverter/bin/DoctRenderer.config
  grep -q '../../../sdkjs' "$work/server/server/FileConverter/bin/DoctRenderer.config" ||
    stop "DoctRenderer.config does not match server layout"
  rm -rf "$work/debcfg"
  chmod 700 "$work/server/server/FileConverter/bin/x2t"
  tar -C "$work/server" -cf "$server_cache.part" server
  mv "$server_cache.part" "$server_cache"
fi
cp "$server_cache" "$root/office-tools/server.tar"

echo "5/5 Package"
cp "$pkg/perimetr" "$root/bin/"
chmod 700 "$root/bin/perimetr"
echo "$latest/install-mac.sh" >"$root/update-url"
mkdir "$root/licenses"
cp "$pkg"/licenses/*.txt "$work"/licenses/*.txt "$root/licenses/"
cp "$pkg/THIRD-PARTY-NOTICES.md" "$server/../LICENSE" "$root/"

cd "$root"
[ -z "$(find . -type l)" ] || stop "a link in the package"
[ -z "$(find . -name '*["\]*' -o -name '*
*')" ] || stop "an odd file name in the package"
[ -z "$(find . -name COOKIE -o -name '*.key' -o -name 'setup.code' -o -name 'credentials.json' -o -name '*.py' -o -name '*_test.exs')" ] ||
  stop "a file that must not be in the package"
{
  printf '{"format":1,"target":"macos-arm64","version":"%s","files":{' "$version"
  find . -type f | sed 's|^\./||' | LC_ALL=C sort | while IFS= read -r rel; do
    printf '"%s":"%s"\n' "$rel" "$(sha "$rel")"
  done | paste -sd, -
  printf '}}'
} | tr -d '\n' >"$work/manifest.json"
mv "$work/manifest.json" .
cd "$work"
name=perimetr-cloud-$version-macos-arm64.tar.gz
tar -czf "$out/$name" perimetr-cloud
size=$(du -sm perimetr-cloud | awk '{print $1}')
sed -e "s|@VERSION@|$version|" -e "s|@SHA256@|$(sha "$out/$name")|" -e "s|@URL@|$url/$name|" \
  -e "s|@ENGINE@|$(field ENGINE)|" -e "s|@ENGINE_SIZE@|$(field ENGINE_SIZE)|" \
  -e "s|@ENGINE_SHA256@|$(field ENGINE_SHA256)|" -e "s|@ENGINE_URLS@|$(field ENGINE_URLS)|" \
  "$here/install.sh" >"$out/install-mac.sh"
! grep -q '@[A-Z0-9_]*@' "$out/install-mac.sh" || stop "an open field in install-mac.sh"
echo "Ready: $out/$name ($(du -m "$out/$name" | awk '{print $1}') MB, unpacked $size MB)"
