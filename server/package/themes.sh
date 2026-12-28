#!/bin/sh
# Build step: draws the pictures of the presentation themes with the tools in the
# package of the vendor, /editor.deb, and writes them to the output as a tar.
# This takes many minutes, so the servers of our clients get them ready, see prepare.sh.
set -e
exec 3>&1 1>&2
root=/var/www/onlyoffice/documentserver
dpkg-deb -x /editor.deb /
cd $root
bin=$root/server/FileConverter/bin
export LD_LIBRARY_PATH=$bin
mkdir -p fonts
server/tools/allfontsgen --input=$root/core-fonts --allfonts-web=$root/sdkjs/common/AllFonts.js \
  --allfonts=$bin/AllFonts.js --images=$root/sdkjs/common/Images --selection=$bin/font_selection.bin \
  --output-web=$root/fonts --use-system=false --use-system-user-fonts=false
touch /tmp/start
sleep 1
for size in "" "--postfix=ios --params=280,224" "--postfix=android --params=280,224"; do
  # shellcheck disable=SC2086
  server/tools/allthemesgen --converter-dir=$bin --src=$root/sdkjs/slide/themes \
    --output=$root/sdkjs/common/Images $size
done
find sdkjs -newer /tmp/start -type f | LC_ALL=C sort >/tmp/list
tar --sort=name --owner=0 --group=0 --numeric-owner --mode=0644 --mtime=@0 -cf - -T /tmp/list >&3
