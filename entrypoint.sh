#!/bin/sh
# Runs as root (the image's default), fixes ownership of the persisted volume,
# then drops to an unprivileged user (`node`, or PUID:PGID). A named volume created by an older
# root-running image is root-owned; without this, the non-root process hits
# EACCES writing the database or a scan catalog (see issue #17).
set -e

# Started as some other user already (`docker run --user`, `user:` in compose,
# Kubernetes' runAsNonRoot), there is nothing to drop and no permission to chown
# or switch users: run the server as that user. The volume must then be writable
# by it, which is the operator's side of choosing a user.
if [ "$(id -u)" != "0" ]; then
  exec "$@"
fi

# Only the volume root. Subdirectories (models/, ssl/) are created by the server
# at startup, as the node user, precisely so they cannot be born root-owned inside
# a volume this script has already handed over — which is what made them
# permanently unwritable.
mkdir -p /app/database

# The user the server runs as. Unset, that is `node` (1000:1000). Unraid keeps
# appdata as nobody:users, so its template sets PUID=99 and PGID=100.
APP_UID="${PUID:-$(id -u node)}"
APP_GID="${PGID:-$(id -g node)}"
for id in "$APP_UID" "$APP_GID"; do
  case "$id" in
    ''|*[!0-9]*) echo "entrypoint: PUID and PGID must be numbers, got '$id'" >&2; exit 1 ;;
  esac
done

# Everything not owned by that user, not just the top directory. The guard used to be
# `stat /app/database != node`, which is true of a volume that has ALREADY been
# handed over once — so a root-owned subdirectory inside it (the mkdir above on
# an upgrade that first introduced it, or files copied into the volume from the
# host) was never fixed, and stayed unwritable forever. That is EACCES writing a
# catalog into /app/database/models with a database directory that looks perfectly
# fine.
#
# find touches only what is actually wrong, so a correct volume costs one stat
# walk and no writes at all.
if [ -n "$(find /app/database \( ! -user "$APP_UID" -o ! -group "$APP_GID" \) -print -quit)" ]; then
  echo "entrypoint: taking ownership of /app/database for $APP_UID:$APP_GID..."
  find /app/database \( ! -user "$APP_UID" -o ! -group "$APP_GID" \) -exec chown -h "$APP_UID:$APP_GID" {} +
fi

# exec, and gosu execs in turn, so node replaces this shell as PID 1 and is the
# process `docker stop` signals. A shell left in between would swallow SIGTERM
# and the server's graceful shutdown (utils/shutdown.js) would never run.
exec gosu "$APP_UID:$APP_GID" "$@"
