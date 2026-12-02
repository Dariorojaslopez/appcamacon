#!/usr/bin/env bash
# Despliegue del aplicativo Next.js.
# Construye una sola imagen, no detiene PostgreSQL y recrea solo el servicio app.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ENV_FILE="$ROOT/.env"
APP_CONTAINER="next_monolith"
POSTGRES_CONTAINER="postgres_db"
ROLLBACK_TAG="camacon-app:rollback"

require_env_key() {
  local key="$1"
  if grep -Eq "^[[:space:]]*${key}=[^[:space:]#\"'][^[:space:]]*" "$ENV_FILE" \
    || grep -Eq "^[[:space:]]*${key}=\"[^\"]+\"" "$ENV_FILE" \
    || grep -Eq "^[[:space:]]*${key}='[^']+'" "$ENV_FILE"; then
    return 0
  fi
  echo "Falta ${key} en .env o está vacía. No se imprime el valor." >&2
  exit 1
}

if [ ! -f "$ENV_FILE" ]; then
  echo "No existe .env. Hace falta en tiempo de ejecución (env_file). El build no copia secretos a la imagen." >&2
  exit 1
fi

require_env_key DATABASE_URL
require_env_key JWT_ACCESS_SECRET
require_env_key JWT_REFRESH_SECRET
echo "Variables de runtime presentes (valores no mostrados): DATABASE_URL, JWT_ACCESS_SECRET, JWT_REFRESH_SECRET."

if ! docker inspect "$POSTGRES_CONTAINER" >/dev/null 2>&1; then
  echo "No existe el contenedor ${POSTGRES_CONTAINER}. No se crea ni se inicia PostgreSQL." >&2
  exit 1
fi

if [ "$(docker inspect -f '{{.State.Running}}' "$POSTGRES_CONTAINER")" != "true" ]; then
  echo "PostgreSQL no está en ejecución. El despliegue no lo inicia ni lo reinicia." >&2
  exit 1
fi

if ! docker exec "$POSTGRES_CONTAINER" pg_isready -U admin -d appdb >/dev/null 2>&1; then
  echo "PostgreSQL no acepta conexiones." >&2
  exit 1
fi

if ! docker exec "$POSTGRES_CONTAINER" psql -U admin -d appdb -v ON_ERROR_STOP=1 -c 'SELECT 1' >/dev/null; then
  echo "Falló la comprobación de autenticación de PostgreSQL." >&2
  exit 1
fi

APP_IMAGE_REF=""
PREV_ROLLBACK_ID=""
if docker inspect "$APP_CONTAINER" >/dev/null 2>&1; then
  APP_IMAGE_REF="$(docker inspect -f '{{.Config.Image}}' "$APP_CONTAINER")"
  PREV_ROLLBACK_ID="$(docker image inspect -f '{{.Id}}' "$ROLLBACK_TAG" 2>/dev/null || true)"
  docker tag "$(docker inspect -f '{{.Image}}' "$APP_CONTAINER")" "$ROLLBACK_TAG"
  echo "Imagen en ejecución conservada como ${ROLLBACK_TAG}."
else
  echo "No hay contenedor ${APP_CONTAINER}; no hay imagen previa para rollback."
fi

echo "Construyendo la imagen una sola vez."
docker-compose build app

echo "Aplicando migraciones sin reconstruir y sin tocar el ciclo de vida de PostgreSQL."
SKIP_BUILD=1 bash "$ROOT/scripts/apply-prod-migrations.sh"

echo "Recreando únicamente el servicio Next.js."
docker-compose up -d --no-deps --no-build --force-recreate app

if [ "$(docker inspect -f '{{.State.Running}}' "$POSTGRES_CONTAINER")" != "true" ]; then
  echo "PostgreSQL no sigue en ejecución tras recrear la aplicación." >&2
  exit 1
fi

rollback_hint() {
  echo "Rollback:" >&2
  if [ -n "$APP_IMAGE_REF" ]; then
    echo "  docker tag ${ROLLBACK_TAG} ${APP_IMAGE_REF}" >&2
    echo "  docker-compose up -d --no-deps --no-build --force-recreate app" >&2
  else
    echo "  No había imagen previa etiquetada. Revise camacon-app:rollback antes de recrear el servicio app." >&2
  fi
}

http_code() {
  curl -sS -o "$2" -w '%{http_code}' --max-time 10 "$1" || true
}

echo "Validando HTTP."
ready=0
home_code=""
for _ in $(seq 1 30); do
  home_code="$(http_code "http://127.0.0.1:3000/" /tmp/camacon-home.html)"
  if [ "$home_code" = "200" ]; then
    ready=1
    break
  fi
  sleep 2
done

if [ "$ready" != "1" ]; then
  echo "La aplicación no respondió HTTP 200 en /. Último código: ${home_code:-sin respuesta}." >&2
  rollback_hint
  exit 1
fi

if ! grep -q 'theme-color' /tmp/camacon-home.html || ! grep -q '#111485' /tmp/camacon-home.html; then
  echo "El HTML no incluye theme-color #111485." >&2
  rollback_hint
  exit 1
fi

if ! grep -q 'viewport-fit=cover' /tmp/camacon-home.html; then
  echo "El HTML no conserva viewport-fit=cover." >&2
  rollback_hint
  exit 1
fi

manifest_code="$(http_code "http://127.0.0.1:3000/manifest.json" /tmp/camacon-manifest.json)"
if [ "$manifest_code" != "200" ] || ! grep -q '#111485' /tmp/camacon-manifest.json; then
  echo "manifest.json no está disponible o no conserva theme_color #111485." >&2
  rollback_hint
  exit 1
fi

for asset in /sw.js /offline.html; do
  asset_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:3000${asset}" || true)"
  if [ "$asset_code" != "200" ]; then
    echo "${asset} respondió ${asset_code:-sin respuesta}." >&2
    rollback_hint
    exit 1
  fi
done

login_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 -X POST http://127.0.0.1:3000/api/auth/login -H 'Content-Type: application/json' -d '{}' || true)"
if [ "$login_code" != "400" ]; then
  echo "POST /api/auth/login con cuerpo vacío respondió ${login_code:-sin respuesta}; se esperaba 400." >&2
  rollback_hint
  exit 1
fi

me_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:3000/api/auth/me || true)"
if [ "$me_code" != "401" ]; then
  echo "GET /api/auth/me sin sesión respondió ${me_code:-sin respuesta}; se esperaba 401." >&2
  rollback_hint
  exit 1
fi

rm -f /tmp/camacon-home.html /tmp/camacon-manifest.json
echo "Validaciones HTTP correctas."

echo "Limpiando imágenes obsoletas de CAMACON."
current_id="$(docker inspect -f '{{.Image}}' "$APP_CONTAINER")"
rollback_id="$(docker image inspect -f '{{.Id}}' "$ROLLBACK_TAG" 2>/dev/null || true)"

norm_id() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/^sha256://'
}

ids_equal() {
  [ -n "${1:-}" ] && [ -n "${2:-}" ] && [ "$(norm_id "$1")" = "$(norm_id "$2")" ]
}

image_in_use() {
  [ -n "$(docker ps -aq --filter "ancestor=$1")" ]
}

while read -r repo id tag; do
  [ -n "$repo" ] || continue
  case "$repo" in
    appcamacon_app|appcamacon-app|camacon-app) ;;
    *) continue ;;
  esac
  if [ "$tag" = "rollback" ] || ids_equal "$id" "$current_id" || ids_equal "$id" "$rollback_id"; then
    continue
  fi
  if image_in_use "$id"; then
    echo "Se conserva ${repo}:${tag} porque un contenedor la está usando."
    continue
  fi
  echo "Eliminando imagen obsoleta de CAMACON ${repo}:${tag}."
  docker rmi "${repo}:${tag}" || echo "No se eliminó ${repo}:${tag}."
done < <(docker images --no-trunc --format '{{.Repository}} {{.ID}} {{.Tag}}')

if [ -n "$PREV_ROLLBACK_ID" ] && ! ids_equal "$PREV_ROLLBACK_ID" "$current_id" && ! ids_equal "$PREV_ROLLBACK_ID" "$rollback_id"; then
  if image_in_use "$PREV_ROLLBACK_ID"; then
    echo "La imagen de rollback anterior sigue en uso; no se elimina."
  else
    echo "Eliminando la imagen de rollback anterior de CAMACON."
    docker rmi "$PREV_ROLLBACK_ID" || echo "No se eliminó la imagen de rollback anterior."
  fi
fi

while read -r id; do
  [ -n "$id" ] || continue
  if ids_equal "$id" "$current_id" || ids_equal "$id" "$rollback_id"; then
    continue
  fi
  cmd="$(docker image inspect -f '{{join .Config.Cmd " "}}' "$id" 2>/dev/null || true)"
  workdir="$(docker image inspect -f '{{.Config.WorkingDir}}' "$id" 2>/dev/null || true)"
  case "$cmd" in
    *scripts/docker-start.sh*) ;;
    *) continue ;;
  esac
  if [ "$workdir" != "/app" ]; then
    continue
  fi
  if image_in_use "$id"; then
    continue
  fi
  echo "Eliminando imagen intermedia de CAMACON ${id}."
  docker rmi "$id" || echo "No se eliminó ${id}."
done < <(docker images --no-trunc -q --filter dangling=true)

echo "Despliegue del aplicativo completado. PostgreSQL no fue reiniciado."
if [ -n "$APP_IMAGE_REF" ]; then
  echo "Rollback disponible: docker tag ${ROLLBACK_TAG} ${APP_IMAGE_REF} && docker-compose up -d --no-deps --no-build --force-recreate app"
fi
