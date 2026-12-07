#!/bin/sh
# =============================================================================
# Container entrypoint for the PsygaBio Production System.
#
# One job: make sure the controlled configuration exists at the path the
# app reads, then hand over to the server.
#
# The image ships the pristine recipe as /app/config.default.yaml. The
# live configuration lives in /app/config/config.yaml, which is a bind
# mount from the host. If that file is missing (first boot, or a fresh
# host), the default is copied in. If it exists, it is left completely
# alone -- an administrator's edit is never overwritten by a restart.
#
# The copy is a plain file copy, not a symlink, so the admin Settings
# screen's atomic replace (write temp + rename over the target) works
# on the mounted file rather than replacing a link.
# =============================================================================
set -eu

CONFIG_PATH="${PSYGA_CONFIG_PATH:-/app/config/config.yaml}"
DEFAULT_PATH="${PSYGA_CONFIG_DEFAULT:-/app/config.default.yaml}"

mkdir -p "$(dirname "$CONFIG_PATH")" /app/instance

if [ -f "$CONFIG_PATH" ]; then
    echo "[entrypoint] using existing configuration at $CONFIG_PATH"
else
    echo "[entrypoint] no configuration found -- seeding from $DEFAULT_PATH"
    cp "$DEFAULT_PATH" "$CONFIG_PATH"
fi

# The ledger and the session signing key live in the instance folder.
# Print whether they exist yet, so a first boot is distinguishable from
# a restart in the container log.
if [ -f /app/instance/psyga_gmp.db ]; then
    echo "[entrypoint] existing ledger found at /app/instance/psyga_gmp.db"
else
    echo "[entrypoint] no ledger yet -- a new one will be created"
fi

exec "$@"
