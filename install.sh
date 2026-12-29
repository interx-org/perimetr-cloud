#!/bin/sh
# Installs or updates Perimetr Cloud on this Ubuntu or macOS server from a clone:
#
#   sh install.sh
#
# Nothing is built here. The script fetches the installer of the latest release and
# hands all options over to it; that one checks the server and the package.
set -eu
umask 077

BASE=https://github.com/interx-org/perimetr-cloud/releases/latest/download

stop() { echo "Остановлено: $*" >&2; exit 1; }

# Resolves existing parents without GNU `realpath -m`, which macOS does not have.
resolve() {
  tail=
  dir=$1
  case $dir in /*) ;; *) dir=$PWD/$dir ;; esac
  while [ ! -d "$dir" ]; do
    tail=/$(basename "$dir")$tail
    dir=$(dirname "$dir")
  done
  printf '%s%s\n' "$(cd "$dir" && pwd -P)" "$tail"
}

main() {
  [ "$(id -u)" != 0 ] || stop 'запустите скрипт обычным пользователем, без sudo.'
  if [ "$(uname -s)" = Darwin ]; then
    script=install-mac.sh
    command -v curl >/dev/null 2>&1 || stop 'нет программы curl.'
  else
    script=install.sh
    command -v curl >/dev/null 2>&1 || stop 'нет программы curl. Выполните: sudo apt-get install curl'
  fi
  url=$BASE/$script

  # The usual folder of the installation is ~/perimetr-cloud, and a clone made in
  # the home folder has the same name. Keys and documents never go into a clone.
  clone=$(cd "$(dirname "$0")" && pwd -P)
  home=
  previous=
  for option in "$@"; do
    [ "$previous" != --home ] || home=$option
    previous=$option
  done
  chosen=$(resolve "${home:-$HOME/perimetr-cloud}")
  case $chosen/ in
    "$clone"/*)
      [ -z "$home" ] || stop "папка установки $home лежит внутри клона. Укажите другую в --home."
      home=$HOME/perimetr-cloud-server
      set -- "$@" --home "$home"
      echo "Папка установки: $home, потому что ~/perimetr-cloud занята клоном."
      ;;
  esac

  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  trap 'exit 130' INT TERM
  curl -fsSL --proto '=https' --retry 3 -o "$work/$script" "$url" ||
    stop "не удалось скачать $url. Проверьте интернет и что выпуск опубликован."
  # The last line of the release script is its call: a cut off file is not run.
  [ "$(tail -n 1 "$work/$script")" = 'main "$@"' ] || stop 'установщик скачался не полностью. Повторите.'
  sh "$work/$script" "$@"
}

main "$@"
