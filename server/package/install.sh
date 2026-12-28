#!/bin/sh
# Perimetr Cloud @VERSION@ for Ubuntu 26.04, x86-64.
#
#   sh install.sh [--ip 192.168.1.10] [--clients 192.168.1.0/24] [--org NAME]
#                 [--port 8443] [--home FOLDER] [--name perimetr-cloud]
#                 [--copies FOLDER] [--keep 14] [--from-copy FOLDER]
#                 [--package FILE]     use a package file that is already here
#                 [--engine FILE]      the same for the package of the document editor
#
# Everything goes into one private folder and one service of the current user.
# When something is missing the script prints the command and stops before anything
# is changed. Only at a terminal, and only after an explicit yes, it installs
# bubblewrap or allows autostart with sudo.
set -eu
umask 077
export LC_ALL=C.UTF-8

SHA256='@SHA256@'
URL='@URL@'
# The document editor: the unmodified package of its vendor, from its own addresses.
ENGINE='@ENGINE@'
ENGINE_SIZE='@ENGINE_SIZE@'
ENGINE_SHA256='@ENGINE_SHA256@'
ENGINE_URLS='@ENGINE_URLS@'
# How the editor will run, see sandbox.ex.
ISOLATION='@ISOLATION@'
LIMITS='@LIMITS@'

# The document editor takes 0.3 GB at rest, 2.0 GB while it makes PDF files of two
# sheets of 150 000 rows, and never more than 4 GB; the site and PostgreSQL 0.3 GB.
MEMORY_MB=4096
# Two versions of the programs, an empty database and 14 copies of it take 2 GB;
# the rest is a start for documents.
DISK_MB=5000
# What the editor and our own programs take together under that load, and a reserve.
FREE_MEMORY_MB=2800
# The download of the editor takes 0.6 GB, ready for use it takes 2.1 GB more.
ENGINE_MB=3000

missing=
need() { missing="$missing
- $1
    $2
"; }

stop() { echo "Stopped: $*" >&2; exit 1; }
number() { case $1 in '' | *[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }

# The nearest folder that exists already: the disk of a folder still to be made.
place() {
  place=$1
  while [ ! -d "$place" ]; do place=$(dirname "$place"); done
  echo "$place"
}
free_mb() { number "$(df -Pm "$(place "$1")" 2>/dev/null | awk 'NR == 2 { print $4 }')"; }

check_system() {
  [ "$(id -u)" != 0 ] || stop "run this as an ordinary user, not as root and without sudo"
  [ "$(uname -m)" = x86_64 ] || stop "an x86-64 processor is required, this one is $(uname -m)"
  id=$(. /etc/os-release 2>/dev/null && echo "${ID-}") || id=
  release=$(. /etc/os-release 2>/dev/null && echo "${VERSION_ID-}") || release=
  [ "$id" = ubuntu ] && [ "$(number "${release%%.*}")" -ge 24 ] ||
    stop "Ubuntu 26.04 is required, this is ${id:-unknown} $release"
}

# True only for a person at a terminal who agreed in so many words.
agreed() {
  printf '%s Понадобится пароль администратора. [y/N] ' "$1"
  read -r answer || answer=
  case $answer in y | Y | yes | Yes | YES | да | Да | ДА) return 0 ;; *) return 1 ;; esac
}
can_ask() { [ -t 0 ] && [ -t 1 ] && command -v sudo >/dev/null 2>&1; }

check_services() {
  services=
  runtime=/run/user/$(id -u)
  if [ -z "${XDG_RUNTIME_DIR-}" ] && [ -d "$runtime" ]; then export XDG_RUNTIME_DIR="$runtime"; fi
  if ! command -v systemctl >/dev/null 2>&1; then
    need "systemd does not run here; a container cannot be this server" "use a real or virtual Ubuntu server"
  elif ! systemctl --user show-environment >/dev/null 2>&1; then
    need "services of this user are not available" \
      "sudo apt install dbus-user-session, then log in again directly or over ssh, not with su or sudo"
  else
    services=ok
  fi
}

# Tries the sandbox as the editor will use it: from a service of this user. That the
# program is there says nothing about whether this system lets it work.
try_sandbox() {
  # Lists of options without spaces of their own.
  # shellcheck disable=SC2086
  answer=$(systemd-run --user --quiet --wait --collect --pipe $LIMITS \
    /usr/bin/bwrap $ISOLATION -- /usr/bin/test -x /usr/lib/systemd/systemd-socket-proxyd 2>&1)
}

# Sets sandbox to: ok, absent when bubblewrap can be installed, or refused.
check_sandbox() {
  sandbox=refused
  [ -n "$services" ] || return 0
  if [ -x /usr/bin/bwrap ]; then
    if try_sandbox; then sandbox=ok; return; fi
    answer=$(printf '%s\n' "$answer" | tail -n 1)
    need "this system does not let the document editor run apart from other programs:
  ${answer:-the test failed without a message}" "use a server with Ubuntu 26.04"
  elif [ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null)" = 1 ] &&
    [ ! -e /etc/apparmor.d/bwrap-userns-restrict ]; then
    need "this system does not allow bubblewrap to run the document editor apart from other programs" \
      "use a server with Ubuntu 26.04"
  else
    sandbox=absent
  fi
}

offer_bubblewrap() {
  can_ask || return 0
  cat <<EOF
Редактор документов работает отдельно от остальных программ сервера. Для этого
нужна программа bubblewrap из Ubuntu, на этом сервере её нет. Команда:

    sudo apt-get install bubblewrap

EOF
  agreed 'Установить bubblewrap?' || return 0
  # Files of the system must not get the private mode of this script.
  (umask 022 && sudo apt-get install bubblewrap) ||
    stop "bubblewrap не установлен. Если пакет не найден, обновите список и запустите скрипт снова: sudo apt-get update"
  check_sandbox
}

lingers() { [ "$(loginctl show-user "$user" -p Linger --value 2>/dev/null)" = yes ]; }

allow_autostart() {
  if lingers; then return; fi
  loginctl --no-ask-password enable-linger >/dev/null 2>&1 || :
  if lingers || ! can_ask; then return; fi
  cat <<EOF
Служба должна запускаться вместе с сервером, без входа пользователя. Команда:

    sudo loginctl enable-linger $user

EOF
  agreed 'Разрешить автозапуск?' || return 0
  sudo loginctl enable-linger "$user" || stop "автозапуск не разрешён; выполните: sudo loginctl enable-linger $user"
}

check_resources() {
  memory=$(number "$(awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo)")
  [ "$memory" -ge "$MEMORY_MB" ] ||
    need "$memory MB of memory, at least $MEMORY_MB MB are needed" "give this server more memory"
  # During an update our own running service holds this memory.
  if [ -n "$first" ]; then
    memory=$(number "$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)")
    [ "$memory" -ge "$FREE_MEMORY_MB" ] ||
      need "$memory MB of memory are available now, at least $FREE_MEMORY_MB MB are needed" \
        "stop other large programs; to see them: ps aux --sort=-rss | head"
  fi
  disk=$DISK_MB
  if [ ! -d "$home/engine/$ENGINE" ]; then disk=$((disk + ENGINE_MB)); fi
  [ "$(free_mb "$home")" -ge "$disk" ] ||
    need "$(free_mb "$home") MB free for $home, at least $disk MB are needed" "free some space or choose another --home"
}

whole() {
  [ -f "$engine" ] && [ "$(stat -c %s "$engine")" = "$ENGINE_SIZE" ] &&
    [ "$(sha256sum "$engine" | cut -d' ' -f1)" = "$ENGINE_SHA256" ]
}

# Leaves the package of the editor in $engine. A download that was cut off stays
# there and is continued by the next run, from either address.
fetch_engine() {
  engine=$home/engine/$ENGINE.deb.part
  for from in $ENGINE_URLS; do
    if whole; then return; fi
    if [ -f "$engine" ] && [ "$(stat -c %s "$engine")" -ge "$ENGINE_SIZE" ]; then rm -f "$engine"; fi
    echo "Downloading the document editor ONLYOFFICE Docs, $((ENGINE_SIZE / 1000000)) MB, from ${from%"${from#https://*/}"}"
    curl -fL --proto '=https' --retry 3 -C - --progress-bar -o "$engine" "$from" || :
  done
  if whole; then return; fi
  if [ -f "$engine" ] && [ "$(stat -c %s "$engine")" -ge "$ENGINE_SIZE" ]; then
    rm -f "$engine"
    stop "the downloaded file is not the package of the vendor of the document editor"
  fi
  stop "the document editor could not be downloaded completely; run this script again to continue"
}

main() {
  home=$HOME/perimetr-cloud
  package=
  engine=
  update=
  count=$#
  while [ "$count" -gt 0 ]; do
    case $1 in
      --home | --package | --engine)
        [ "$count" -ge 2 ] || stop "$1 needs a value"
        case $1 in --home) home=$2 ;; --package) package=$2 ;; *) engine=$2 ;; esac
        shift 2
        count=$((count - 2))
        ;;
      --update) update=1; shift; count=$((count - 1)) ;;
      --ip | --clients | --org | --port | --name | --copies | --keep | --from-copy)
        [ "$count" -ge 2 ] || stop "$1 needs a value"
        value=$2
        case $1 in --copies | --from-copy) case $value in /*) ;; *) value=$PWD/$value ;; esac ;; esac
        set -- "$@" "$1" "$value"
        shift 2
        count=$((count - 2))
        ;;
      -h | --help) sed -n '2,/^set -eu/{/^#/s/^# \{0,1\}//p}' "$0"; exit 0 ;;
      *) stop "unknown option $1; see: sh install.sh --help" ;;
    esac
  done
  case $home in /*) ;; *) home=$PWD/$home ;; esac
  case $package in '' | /*) ;; *) package=$PWD/$package ;; esac
  case $engine in '' | /*) ;; *) engine=$PWD/$engine ;; esac
  [ -z "$engine" ] || [ -f "$engine" ] || stop "there is no file $engine"

  if [ -f "$home/config.json" ]; then first=; else first=1; fi

  check_system
  user=$(id -un)
  command -v curl >/dev/null 2>&1 || { [ -n "$package" ] && [ -n "$engine" ]; } ||
    need "curl is not installed" "sudo apt-get install curl"
  check_services
  check_sandbox
  check_resources
  # Nothing is offered on a server that lacks something else.
  if [ -z "$missing" ] && [ "$sandbox" = absent ]; then offer_bubblewrap; fi
  if [ "$sandbox" = absent ]; then need "bubblewrap is not installed" "sudo apt-get install bubblewrap"; fi
  if [ -z "$missing" ]; then allow_autostart; fi
  if [ -n "$services" ] && ! lingers; then
    need "services of this user do not start with the server" "sudo loginctl enable-linger $user"
  fi
  if [ -n "$missing" ]; then
    printf 'Nothing was changed. Still missing on this server:\n%s\nThen run this script again.\n' "$missing" >&2
    exit 1
  fi
  if [ -n "$update" ] && [ ! -f "$home/config.json" ]; then stop "Perimetr Cloud is not installed in $home"; fi

  if [ ! -e "$home" ]; then mkdir -p "$(dirname "$home")" && mkdir -m 700 "$home"; fi
  home=$(cd "$home" && pwd -P)
  [ -O "$home" ] && [ "$(stat -c %a "$home")" = 700 ] ||
    stop "$home must belong to you and be closed to others: chmod 700 $home"
  if [ -z "$(ls -A "$home")" ]; then fresh=1; else fresh=; fi
  mkdir -p "$home/releases"
  work=$(mktemp -d "$home/releases/.download-XXXXXX")
  trap 'rm -rf "$work"; [ -z "$fresh" ] || rmdir "$home/releases" "$home" 2>/dev/null || :' EXIT
  trap 'exit 130' INT TERM

  if [ -z "$package" ]; then
    echo "Downloading Perimetr Cloud"
    package=$work/package.tar.gz
    curl -fL --proto '=https' --retry 3 --progress-bar -o "$package" "$URL" || stop "the package could not be downloaded from $URL"
  fi
  [ "$(sha256sum "$package" | cut -d' ' -f1)" = "$SHA256" ] ||
    stop "the package does not match this script; download both again"
  tar -xzf "$package" -C "$work" --no-same-owner
  build=$(sha256sum "$work/perimetr-cloud/manifest.json" | cut -c1-12)
  if [ ! -d "$home/releases/$build" ]; then mv "$work/perimetr-cloud" "$home/releases/$build"; fi

  fresh=
  rm -rf "$work"

  # Before the running version stops, and visible: this is the longest part.
  if [ ! -d "$home/engine/$ENGINE" ]; then
    if [ ! -d "$home/engine" ]; then mkdir -m 700 "$home/engine"; fi
    if [ -z "$engine" ]; then fetch_engine; fi
    echo "Preparing the document editor, about two minutes"
    "$home/releases/$build/bin/perimetr" prepare "$engine" ||
      stop "the document editor could not be prepared; the service was not changed"
    rm -f "$home"/engine/*.part
  fi
  "$home/releases/$build/bin/perimetr" install "$@"
}

# The last line, so that a script cut off on the way does nothing.
main "$@"
