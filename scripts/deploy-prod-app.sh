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

env_has_key() {
  local key="$1"
  awk -v key="$key" '
    function unquote(v) {
      gsub(/^[ \t]+|[ \t]+$/, "", v)
      n = length(v)
      if (n >= 2) {
        c1 = substr(v, 1, 1)
        c2 = substr(v, n, 1)
        if ((c1 == "\"" && c2 == "\"") || (c1 == sprintf("%c", 39) && c2 == sprintf("%c", 39))) {
          return substr(v, 2, n - 2)
        }
      }
      return v
    }
    BEGIN { ok = 0 }
    {
      sub(/\r$/, "")
      sub(/^\357\273\277/, "")
      if ($0 ~ /^[ \t]*#/) next
      re = "^[ \t]*(export[ \t]+)?" key "[ \t]*="
      if (match($0, re)) {
        val = unquote(substr($0, RSTART + RLENGTH))
        if (length(val) > 0) ok = 1
      }
    }
    END { exit ok ? 0 : 1 }
  ' "$ENV_FILE"
}

require_env_key() {
  local key="$1"
  if env_has_key "$key"; then
    return 0
  fi
  echo "Falta ${key} en .env o está vacía. No se imprime el valor." >&2
  exit 1
}

if [ ! -f "$ENV_FILE" ]; then
  echo "No existe .env. Hace falta en tiempo de ejecución (env_file). El build no copia secretos a la imagen." >&2
  exit 1
fi

if env_has_key DATABASE_URL; then
  echo "DATABASE_URL está en .env. No se imprime el valor."
elif docker inspect "$APP_CONTAINER" >/dev/null 2>&1; then
  # El .env de producción no declara DATABASE_URL. Compose usaría la clave por
  # defecto del archivo y la comprobación TCP abortaría el despliegue.
  # Se reutiliza la URL ya inyectada en el contenedor vivo, sin imprimirla.
  live_url="$(docker exec "$APP_CONTAINER" printenv DATABASE_URL 2>/dev/null || true)"
  live_url="${live_url//$'\r'/}"
  if [ -z "$live_url" ]; then
    echo "DATABASE_URL no está en .env ni en el contenedor en ejecución. No se recrea la aplicación." >&2
    exit 1
  fi
  export DATABASE_URL="$live_url"
  unset live_url
  echo "DATABASE_URL se tomó del contenedor en ejecución. No se imprime el valor."
else
  echo "DATABASE_URL no está en .env y no hay contenedor en ejecución del que tomarla." >&2
  exit 1
fi
require_env_key JWT_ACCESS_SECRET
require_env_key JWT_REFRESH_SECRET
echo "Secretos JWT presentes (valores no mostrados)."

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

echo "Comprobando la contraseña efectiva de DATABASE_URL por TCP."
bash "$ROOT/scripts/check-db-tcp.sh"

CLEANUP_ALLOWED=0
on_exit() {
  local ec=$?
  if [ "$ec" -ne 0 ] && [ "$CLEANUP_ALLOWED" != "1" ]; then
    echo "El despliegue no terminó correctamente. Se conserva ${ROLLBACK_TAG} y no se ejecuta limpieza de imágenes." >&2
  fi
}
trap on_exit EXIT

norm_id() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/^sha256://'
}

ids_equal() {
  [ -n "${1:-}" ] && [ -n "${2:-}" ] && [ "$(norm_id "$1")" = "$(norm_id "$2")" ]
}

perform_rollback() {
  echo "Restaurando únicamente el servicio Next.js con la imagen anterior." >&2
  if [ -z "$APP_IMAGE_REF" ] || ! docker image inspect "$ROLLBACK_TAG" >/dev/null 2>&1; then
    echo "No hay imagen ${ROLLBACK_TAG} para restaurar el aplicativo." >&2
    return 1
  fi
  if ! docker tag "$ROLLBACK_TAG" "$APP_IMAGE_REF"; then
    echo "No se pudo volver a etiquetar ${ROLLBACK_TAG} como ${APP_IMAGE_REF}." >&2
    return 1
  fi
  if ! docker-compose up -d --no-deps --no-build --force-recreate app; then
    echo "No se pudo recrear el servicio app con la imagen anterior." >&2
    return 1
  fi
  if [ "$(docker inspect -f '{{.State.Running}}' "$POSTGRES_CONTAINER" 2>/dev/null || true)" != "true" ]; then
    echo "PostgreSQL no sigue en ejecución tras el rollback." >&2
    return 1
  fi
  local restored expected
  restored="$(docker inspect -f '{{.Image}}' "$APP_CONTAINER" 2>/dev/null || true)"
  expected="$(docker image inspect -f '{{.Id}}' "$ROLLBACK_TAG" 2>/dev/null || true)"
  if ! ids_equal "$restored" "$expected"; then
    echo "El contenedor restaurado no quedó con la imagen de rollback." >&2
    return 1
  fi
  echo "Rollback aplicado solo al servicio app. ${ROLLBACK_TAG} se conserva. PostgreSQL no se reinició." >&2
  return 0
}

fail_http() {
  echo "$1" >&2
  if ! perform_rollback; then
    echo "El rollback automático no pudo completarse. La etiqueta ${ROLLBACK_TAG} sigue disponible y no se eliminan imágenes." >&2
  fi
  exit 1
}

http_code() {
  curl -sS --connect-timeout 5 --max-time 15 -w '%{http_code}' "$@" || true
}

wait_code() {
  local expect="$1"
  local tries="$2"
  shift 2
  local code="" i
  for i in $(seq 1 "$tries"); do
    code="$(http_code "$@")"
    if [ "$code" = "$expect" ]; then
      printf '%s' "$code"
      return 0
    fi
    sleep 5
  done
  printf '%s' "$code"
  return 1
}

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
if ! docker-compose up -d --no-deps --no-build --force-recreate app; then
  echo "No se pudo iniciar el aplicativo nuevo." >&2
  if ! perform_rollback; then
    echo "El rollback automático no pudo completarse. La etiqueta ${ROLLBACK_TAG} sigue disponible." >&2
  fi
  exit 1
fi

if [ "$(docker inspect -f '{{.State.Running}}' "$POSTGRES_CONTAINER")" != "true" ]; then
  echo "PostgreSQL no sigue en ejecución tras recrear la aplicación." >&2
  perform_rollback || echo "El rollback automático no pudo completarse. La etiqueta ${ROLLBACK_TAG} sigue disponible." >&2
  exit 1
fi

echo "Validando HTTP (reintentos durante unos 3 minutos si el puerto aún no responde; cada petición espera como máximo 15 segundos)."
home_code="$(wait_code 200 36 -o /tmp/camacon-home.html "http://127.0.0.1:3000/")" || true
if [ "$home_code" != "200" ]; then
  fail_http "La aplicación no respondió HTTP 200 en /. Último código: ${home_code:-sin respuesta}."
fi

if ! grep -q 'theme-color' /tmp/camacon-home.html || ! grep -q '#111485' /tmp/camacon-home.html; then
  fail_http "El HTML no incluye theme-color #111485."
fi

if ! grep -q 'viewport-fit=cover' /tmp/camacon-home.html; then
  fail_http "El HTML no conserva viewport-fit=cover."
fi

manifest_code="$(wait_code 200 6 -o /tmp/camacon-manifest.json "http://127.0.0.1:3000/manifest.json")" || true
if [ "$manifest_code" != "200" ] || ! grep -q '#111485' /tmp/camacon-manifest.json; then
  fail_http "manifest.json no está disponible o no conserva theme_color #111485."
fi

for asset in /sw.js /offline.html; do
  asset_code="$(wait_code 200 6 -o /dev/null "http://127.0.0.1:3000${asset}")" || true
  if [ "$asset_code" != "200" ]; then
    fail_http "${asset} respondió ${asset_code:-sin respuesta}."
  fi
done

login_code="$(wait_code 400 6 -o /dev/null -X POST "http://127.0.0.1:3000/api/auth/login" -H "Content-Type: application/json" -d "{}")" || true
if [ "$login_code" != "400" ]; then
  fail_http "POST /api/auth/login con cuerpo vacío respondió ${login_code:-sin respuesta}; se esperaba 400."
fi

me_code="$(wait_code 401 6 -o /dev/null "http://127.0.0.1:3000/api/auth/me")" || true
if [ "$me_code" != "401" ]; then
  fail_http "GET /api/auth/me sin sesión respondió ${me_code:-sin respuesta}; se esperaba 401."
fi

rm -f /tmp/camacon-home.html /tmp/camacon-manifest.json
echo "Validaciones HTTP correctas."
CLEANUP_ALLOWED=1

echo "Limpiando imágenes obsoletas de CAMACON."
if [ "$CLEANUP_ALLOWED" != "1" ]; then
  echo "Limpieza bloqueada: el aplicativo nuevo no quedó validado." >&2
  exit 1
fi
current_id="$(docker inspect -f '{{.Image}}' "$APP_CONTAINER")"
rollback_id="$(docker image inspect -f '{{.Id}}' "$ROLLBACK_TAG" 2>/dev/null || true)"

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
