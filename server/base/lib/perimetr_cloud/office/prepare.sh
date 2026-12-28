#!/bin/bash
# Runs once in the sandbox, after the package of the vendor was unpacked: everything
# that the editor wants to write into its own folder. Later the folder is read-only.
# The same steps as in documentserver-generate-allfonts and documentserver-flush-cache.
set -e
root=/var/www/onlyoffice/documentserver
bin=$root/server/FileConverter/bin
export LD_LIBRARY_PATH=$bin
mkdir -p "$root/fonts" "$root/../Data"

# Only the fonts of the package: those of the server could disappear later.
"$root/server/tools/allfontsgen" --input="$root/core-fonts" \
  --allfonts-web="$root/sdkjs/common/AllFonts.js" --allfonts="$bin/AllFonts.js" \
  --images="$root/sdkjs/common/Images" --selection="$bin/font_selection.bin" \
  --output-web="$root/fonts" --use-system=false --use-system-user-fonts=false

# Pictures of the presentation themes. Drawing them takes many minutes, so they
# were drawn from this same package when Perimetr Cloud was built.
if [ -f /themes.tar ]; then
  tar -C "$root" --no-same-owner -xf /themes.tar
else
  for size in "" "--postfix=ios --params=280,224" "--postfix=android --params=280,224"; do
    # shellcheck disable=SC2086
    "$root/server/tools/allthemesgen" --converter-dir="$bin" --src="$root/sdkjs/slide/themes" \
      --output="$root/sdkjs/common/Images" $size
  done
fi

"$bin/x2t" -create-js-cache

# The build prefix of all addresses. It names this content, so browsers never mix two.
api=$root/web-apps/apps/api/documents/api.js
sed "s/{{HASH_POSTFIX}}/$1/g" "$api.tpl" >"$api"

for file in "$bin/AllFonts.js" "$bin/font_selection.bin" "$root/sdkjs/common/AllFonts.js" \
  "$root/sdkjs/slide/themes/themes.js" "$root/sdkjs/common/Images/themes_thumbnail.png" \
  "$root/sdkjs/word/sdk-all.cache" "$root/sdkjs/cell/sdk-all.cache" \
  "$root/sdkjs/slide/sdk-all.cache" "$api"; do
  [ -s "$file" ]
done
