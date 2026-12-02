#!/usr/bin/env bash
# Container entrypoint.
# 1. Ensures the storage directory exists.
# 2. Backs up the SQLite database, then runs Django migrations.
# 3. Seeds the default models when they live on a volume (OMMR4ALL_DEFAULT_MODELS_ROOT).
# 4. Makes the database/storage writable for the Apache (www-data) workers.
# 5. Creates a superuser if DJANGO_SUPERUSER_* vars are set and none exists yet.
# 6. Execs the CMD (apachectl -D FOREGROUND).
#
# Normally this runs as root and Apache then drops to www-data for its workers. It also runs
# as an unprivileged user (e.g. Kubernetes `runAsUser: 33` with an `fsGroup` that makes the
# volumes group writable): every ownership fix below is skipped then, because it would fail,
# and the platform is responsible for the permissions instead.

set -euo pipefail

PYTHON=/opt/ommr4all/ommr4all-deploy-venv/bin/python
MANAGE=/opt/ommr4all/ommr4all-deploy/modules/ommr4all-server/manage.py

if [[ "$(id -u)" == "0" ]]; then
    IS_ROOT=1
else
    IS_ROOT=0
    echo "==> Running as uid $(id -u):$(id -g), not root: skipping the ownership fixes."
    echo "    Database, storage, default models and the weight caches have to be writable"
    echo "    for this user already (Kubernetes: fsGroup; docker: chown the host directories)."
fi

# chmod/chown only make sense as root -- as another user they fail even when the target is
# writable, and a failure here must not stop the server from starting.
fix_perms() {
    [[ "$IS_ROOT" == "1" ]] || return 0
    "$@" || echo "!! ${*} failed" >&2
}

# Both paths are container-side and configurable from the .env file (see
# docker-compose.yml). settings.py reads the same two variables, so whatever is
# set here is exactly what Django uses. The DB defaults into the storage mount
# so a plain `docker run` with only the storage volume still persists it.
STORAGE="${OMMR4ALL_STORAGE_ROOT:-/opt/ommr4all/storage}"
DB="${OMMR4ALL_DB_PATH:-$STORAGE/db.sqlite3}"
export OMMR4ALL_STORAGE_ROOT="$STORAGE"
export OMMR4ALL_DB_PATH="$DB"

echo "==> Storage:  $STORAGE"
echo "==> Database: $DB"

mkdir -p "$STORAGE" "$(dirname "$DB")"

if [[ -f "$DB" ]]; then
    echo "==> Backing up database to $DB.backup..."
    # NOT a plain cp: the database runs in WAL mode (see database/apps.py), so
    # committed transactions may still live in the -wal side file and copying only
    # the main file would silently drop them. sqlite3's backup API pulls in the WAL.
    if ! "$PYTHON" - "$DB" "$DB.backup" <<'PY'
import sqlite3
import sys

src, dst = sys.argv[1], sys.argv[2]
source = sqlite3.connect(src)
try:
    target = sqlite3.connect(dst)
    try:
        source.backup(target)
    finally:
        target.close()
finally:
    source.close()
PY
    then
        echo "!! Could not back up the database. Aborting startup." >&2
        exit 1
    fi
fi

echo "==> Running database migrations..."
if ! "$PYTHON" "$MANAGE" migrate --noinput; then
    echo "!! Database migration failed." >&2
    if [[ -f "$DB.backup" ]]; then
        echo "!! Restoring database from $DB.backup (pre-migration state)." >&2
        cp "$DB.backup" "$DB"
        # the -wal/-shm of the half-migrated database describe the file we just
        # replaced; leaving them behind would mix the two states
        rm -f "$DB-wal" "$DB-shm"
    fi
    echo "!! Aborting startup so the database is not left half-migrated." >&2
    echo "!! The pre-migration backup is preserved at $DB.backup." >&2
    echo "!! Fix the migration issue and restart the container." >&2
    exit 1
fi

# Download caches for the pretrained weights (set in the Dockerfile, usually on a volume).
# A freshly created volume can belong to root, while the task workers that download run as
# www-data; ultralytics also needs the directory to exist before it trusts YOLO_CONFIG_DIR
# and otherwise falls back to /tmp.
for cache_dir in "${HF_HOME:-}" "${TORCH_HOME:-}" "${YOLO_CONFIG_DIR:-}" "${MPLCONFIGDIR:-}"; do
    [[ -n "$cache_dir" ]] || continue
    mkdir -p "$cache_dir"
    # only when it is not already www-data's: a populated cache holds thousands of files
    # (Chandra alone is several GB) and a recursive chown of it on every start is wasteful
    if [[ "$(stat -c %U "$cache_dir" 2>/dev/null)" != "www-data" ]]; then
        fix_perms chown -R www-data:www-data "$cache_dir"
    fi
done

# Default models per notation style. Unset, they are used where they ship (inside the image)
# and anything the admin sets there is lost on the next start. With OMMR4ALL_DEFAULT_MODELS_ROOT
# pointing at a volume, the shipped models are copied there once -- only the ones missing, so a
# default set through the admin UI is never overwritten.
if [[ -n "${OMMR4ALL_DEFAULT_MODELS_ROOT:-}" ]]; then
    echo "==> Default models: $OMMR4ALL_DEFAULT_MODELS_ROOT"
    mkdir -p "$OMMR4ALL_DEFAULT_MODELS_ROOT"
    if ! "$PYTHON" "$MANAGE" seed_default_models; then
        echo "!! Could not provide the default models. Aborting startup." >&2
        exit 1
    fi
    # same reason as for the storage tree below: the copies are made by root here, the
    # predictions that write usage.json next to a model run as www-data
    fix_perms chmod -R o+rwX "$OMMR4ALL_DEFAULT_MODELS_ROOT"
fi

fix_perms chmod 666 "$DB"
# In WAL mode the -wal/-shm side files need the same access as the database itself.
# migrate above ran as root, so without this the www-data workers cannot map them and
# every request fails with SQLite's generic "disk I/O error".
for side_file in "$DB-wal" "$DB-shm"; do
    if [[ -f "$side_file" ]]; then
        fix_perms chmod 666 "$side_file"
    fi
done
# SQLite needs write access to the *directory* too (-journal / -wal side files)
fix_perms chmod o+w "$STORAGE" "$(dirname "$DB")"

# Apache runs as www-data, but the storage tree is usually owned by whoever
# created the books on the host (often root). Grant "other" read+write across the
# tree so the workers can read book_meta.json and write page data back. 'X' adds
# +x to directories only, never to regular files. Cheap (metadata only) and
# self-healing after books are added from outside the container.
# Set FIX_STORAGE_PERMISSIONS=0 in .env to skip, e.g. for slow network storage.
if [[ "${FIX_STORAGE_PERMISSIONS:-1}" != "0" && "$IS_ROOT" == "1" ]]; then
    echo "==> Making storage accessible to the Apache workers (www-data)..."
    chmod -R o+rwX "$STORAGE" \
        || echo "!! Could not fix all storage permissions; some books may be unreadable" >&2
fi

# Auto-create superuser when DJANGO_SUPERUSER_USERNAME is set and no superuser exists yet.
if [[ -n "${DJANGO_SUPERUSER_USERNAME:-}" ]]; then
    SUPERUSER_EXISTS=$("$PYTHON" "$MANAGE" shell -c \
        "from django.contrib.auth import get_user_model; \
         U = get_user_model(); \
         print(U.objects.filter(is_superuser=True).exists())" 2>/dev/null | tail -1)
    if [[ "$SUPERUSER_EXISTS" == "False" ]]; then
        echo "==> Creating superuser '${DJANGO_SUPERUSER_USERNAME}'..."
        "$PYTHON" "$MANAGE" createsuperuser --noinput
    else
        echo "==> Superuser already exists, skipping."
    fi
fi

exec "$@"
