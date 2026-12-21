#!/bin/sh
# The test key's public half arrives in AUTHORIZED_KEYS, so no key is baked into the image.
set -e
printf '%s\n' "${AUTHORIZED_KEYS:?set AUTHORIZED_KEYS to the test public key}" > /home/tern/.ssh/authorized_keys
chown tern:tern /home/tern/.ssh/authorized_keys
chmod 600 /home/tern/.ssh/authorized_keys
exec /usr/sbin/sshd -D -e
