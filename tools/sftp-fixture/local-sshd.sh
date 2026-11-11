#!/bin/bash
# A private, user-level OpenSSH sshd on 127.0.0.1 for the SSH and SFTP integration
# tests, when no test server is reachable. No sudo: it runs as you, logs in only you,
# and lives entirely in a temp directory (its own host key, client key,
# authorized_keys and config). Nothing outside that directory is touched.
#
#   tools/sftp-fixture/local-sshd.sh start [port]   # default port 22222; prints env exports
#   tools/sftp-fixture/local-sshd.sh stop
#
# Then, e.g.:
#   eval "$(tools/sftp-fixture/local-sshd.sh start)"
#   (cd ClackCore && swift test --filter SFTPIntegrationTests)
#
# The exports cover both the CLACK_TEST_* (TestServer) and CLACK_TEST_LOCAL_SSHD_*
# (LocalSSHD) variables. macOS: sftp-server is /usr/libexec/sftp-server; elsewhere
# set SFTP_SERVER. The state directory defaults to $TMPDIR/clack-local-sshd
# (override with CLACK_LOCAL_SSHD_DIR).
set -euo pipefail

DIR="${CLACK_LOCAL_SSHD_DIR:-${TMPDIR:-/tmp}/clack-local-sshd}"
SSHD="${SSHD:-/usr/sbin/sshd}"
if [[ -z "${SFTP_SERVER:-}" ]]; then
    for candidate in /usr/libexec/sftp-server /usr/lib/openssh/sftp-server /usr/libexec/openssh/sftp-server; do
        [[ -x "$candidate" ]] && SFTP_SERVER="$candidate" && break
    done
fi

stop() {
    if [[ -f "$DIR/sshd.pid" ]]; then
        kill "$(cat "$DIR/sshd.pid")" 2>/dev/null || true
        rm -f "$DIR/sshd.pid"
    fi
}

case "${1:-}" in
start)
    PORT="${2:-22222}"
    stop
    mkdir -p "$DIR"
    chmod 700 "$DIR"
    [[ -f "$DIR/host_ed25519" ]] || ssh-keygen -q -t ed25519 -N '' -C clack-local-sshd-host -f "$DIR/host_ed25519"
    [[ -f "$DIR/client_ed25519" ]] || ssh-keygen -q -t ed25519 -N '' -C clack-local-sshd-client -f "$DIR/client_ed25519"
    cp "$DIR/client_ed25519.pub" "$DIR/authorized_keys"
    chmod 600 "$DIR/authorized_keys"
    cat > "$DIR/sshd_config" <<EOF
Port $PORT
ListenAddress 127.0.0.1
HostKey $DIR/host_ed25519
AuthorizedKeysFile $DIR/authorized_keys
PidFile $DIR/sshd.pid
UsePAM no
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PerSourcePenalties no
AcceptEnv LANG LC_*
Subsystem sftp ${SFTP_SERVER:?no sftp-server found; set SFTP_SERVER}
EOF
    # -D keeps it in the foreground of its own background job; -e logs to the file.
    nohup "$SSHD" -D -e -f "$DIR/sshd_config" > "$DIR/sshd.log" 2>&1 &
    echo $! > "$DIR/sshd.pid"
    for _ in $(seq 1 50); do
        nc -z 127.0.0.1 "$PORT" 2>/dev/null && break
        sleep 0.1
    done
    nc -z 127.0.0.1 "$PORT" 2>/dev/null || { echo "sshd did not start; see $DIR/sshd.log" >&2; exit 1; }
    cat <<EOF
export CLACK_TEST_HOST=127.0.0.1
export CLACK_TEST_PORT=$PORT
export CLACK_TEST_USER=$(id -un)
export CLACK_TEST_KEY=$DIR/client_ed25519
export CLACK_TEST_LOCAL_SSHD_PORT=$PORT
export CLACK_TEST_LOCAL_SSHD_PID=$(cat "$DIR/sshd.pid")
export CLACK_TEST_LOCAL_SSHD_KEY=$DIR/client_ed25519
EOF
    ;;
stop)
    stop
    ;;
*)
    echo "usage: $0 start [port] | stop" >&2
    exit 2
    ;;
esac
