#!/usr/bin/env bash
# Runs all of Tern's tests: unit, integration and UI.
#
# Starts a throwaway SSH server in Docker (OrbStack) with a fresh P-384 key for the
# integration and UI tests, and removes it afterwards. Without the server those tests skip.
#
#   scripts/test.sh                       # iPhone 17 simulator
#   scripts/test.sh macos                 # Mac: unit and integration tests (UI tests run on the simulator)
#   DESTINATION='platform=iOS Simulator,name=iPhone 18 Pro' scripts/test.sh
#   scripts/test.sh ios -only-testing:llm-sshTests      # extra arguments go to xcodebuild
set -euo pipefail
cd "$(dirname "$0")/.."

target="${1:-ios}"
[ $# -gt 0 ] && shift
case "$target" in
  ios) destination="${DESTINATION:-platform=iOS Simulator,name=iPhone 17}"; extra=() ;;
  macos) destination="platform=macOS"; extra=(-skip-testing:llm-sshUITests) ;;
  *) echo "usage: $0 [ios|macos] [xcodebuild arguments]" >&2; exit 2 ;;
esac

port="${TERN_TEST_SSH_PORT:-2222}"
name=tern-sshd-test
work="$(mktemp -d)"
cleanup() {
  docker rm -f "$name" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

if ! docker info >/dev/null 2>&1; then
  echo "Docker isn't running. Start OrbStack (open /Applications/OrbStack.app) and try again." >&2
  exit 1
fi

ssh-keygen -q -t ecdsa -b 384 -N '' -C tern-tests -f "$work/key"
docker build -q -t "$name" TestSupport/sshd >/dev/null
docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" -p "127.0.0.1:$port:22" -e AUTHORIZED_KEYS="$(cat "$work/key.pub")" "$name" >/dev/null

for _ in $(seq 1 50); do
  ssh-keyscan -T 1 -p "$port" 127.0.0.1 >/dev/null 2>&1 && break
  sleep 0.2
done

# xcodebuild hands TEST_RUNNER_* variables to the tests without the prefix.
TEST_RUNNER_TERN_TEST_SSH_PORT="$port" \
TEST_RUNNER_TERN_TEST_SSH_KEY="$(base64 < "$work/key" | tr -d '\n')" \
  xcodebuild test -project llm-ssh.xcodeproj -scheme llm-ssh -destination "$destination" ${extra[@]+"${extra[@]}"} "$@"
