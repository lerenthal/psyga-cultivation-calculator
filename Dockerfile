# =============================================================================
# PsygaBio Production System V6.0 -- container image
#
# A single Flask process serving the GMP batch calculators. It owns one
# SQLite database (the append-only document ledger) and one controlled
# configuration file (config.yaml). Everything that must survive a
# container replacement arrives as a bind mount, never baked into a layer:
#
#   /app/config     config.yaml + config_backups/   (read-write: the admin
#                   Settings screen edits config.yaml and writes backups)
#   /app/instance   psyga_gmp.db + secret_key +     (the ledger, the session
#                   initial_admin_password.txt        signing key, the first
#                                                   admin credential)
#
# The default configuration ships as /app/config.default.yaml and is
# copied into /app/config/config.yaml by the entrypoint ONLY when that
# file is absent. So a fresh host gets a working app, and an existing
# deployment never has its controlled recipe silently overwritten.
# =============================================================================

FROM python:3.12-slim

# curl is needed for the HEALTHCHECK. tzdata is needed because the ledger
# stamps local wall-clock timestamps (TZ is set in compose).
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl ca-certificates tzdata \
 && rm -rf /var/lib/apt/lists/*

# A non-root user with a fixed uid. The compose file overrides it with
# HOST_UID/HOST_GID so the bind mounts stay owned by the operator on the
# host -- see the "user:" key in docker-compose.yml.
RUN groupadd --system --gid 1001 psyga \
 && useradd --system --uid 1001 --gid psyga \
    --home /app --shell /sbin/nologin psyga

WORKDIR /app

# Dependencies first, so a code-only change does not reinstall them.
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt \
 && pip install --no-cache-dir "gunicorn==23.0.0"

# Application code. The configuration is NOT copied to /app/config (that
# is a mount point); the pristine default goes to /app/config.default.yaml.
COPY app.py /app/app.py
COPY templates /app/templates
COPY static /app/static
COPY config.yaml /app/config.default.yaml
COPY deploy/entrypoint.sh /app/entrypoint.sh

# Mount points. Both are bind-mounted by compose; created here so the
# image also runs standalone.
RUN mkdir -p /app/config/config_backups /app/instance \
 && chown -R psyga:psyga /app \
 && chmod +x /app/entrypoint.sh

USER psyga

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    TZ=Asia/Jerusalem \
    PSYGA_CONFIG_PATH=/app/config/config.yaml

EXPOSE 5000

# The healthcheck hits a real application route, not just the open port:
# GET /login renders the login page and touches the database, so it fails
# if the ledger is unreadable even though Flask is listening.
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD curl -fsS -o /dev/null http://127.0.0.1:5000/login || exit 1

ENTRYPOINT ["/app/entrypoint.sh"]
# One worker, several threads. The document-number allocator holds a
# process-wide lock across "count + insert"; a second worker process
# would take its own lock and could race it. One process keeps the
# allocation atomic -- see docs/DEPLOYMENT.md.
CMD ["gunicorn", "--bind", "0.0.0.0:5000", "--workers", "1", "--threads", "8", \
     "--timeout", "60", "--access-logfile", "-", "--error-logfile", "-", "app:app"]
