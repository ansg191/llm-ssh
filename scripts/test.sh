#!/usr/bin/env bash
# Runs all of Tern's tests: unit, integration and UI.
#
# Starts a throwaway SSH server with fresh keys for the integration and UI tests,
# and stops it afterwards. Without the server those tests skip.
#
#   scripts/test.sh                       # iPhone 17 simulator
#   scripts/test.sh macos                 # Mac: unit and integration tests (UI tests run on the simulator)
#   DESTINATION='platform=iOS Simulator,name=iPhone 18 Pro' scripts/test.sh
#   scripts/test.sh ios -only-testing:llm-sshTests      # extra arguments go to xcodebuild
#   XCTESTRUN=path/to/x.xctestrun scripts/test.sh ...   # tests an earlier build-for-testing
#
# TERN_TEST_SSH_SERVER picks the server:
#   docker (default)  an Alpine container (TestSupport/sshd); needs Docker (OrbStack)
#   local             this Mac's own sshd, running as you on 127.0.0.1 and accepting only the
#                     test keys; used in CI, where macOS runners have no Docker
set -euo pipefail
cd "$(dirname "$0")/.."

target="${1:-ios}"
[ $# -gt 0 ] && shift
case "$target" in
  ios) destination="${DESTINATION:-platform=iOS Simulator,name=iPhone 17}"; extra=() ;;
  macos) destination="platform=macOS"; extra=(-skip-testing:llm-sshUITests) ;;
  *) echo "usage: $0 [ios|macos] [xcodebuild arguments]" >&2; exit 2 ;;
esac

server="${TERN_TEST_SSH_SERVER:-docker}"
port="${TERN_TEST_SSH_PORT:-2222}"
name=tern-sshd-test
work="$(mktemp -d)"
sshd_pid=""
cleanup() {
  if [ -n "$sshd_pid" ]; then kill "$sshd_pid" 2>/dev/null || true; fi
  # Tests that were cut off leave their agents behind as well.
  for pid in "$work"/state/tern/agents/*/pid; do
    [ -f "$pid" ] && kill "$(cat "$pid")" 2>/dev/null || true
  done
  if [ "$server" = local ] && [ -n "${tmux:-}" ]; then
    # Tests that were cut off leave their tmux server behind, and tmux leaves its sockets.
    for socket in "/tmp/tmux-$(id -u)/tern-test-$port-"*; do
      tmux -S "$socket" kill-server 2>/dev/null || true
      rm -f "$socket"
    done
  fi
  if [ "$server" = docker ]; then docker rm -f "$name" >/dev/null 2>&1 || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

ssh-keygen -q -t ecdsa -b 384 -N '' -C tern-tests -f "$work/key"
# The other kinds of key Tern signs in with.
ssh-keygen -q -t ecdsa -b 521 -N '' -C tern-tests-p521 -f "$work/key_p521"
ssh-keygen -q -t rsa -b 3072 -N '' -C tern-tests-rsa -f "$work/key_rsa"
cat "$work"/key*.pub > "$work/authorized_keys"
encode() { base64 < "$1" | tr -d '\n'; }

case "$server" in
  docker)
    if ! docker info >/dev/null 2>&1; then
      echo "Docker isn't running. Start OrbStack (open /Applications/OrbStack.app), or set TERN_TEST_SSH_SERVER=local." >&2
      exit 1
    fi
    docker build -q -t "$name" TestSupport/sshd >/dev/null
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker run -d --name "$name" -p "127.0.0.1:$port:22" -e AUTHORIZED_KEYS="$(cat "$work/authorized_keys")" "$name" >/dev/null
    user=tern
    os=Alpine
    tmux=1
    agent=/usr/local/bin/acp-agent
    ;;
  local)
    ssh-keygen -q -t ecdsa -b 384 -N '' -C tern-tests-host -f "$work/host_key"
    chmod 600 "$work/authorized_keys"
    cat > "$work/sshd_config" <<EOF
Port $port
ListenAddress 127.0.0.1
HostKey $work/host_key
PidFile $work/sshd.pid
AllowUsers $(id -un)
AuthorizedKeysFile $work/authorized_keys
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
# Some tests sign in with the wrong key. A few of those, and sshd would lock out the rest.
PerSourcePenalties no
# The tests type into shells and kill them. With an empty configuration for zsh, they leave your
# history alone, and a lock on it that a killed shell leaves behind can't hold up the next ones.
# Coding agents, and the one for the tests, keep their files out of your home as well.
SetEnv ZDOTDIR=$work/shell XDG_STATE_HOME=$work/state ACP_AGENT_HOME=$work/state
EOF
    mkdir "$work/shell" "$work/state"
    echo "unset HISTFILE" > "$work/shell/.zshrc"
    /usr/sbin/sshd -D -e -f "$work/sshd_config" 2>"$work/sshd.log" &
    sshd_pid=$!
    user="$(id -un)"
    os=macOS
    tmux="$(command -v tmux >/dev/null && echo 1 || true)"
    agent="$PWD/TestSupport/sshd/acp-agent"
    ;;
  *) echo "TERN_TEST_SSH_SERVER must be docker or local" >&2; exit 2 ;;
esac

ready=""
for _ in $(seq 1 50); do
  if ssh-keyscan -T 1 -p "$port" 127.0.0.1 >/dev/null 2>&1; then ready=1; break; fi
  sleep 0.2
done
if [ -z "$ready" ]; then
  echo "The test SSH server didn't start on port $port." >&2
  [ -f "$work/sshd.log" ] && cat "$work/sshd.log" >&2
  exit 1
fi

if [ -n "${XCTESTRUN:-}" ]; then
  action=(test-without-building -xctestrun "$XCTESTRUN")
else
  action=(test -project llm-ssh.xcodeproj -scheme llm-ssh)
fi

# xcodebuild hands TEST_RUNNER_* variables to the tests without the prefix.
TEST_RUNNER_TERN_TEST_SSH_PORT="$port" \
TEST_RUNNER_TERN_TEST_SSH_USER="$user" \
TEST_RUNNER_TERN_TEST_SSH_OS="$os" \
TEST_RUNNER_TERN_TEST_TMUX="$tmux" \
TEST_RUNNER_TERN_TEST_AGENT="$agent" \
TEST_RUNNER_TERN_TEST_SSH_KEY="$(encode "$work/key")" \
TEST_RUNNER_TERN_TEST_SSH_OTHER_KEYS="$(encode "$work/key_p521"),$(encode "$work/key_rsa")" \
  xcodebuild "${action[@]}" -destination "$destination" ${extra[@]+"${extra[@]}"} "$@"
