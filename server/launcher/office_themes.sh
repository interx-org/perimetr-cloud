#!/bin/sh
# Build step: draw the presentation thumbnails of one pinned image as a tar.
# docker run --rm -i --network=none --entrypoint=/bin/sh IMAGE -s < office_themes.sh > office-themes-<first 16 of digest>.tar
set -e
D=/var/www/onlyoffice/documentserver; cd $D; export LD_LIBRARY_PATH=$D/server/FileConverter/bin
exec 3>&1 1>&2
server/tools/allfontsgen --input=$D/core-fonts --input=$D/../Data/custom-fonts --allfonts-web=$D/sdkjs/common/AllFonts.js --allfonts=$D/server/FileConverter/bin/AllFonts.js --images=$D/sdkjs/common/Images --selection=$D/server/FileConverter/bin/font_selection.bin --output-web=$D/fonts --use-system=true --use-system-user-fonts=false
touch /tmp/start; sleep 1
T="server/tools/allthemesgen --converter-dir=$D/server/FileConverter/bin --src=$D/sdkjs/slide/themes --output=$D/sdkjs/common/Images"
$T; $T --postfix=ios --params=280,224; $T --postfix=android --params=280,224
find . -newer /tmp/start -type f -printf '%P\n' | sort > /tmp/list
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 -cf - -T /tmp/list >&3
