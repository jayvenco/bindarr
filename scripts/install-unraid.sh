#!/usr/bin/env bash
# Install or update Bindarr on Unraid (manageable from the Docker tab afterwards).
#
# Pulls the image from GHCR, creates the container with Unraid labels (icon, WebUI button) and
# writes a user template so "Edit" in the Docker tab works. Running it again = update; your data
# in <appdata>/data, your ports and the settings listed in OPTIONAL_VARS are kept.
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/jayvenco/bindarr/main/scripts/install-unraid.sh)
#   HOST_PORT=5448 HTTPS_HOST_PORT=3443 bash install-unraid.sh      # no questions
set -euo pipefail

NAME="${CONTAINER_NAME:-bindarr}"
IMAGE="${IMAGE:-ghcr.io/jayvenco/bindarr}"
TAG="${IMAGE_TAG:-latest}"
APPDATA="${APPDATA:-/mnt/user/appdata/${NAME}}"
RAW="${RAW_URL:-https://raw.githubusercontent.com/jayvenco/bindarr/main/unraid}"
TEMPLATE_DIR="${TEMPLATE_DIR:-/boot/config/plugins/dockerMan/templates-user}"
# App settings. Values already set on the existing container are kept on update; a value passed
# here wins.
OPTIONAL_VARS="PUID PGID TZ PUBLIC_BASE_URL TRUST_PROXY ALLOW_REGISTRATION SSL_CERT_PATH SSL_KEY_PATH SETUP_CODE DEFAULT_ADMIN_PASSWORD NOTIFY_ALLOW_PRIVATE"

log() { printf '==> %s\n' "$*"; }
command -v docker >/dev/null 2>&1 || { echo "Docker not found. Run this script on the Unraid server." >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "Docker is not running. Turn it on under Settings -> Docker." >&2; exit 1; }

EXISTS=0
docker inspect "${NAME}" >/dev/null 2>&1 && EXISTS=1

# 1. Ports: an existing container's ports are the defaults, so an update does not move the app.
# The question is skipped when the variable is set or when not run in a terminal.
current_port() {
  [ "${EXISTS}" = "1" ] || return 0
  docker inspect -f "{{range (index .HostConfig.PortBindings \"$1/tcp\")}}{{println .HostPort}}{{end}}" "${NAME}" 2>/dev/null | head -n 1
}
ask_port() { # variable, question, container port, default
  local value="${!1:-}" default answer=""
  if [ -z "${value}" ]; then
    default="$(current_port "$3")"
    default="${default:-$4}"
    if [ -t 0 ]; then read -r -p "$2 [${default}] " answer || true; fi
    value="${answer:-${default}}"
  fi
  case "${value}" in *[!0-9]*) echo "Invalid port: ${value}" >&2; exit 1 ;; esac
  printf -v "$1" '%s' "${value}"
}
ask_port HOST_PORT "Which port should the WebUI use on Unraid?" 3001 5448
ask_port HTTPS_HOST_PORT "Which port for HTTPS (needed to scan cards with a phone)?" 3443 3443

# 2. Settings
if [ "${EXISTS}" = "1" ]; then
  OLD_ENV="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${NAME}")"
  for v in ${OPTIONAL_VARS}; do
    if [ -z "${!v:-}" ]; then
      old="$(printf '%s\n' "${OLD_ENV}" | sed -n "s/^${v}=//p" | head -n 1)"
      if [ -n "${old}" ]; then printf -v "${v}" '%s' "${old}"; log "Kept existing setting ${v}"; fi
    fi
  done
fi
PUID="${PUID:-99}"
PGID="${PGID:-100}"
TZ="${TZ:-Europe/Amsterdam}"
ENV_ARGS=()
for v in ${OPTIONAL_VARS}; do
  if [ -n "${!v:-}" ]; then ENV_ARGS+=(-e "${v}=${!v}"); fi
done

# 3. Image (the login is only needed while the package is private)
if [ -n "${GHCR_USER:-}" ] && [ -n "${GHCR_TOKEN:-}" ]; then
  log "Logging in to ghcr.io as ${GHCR_USER}"
  printf '%s' "${GHCR_TOKEN}" | docker login ghcr.io -u "${GHCR_USER}" --password-stdin
fi
if [ "${SKIP_PULL:-0}" = "1" ]; then
  log "Skipping pull (SKIP_PULL=1), using local image ${IMAGE}:${TAG}"
else
  log "Pulling image: ${IMAGE}:${TAG}"
  docker pull "${IMAGE}:${TAG}" || {
    echo "Pull failed. If the package is private, make it public on GitHub (Packages -> bindarr ->" >&2
    echo "Package settings -> Change visibility) or pass GHCR_USER and GHCR_TOKEN." >&2
    exit 1
  }
fi

# 4. Appdata folder (Unraid default owner nobody:users = 99:100)
log "Creating folder ${APPDATA}/data"
mkdir -p "${APPDATA}/data"
chown "${PUID}:${PGID}" "${APPDATA}" "${APPDATA}/data" 2>/dev/null || true

# 5. Container. The old one is only set aside until the new one runs, so a port that is taken
# does not leave you without Bindarr.
OLD="${NAME}-old"
if [ "${EXISTS}" = "1" ]; then
  log "Replacing existing container '${NAME}' (data is kept)"
  docker rm -f "${OLD}" >/dev/null 2>&1 || true
  docker stop -t 30 "${NAME}" >/dev/null
  docker rename "${NAME}" "${OLD}"
fi
log "Starting container '${NAME}' on ports ${HOST_PORT} and ${HTTPS_HOST_PORT}"
if ! docker run -d \
  --name "${NAME}" \
  --restart unless-stopped \
  -p "${HOST_PORT}:3001" \
  -p "${HTTPS_HOST_PORT}:3443" \
  -v "${APPDATA}/data:/app/database" \
  "${ENV_ARGS[@]}" \
  --label "net.unraid.docker.managed=dockerman" \
  --label "net.unraid.docker.webui=http://[IP]:[PORT:3001]/" \
  --label "net.unraid.docker.icon=${RAW}/icon.png" \
  "${IMAGE}:${TAG}" >/dev/null; then
  docker rm -f "${NAME}" >/dev/null 2>&1 || true
  if [ "${EXISTS}" = "1" ]; then
    docker rename "${OLD}" "${NAME}"
    docker start "${NAME}" >/dev/null
    echo "The new container did not start; the old one is running again." >&2
  fi
  echo "If a port is already in use, run the script again with other ports." >&2
  exit 1
fi
if [ "${EXISTS}" = "1" ]; then docker rm "${OLD}" >/dev/null; fi

# 6. User template, so Edit in the Docker tab shows the right values
if [ -d "${TEMPLATE_DIR}" ]; then
  log "Saving template to ${TEMPLATE_DIR}/my-${NAME}.xml"
  TMP="$(mktemp)"
  if curl -fsSL "${RAW}/bindarr.xml" -o "${TMP}"; then
    esc() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/[\\&|]/\\&/g'; }
    # Via a placeholder, so a value that starts with a digit cannot merge with \1.
    setcfg() {
      sed -i -E "s|(Target=\"$1\"[^>]*>)[^<]*(</Config>)|\1@@VALUE@@\2|" "${TMP}"
      sed -i "s|@@VALUE@@|$(esc "$2")|" "${TMP}"
    }
    sed -i -E "s|<Name>[^<]*</Name>|<Name>$(esc "${NAME}")</Name>|; s|<Repository>[^<]*</Repository>|<Repository>$(esc "${IMAGE}:${TAG}")</Repository>|" "${TMP}"
    setcfg "3001" "${HOST_PORT}"
    setcfg "3443" "${HTTPS_HOST_PORT}"
    setcfg "/app/database" "${APPDATA}/data"
    for v in ${OPTIONAL_VARS}; do
      if [ -n "${!v:-}" ]; then setcfg "${v}" "${!v}"; fi
    done
    install -m 600 "${TMP}" "${TEMPLATE_DIR}/my-${NAME}.xml"
  else
    echo "Warning: could not download the template; skipping (the container still works)." >&2
  fi
  rm -f "${TMP}"
else
  log "No dockerMan folder found (not Unraid?); template skipped"
fi

# 7. Wait for the health check
log "Waiting for Bindarr to become healthy..."
STATUS="starting"
for _ in $(seq 1 60); do
  STATUS="$(docker inspect -f '{{.State.Health.Status}}' "${NAME}" 2>/dev/null || echo missing)"
  case "${STATUS}" in healthy|unhealthy|missing) break ;; esac
  sleep 2
done
if [ "${STATUS}" != "healthy" ]; then
  echo "Bindarr is not healthy (status: ${STATUS}). Last log lines:" >&2
  docker logs --tail 30 "${NAME}" >&2 || true
  exit 1
fi

IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
IP="${IP:-<unraid-ip>}"
CODE="$(docker logs "${NAME}" 2>&1 | sed -n 's/^.*Setup code: *//p' | tail -n 1)"
log "Done! Open http://${IP}:${HOST_PORT}/"
if [ -n "${CODE}" ]; then echo "    Setup code for the admin account: ${CODE}"; fi
echo "    On your phone, use https://${IP}:${HTTPS_HOST_PORT}/ and accept the certificate warning once."
echo "    To scan cards, download the scanner and your games under Admin -> Scan catalogs."
