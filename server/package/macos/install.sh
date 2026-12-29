#!/bin/sh
# Perimetr Cloud @VERSION@ for macOS 14+, Apple silicon (arm64).
#
#   sh install-mac.sh [--ip 192.168.1.10] [--clients 192.168.1.0/24] [--org NAME]
#                     [--port 8443] [--home FOLDER] [--name perimetr-cloud]
#                     [--copies FOLDER] [--keep 14] [--from-copy FOLDER]
#                     [--package FILE]   use a package file that is already here
#                     [--engine FILE]    the same for the package of the document editor
#
# Everything goes into one private folder and one LaunchAgent of the current user.
# No administrator password and no changes to system settings.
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

MEMORY_MB=4096
DISK_MB=5000
FREE_MEMORY_MB=2800
ENGINE_MB=3000

missing=
need() { missing="$missing
- $1
    $2
"; }

stop() { echo "Stopped: $*" >&2; exit 1; }
number() { case $1 in '' | *[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
size_of() { wc -c <"$1" | tr -d ' '; }

place() {
  place=$1
  while [ ! -d "$place" ]; do place=$(dirname "$place"); done
  echo "$place"
}

resolve() {
  tail=
  dir=$1
  while [ ! -d "$dir" ]; do
    tail=/$(basename "$dir")$tail
    dir=$(dirname "$dir")
  done
  printf '%s%s\n' "$(cd "$dir" && pwd -P)" "$tail"
}

free_mb() { number "$(df -Pm "$(place "$1")" 2>/dev/null | awk 'NR == 2 { print $4 }')"; }

check_system() {
  [ "$(id -u)" != 0 ] || stop "run this as an ordinary user, not as root and without sudo"
  [ "$(uname -s)" = Darwin ] || stop "macOS 14 or newer on Apple silicon is required"
  [ "$(uname -m)" = arm64 ] || stop "an Apple silicon (arm64) Mac is required, this processor is $(uname -m)"
  release=$(sw_vers -productVersion 2>/dev/null || echo 0)
  [ "$(number "${release%%.*}")" -ge 14 ] ||
    stop "macOS 14 or newer is required, this is macOS $release"
}

check_services() {
  uid=$(id -u)
  if ! /bin/launchctl print "gui/$uid" >/dev/null 2>&1; then
    need "user agents are not active because this user is not signed in on the screen of this Mac" \
      "sign in on the Mac screen (and enable automatic login in System Settings -> Users & Groups)"
  fi
}

check_sandbox() {
  answer=$(/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' /usr/bin/true 2>&1) || {
    answer=$(printf '%s\n' "$answer" | tail -n 1)
    need "this Mac does not let the document editor run apart from other programs:
  ${answer:-the test failed without a message}" "use macOS 14 or newer on a real Mac"
  }
}

available_mb() {
  vm_stat 2>/dev/null | awk '
    /page size of [0-9]+ bytes/ {
      for (i = 1; i <= NF; i++) if ($i == "of") size = $(i + 1) + 0
    }
    /^Pages free:/ || /^File-backed pages:/ {
      gsub(/\./, "", $NF)
      pages += $NF + 0
    }
    END { print int(pages * (size ? size : 16384) / 1048576) }
  '
}

check_resources() {
  bytes=$(number "$(sysctl -n hw.memsize 2>/dev/null || echo 0)")
  memory=$((bytes / 1048576))
  [ "$memory" -ge "$MEMORY_MB" ] ||
    need "$memory MB of memory, at least $MEMORY_MB MB are needed" "use a Mac with at least 8 GB of memory"
  if [ -n "$first" ]; then
    avail=$(number "$(available_mb)")
    [ "$avail" -ge "$FREE_MEMORY_MB" ] ||
      need "$avail MB of memory are available now, at least $FREE_MEMORY_MB MB are needed" \
        "close other large applications and run this script again"
  fi
  disk=$DISK_MB
  if [ ! -d "$home/engine/$ENGINE" ]; then disk=$((disk + ENGINE_MB)); fi
  [ "$(free_mb "$home")" -ge "$disk" ] ||
    need "$(free_mb "$home") MB free for $home, at least $disk MB are needed" "free some space or choose another --home"
}

whole() {
  [ -f "$engine" ] && [ "$(size_of "$engine")" = "$ENGINE_SIZE" ] &&
    [ "$(sha "$engine")" = "$ENGINE_SHA256" ]
}

fetch_engine() {
  engine=$home/engine/$ENGINE.deb.part
  for from in $ENGINE_URLS; do
    if whole; then return; fi
    if [ -f "$engine" ] && [ "$(size_of "$engine")" -ge "$ENGINE_SIZE" ]; then rm -f "$engine"; fi
    echo "Downloading the document editor ONLYOFFICE Docs, $((ENGINE_SIZE / 1000000)) MB, from ${from%"${from#https://*/}"}"
    curl -fL --proto '=https' --retry 3 -C - --progress-bar -o "$engine" "$from" || :
  done
  if whole; then return; fi
  if [ -f "$engine" ] && [ "$(size_of "$engine")" -ge "$ENGINE_SIZE" ]; then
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
      *) stop "unknown option $1; see: sh install-mac.sh --help" ;;
    esac
  done
  case $home in /*) ;; *) home=$PWD/$home ;; esac
  case $package in '' | /*) ;; *) package=$PWD/$package ;; esac
  case $engine in '' | /*) ;; *) engine=$PWD/$engine ;; esac
  [ -z "$engine" ] || [ -f "$engine" ] || stop "there is no file $engine"

  check_system
  real_home=$(resolve "$home")
  [ "$(printf '%s/run/gateway.sock' "$real_home" | wc -c | tr -d ' ')" -le 103 ] ||
    stop "the folder path $real_home is too long for a local socket; choose a shorter --home"

  if [ -f "$home/config.json" ]; then first=; else first=1; fi

  command -v curl >/dev/null 2>&1 || { [ -n "$package" ] && [ -n "$engine" ]; } ||
    need "curl is not available" "reinstall the command line tools of macOS"
  check_services
  check_sandbox
  check_resources
  if [ -n "$missing" ]; then
    printf 'Nothing was changed. Still missing on this Mac:\n%s\nThen run this script again.\n' "$missing" >&2
    exit 1
  fi
  if [ -n "$update" ] && [ ! -f "$home/config.json" ]; then stop "Perimetr Cloud is not installed in $home"; fi

  if [ ! -e "$home" ]; then mkdir -p "$(dirname "$home")" && mkdir -m 700 "$home"; fi
  home=$(cd "$home" && pwd -P)
  [ -O "$home" ] && [ "$(stat -f %Lp "$home")" = 700 ] ||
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
  [ "$(sha "$package")" = "$SHA256" ] ||
    stop "the package does not match this script; download both again"
  tar -xzof "$package" -C "$work"
  build=$(sha "$work/perimetr-cloud/manifest.json" | cut -c1-12)
  if [ ! -d "$home/releases/$build" ]; then mv "$work/perimetr-cloud" "$home/releases/$build"; fi

  fresh=
  rm -rf "$work"

  if [ ! -d "$home/engine/$ENGINE" ]; then
    if [ ! -d "$home/engine" ]; then mkdir -m 700 "$home/engine"; fi
    if [ -z "$engine" ]; then fetch_engine; fi
    echo "Preparing the document editor, about a minute"
    "$home/releases/$build/bin/perimetr" prepare "$engine" ||
      stop "the document editor could not be prepared; the service was not changed"
    rm -f "$home"/engine/*.part
  fi
  "$home/releases/$build/bin/perimetr" install "$@"
}

# The last line, so that a script cut off on the way does nothing.
main "$@"
