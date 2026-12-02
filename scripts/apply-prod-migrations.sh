#!/usr/bin/env bash
# Aplica migraciones pendientes contra la base configurada para el servicio app.
# No crea, no inicia, no reinicia y no detiene PostgreSQL.
# SKIP_BUILD=1 omite la construcción: el despliegue construye la imagen una sola vez.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [ "${SKIP_BUILD:-0}" != "1" ]; then
  docker-compose build app
fi

if ! docker inspect postgres_db >/dev/null 2>&1; then
  echo "No existe el contenedor postgres_db. Este script no crea ni inicia PostgreSQL." >&2
  exit 1
fi

if [ "$(docker inspect -f '{{.State.Running}}' postgres_db)" != "true" ]; then
  echo "PostgreSQL no está en ejecución. Este script no lo inicia ni lo reinicia." >&2
  exit 1
fi

for i in $(seq 1 40); do
  if docker exec postgres_db pg_isready -U admin -d appdb >/dev/null 2>&1; then
    break
  fi
  if [ "$i" -eq 40 ]; then
    echo "Postgres no respondió a tiempo (pg_isready)." >&2
    exit 1
  fi
  sleep 1
done

# pg_isready solo indica que el proceso escucha. La contraseña se comprueba por TCP.
echo "Comprobando la contraseña efectiva de DATABASE_URL por TCP."
bash "$ROOT/scripts/check-db-tcp.sh"

LOG="$(mktemp)"
trap 'rm -f "$LOG"' EXIT

redact_stream() {
  sed -E \
    -e 's#postgres(ql)?://[^[:space:]'\''"]+#postgresql://[redacted]#Ig' \
    -e 's#(PGPASSWORD=)[^[:space:]]+#\1[redacted]#g' \
    -e 's#([Pp]assword=)[^[:space:]&]+#\1[redacted]#g'
}

set +e
docker-compose run --rm --no-deps app npx prisma migrate deploy 2>&1 | redact_stream | tee "$LOG"
EC="${PIPESTATUS[0]}"
set -e

if [ "$EC" -eq 0 ]; then
  exit 0
fi

if grep -q 'P3005' "$LOG"; then
  echo ""
  echo "==> Prisma P3005: la base ya tiene tablas pero no hay historial en _prisma_migrations."
  echo "    Se marcan como aplicadas las cuatro primeras migraciones (esquema previo al presupuesto)"
  echo "    y luego migrate deploy aplica solo la migración de capítulos/subcapítulos si falta."
  echo "    Si falla por columnas/tablas duplicadas, en el servidor ejecute UNA VEZ:"
  echo "      BASELINE=all bash scripts/baseline-prod-migrations.sh"
  echo ""
  BASELINE_MODE=partial bash "$ROOT/scripts/baseline-prod-migrations.sh"
  exit $?
fi

echo "migrate deploy falló (código $EC). Revise el log arriba." >&2
exit "$EC"
