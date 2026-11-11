#!/bin/sh
# A throwaway OpenSSH sshd for tests: the current user, 127.0.0.1 only, no root, no
# sudo, no shared config. Everything (host key, client key, authorized_keys, config,
# log, pid file) lives in DIR, which `stop.sh DIR` removes again.
#
#   tools/test-sshd/start.sh DIR PORT
#
# Prints the environment the local-sshd tests read (eval it, or let the tests run
# this script themselves):
#   CLACK_TEST_LOCAL_SSHD_PORT, CLACK_TEST_LOCAL_SSHD_PID, CLACK_TEST_LOCAL_SSHD_KEY,
#   CLACK_TEST_LOCAL_SSHD_AUTHORIZED_KEYS (tests may append a key they just made),
#   CLACK_TEST_LOCAL_SSHD_HOST_KEY (the host key's .pub file, for fingerprints).
#
# Optional, from the environment:
#   CLACK_TEST_SSHD_HOST_KEY_TYPE   ed25519 (default) or rsa (3072-bit): the only host key
#   CLACK_TEST_SSHD_EXTRA_CONFIG    more sshd_config lines, appended (newline-separated)
#
# Pubkey auth only. A non-root sshd can only log in the user running it. PATH in the
# session includes Homebrew so a locally installed mosh-server is found.
set -eu

DIR=${1:?usage: start.sh DIR PORT}
PORT=${2:?usage: start.sh DIR PORT}
SSHD=${CLACK_SSHD:-/usr/sbin/sshd}

[ -x "$SSHD" ] || { echo "no sshd at $SSHD" >&2; exit 2; }
SFTP_SERVER=${CLACK_SFTP_SERVER:-}
for candidate in /usr/libexec/sftp-server /usr/lib/openssh/sftp-server /usr/libexec/openssh/sftp-server; do
    [ -n "$SFTP_SERVER" ] || { [ -x "$candidate" ] && SFTP_SERVER=$candidate; }
done
mkdir -p "$DIR"
chmod 700 "$DIR"
DIR=$(cd "$DIR" && pwd -P)

HOST_KEY_TYPE=${CLACK_TEST_SSHD_HOST_KEY_TYPE:-ed25519}
case "$HOST_KEY_TYPE" in
    ed25519) ssh-keygen -q -t ed25519 -N '' -C clack-test-host -f "$DIR/host_key" ;;
    rsa) ssh-keygen -q -t rsa -b 3072 -N '' -C clack-test-host -f "$DIR/host_key" ;;
    *) echo "unknown CLACK_TEST_SSHD_HOST_KEY_TYPE $HOST_KEY_TYPE" >&2; exit 2 ;;
esac
ssh-keygen -q -t ed25519 -N '' -C clack-test-client -f "$DIR/id_ed25519"
cp "$DIR/id_ed25519.pub" "$DIR/authorized_keys"
chmod 600 "$DIR/authorized_keys"

cat > "$DIR/sshd_config" <<EOF
Port $PORT
ListenAddress 127.0.0.1
HostKey $DIR/host_key
AuthorizedKeysFile $DIR/authorized_keys
PidFile $DIR/sshd.pid
UsePAM no
StrictModes no
PubkeyAuthentication yes
PasswordAuthentication no
AcceptEnv LANG LC_*
${SFTP_SERVER:+Subsystem sftp $SFTP_SERVER}
KbdInteractiveAuthentication no
PerSourcePenalties no
MaxStartups 50
SetEnv PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
LogLevel VERBOSE
EOF
if [ -n "${CLACK_TEST_SSHD_EXTRA_CONFIG:-}" ]; then
    printf '%s\n' "$CLACK_TEST_SSHD_EXTRA_CONFIG" >> "$DIR/sshd_config"
fi

"$SSHD" -t -f "$DIR/sshd_config"
nohup "$SSHD" -D -e -f "$DIR/sshd_config" > "$DIR/sshd.log" 2>&1 < /dev/null &
PID=$!
echo "$PID" > "$DIR/listener.pid"

# Wait (up to ~5 s) for the port to accept connections.
i=0
until nc -z 127.0.0.1 "$PORT" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -gt 50 ] || ! kill -0 "$PID" 2>/dev/null; then
        echo "sshd did not start; log:" >&2
        cat "$DIR/sshd.log" >&2
        kill "$PID" 2>/dev/null || true
        exit 1
    fi
    sleep 0.1
done

echo "CLACK_TEST_LOCAL_SSHD_PORT=$PORT"
echo "CLACK_TEST_LOCAL_SSHD_PID=$PID"
echo "CLACK_TEST_LOCAL_SSHD_KEY=$DIR/id_ed25519"
echo "CLACK_TEST_LOCAL_SSHD_AUTHORIZED_KEYS=$DIR/authorized_keys"
echo "CLACK_TEST_LOCAL_SSHD_HOST_KEY=$DIR/host_key.pub"
