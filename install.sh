#!/bin/sh
# Installs or updates Perimetr Cloud on this Ubuntu server from a clone:
#
#   sh install.sh --ip 192.168.1.10 --clients 192.168.1.0/24 --org "ООО Пример"
#
# Nothing is built here. The script fetches install.sh of the latest release and
# hands all options over to it; that one checks the server and the package.
set -eu
umask 077

URL=https://github.com/interx-org/perimetr-cloud/releases/latest/download/install.sh

stop() { echo "Остановлено: $*" >&2; exit 1; }

main() {
  [ "$(id -u)" != 0 ] || stop 'запустите скрипт обычным пользователем, без sudo.'
  command -v curl >/dev/null 2>&1 || stop 'нет программы curl. Выполните: sudo apt-get install curl'

  # The usual folder of the installation is ~/perimetr-cloud, and a clone made in
  # the home folder has the same name. Keys and documents never go into a clone.
  clone=$(cd "$(dirname "$0")" && pwd -P)
  home=
  previous=
  for option in "$@"; do
    [ "$previous" != --home ] || home=$option
    previous=$option
  done
  chosen=$(realpath -m -- "${home:-$HOME/perimetr-cloud}")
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
  curl -fsSL --proto '=https' --retry 3 -o "$work/install.sh" "$URL" ||
    stop "не удалось скачать $URL. Проверьте интернет и что выпуск опубликован."
  # The last line of the release script is its call: a cut off file is not run.
  [ "$(tail -n 1 "$work/install.sh")" = 'main "$@"' ] || stop 'установщик скачался не полностью. Повторите.'
  sh "$work/install.sh" "$@"
}

main "$@"
