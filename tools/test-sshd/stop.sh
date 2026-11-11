#!/bin/sh
# Stops a sshd started by start.sh DIR (and its open connections) and removes DIR.
#
#   tools/test-sshd/stop.sh DIR
set -u

DIR=${1:?usage: stop.sh DIR}
[ -d "$DIR" ] || exit 0
if [ -f "$DIR/listener.pid" ]; then
    PID=$(cat "$DIR/listener.pid")
    pkill -P "$PID" 2>/dev/null || true
    kill "$PID" 2>/dev/null || true
fi
# Only ever remove a directory this script family made.
[ -f "$DIR/sshd_config" ] && rm -rf "$DIR"
exit 0
