# =============================================================================
# PsygaBio Production System V6.0 -- operator entry point
#
#   ./deploy/ops.sh start | stop | restart | rebuild | logs | status |
#                          backup | restore | validate | shell | help
#
# Run it from the repository root (the directory holding docker-compose.yml).
# It works out the rest.
# =============================================================================
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
cd "$PROJECT_DIR"

# Compose v2 preferred, v1 accepted.
if docker compose version >/dev/null 2>&1; then
    COMPOSE=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE=(docker-compose)
else
    echo "ERROR: docker compose is not available on this host." >&2
    exit 1
fi

SERVICE=calculator
CONTAINER=psyga-calculator

# The secrets live in deploy/.env, not in the project root, so every
# compose invocation is pointed at that file explicitly. Without
# --env-file, compose resolves ${PSYGA_SECRET_KEY} from the shell and
# finds nothing -- the container then starts with an empty secret and
# generates its own admin password.
ENV_FILE="$PROJECT_DIR/deploy/.env"
COMPOSE_ENV=(--env-file "$ENV_FILE")

# The container runs as the host user so the bind-mounted ledger stays
# owned by the operator.
export HOST_UID="${HOST_UID:-$(id -u)}"
export HOST_GID="${HOST_GID:-$(id -g)}"

mkdir -p deploy/config deploy/data deploy/backups

die() { echo "ERROR: $*" >&2; exit 1; }

ensure_env() {
    if [ ! -f "$ENV_FILE" ]; then
        [ -f deploy/.env.example ] && cp deploy/.env.example "$ENV_FILE"
        chmod 600 "$ENV_FILE"
        echo "Created $ENV_FILE from the example. Edit it, then run this again."
        exit 1
    fi
    chmod 600 "$ENV_FILE"
}

cmd_start() {
    ensure_env
    "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" up -d --build
    echo
    echo "Waiting for the app to answer..."
    for i in $(seq 1 30); do
        code=$(curl -s -o /dev/null -w '%{http_code}' -m 5 \
               "http://127.0.0.1:${PSYGA_PORT:-5001}/login") || code="000"
        if [ "$code" = "200" ]; then
            echo "Up. Open http://$(hostname -I | awk '{print $1}'):${PSYGA_PORT:-5001}/login"
            return 0
        fi
        sleep 2
    done
    echo "The app did not answer on port ${PSYGA_PORT:-5001} within 60s." >&2
    "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" logs --tail=40 "$SERVICE" >&2
    return 1
}

cmd_stop() {
    "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" stop
    # Prove it is really gone: the port must refuse connections.
    # curl prints 000 itself when it cannot connect, so the fallback must
    # not add a second 000 - that produced a false warning.
    code=$(curl -s -o /dev/null -w '%{http_code}' -m 5 \
           "http://127.0.0.1:${PSYGA_PORT:-5001}/login") || code="000"
    [ "$code" = "000" ] && echo "Stopped - the port refuses connections." \
                        || echo "WARNING: something still answers on the port (HTTP $code)."
}

cmd_restart() { cmd_stop; cmd_start; }

cmd_rebuild() {
    ensure_env
    # Application code is COPY'd into the image, so a plain restart can
    # keep serving the previous build. This is the command to run after
    # any source change.
    "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" build --no-cache
    "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" up -d --force-recreate
}

cmd_logs() {
    if [ "${1:-}" = "follow" ]; then
        "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" logs -f "$SERVICE"
    else
        "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" logs --tail=200 "$SERVICE"
    fi
}

cmd_status() {
    "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" ps
    echo
    docker inspect "$CONTAINER" --format \
        'networks: {{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}
ports:    {{json .NetworkSettings.Ports}}
health:   {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}
exit:     {{.State.ExitCode}}' 2>/dev/null || echo "container not running"
}

cmd_backup() {
    ensure_env
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    mkdir -p deploy/backups
    # The ledger runs in WAL mode, so recent transactions live in the
    # -wal sidecar and a plain file copy can produce a database with no
    # tables in it. Use SQLite's own online backup API for a consistent
    # snapshot while the app keeps writing.
    "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" exec -T "$SERVICE" python - "$stamp" <<'PY'
import sqlite3, sys, os
stamp = sys.argv[1]
src = sqlite3.connect("/app/instance/psyga_gmp.db")
dst = sqlite3.connect("/tmp/backup.db")
with dst:
    src.backup(dst)
dst.close(); src.close()
print("snapshot written")
PY
    "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" cp "$SERVICE:/tmp/backup.db" "deploy/backups/psyga_gmp-$stamp.db"
    "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" exec -T "$SERVICE" rm -f /tmp/backup.db
    # Verify what was written - a backup nobody opened is not a backup.
    python3 - deploy/backups/psyga_gmp-$stamp.db <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
ok = con.execute("PRAGMA integrity_check").fetchone()[0]
tables = [r[0] for r in con.execute(
    "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")]
for t in ("batch_logs", "users", "config_changes"):
    if t in tables:
        n = con.execute(f"SELECT COUNT(*) FROM {t}").fetchone()[0]
        print(f"  {t}: {n} rows")
con.close()
print("integrity_check:", ok)
assert ok == "ok", "backup integrity check FAILED"
PY
    echo "Backup: deploy/backups/psyga_gmp-$stamp.db"
}

cmd_restore() {
    ensure_env
    file="${1:-}"
    [ -n "$file" ] || die "usage: ops.sh restore <backup.db>"
    [ -f "$file" ] || die "no such backup: $file"
    echo "This REPLACES the live ledger. Type 'restore' to confirm:"
    read -r answer
    [ "$answer" = "restore" ] || die "aborted"
    "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" stop "$SERVICE"
    # A stale WAL from the old database must not be replayed over the
    # restore.
    rm -f deploy/data/psyga_gmp.db-wal deploy/data/psyga_gmp.db-shm
    cp "$file" deploy/data/psyga_gmp.db
    cmd_start
}

cmd_validate() {
    ensure_env
    "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" config -q && echo "compose config: OK"
}

cmd_shell() { "${COMPOSE[@]}" "${COMPOSE_ENV[@]}" exec "$SERVICE" /bin/bash; }

cmd_help() {
    sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

case "${1:-help}" in
    start)    cmd_start ;;
    stop)     cmd_stop ;;
    restart)  cmd_restart ;;
    rebuild)  cmd_rebuild ;;
    logs)     cmd_logs "${2:-}" ;;
    status)   cmd_status ;;
    backup)   cmd_backup ;;
    restore)  cmd_restore "${2:-}" ;;
    validate) cmd_validate ;;
    shell)    cmd_shell ;;
    help|-h|--help) cmd_help ;;
    *) die "unknown command: $1 (try: ops.sh help)" ;;
esac
