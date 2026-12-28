#!/bin/bash
# The first program in the sandbox of the editor. When one part ends, all end.
root=/var/www/onlyoffice/documentserver/server
export NODE_ENV=production-linux NODE_CONFIG_DIR=/etc/onlyoffice/documentserver
export NODE_DISABLE_COLORS=1 APPLICATION_NAME=ONLYOFFICE PKG_NATIVE_CACHE_PATH=/tmp/.cache

# The only two ways in and out: bytes between a socket in a folder and the
# loopback address of the sandbox, which has no other network.
link() { exec systemd-socket-activate -l "$1" /usr/lib/systemd/systemd-socket-proxyd --connections-max=1024 "$2" 2>/dev/null; }
link /run/perimetr/engine.sock 127.0.0.1:8000 &
link 127.0.0.1:8099 /run/perimetr/gateway.sock &

cd "$root/DocService" && LD_LIBRARY_PATH=$root/FileConverter/bin ./docservice &
wait -n
