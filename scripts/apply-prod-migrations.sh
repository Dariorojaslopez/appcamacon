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

if ! docker exec postgres_db psql -U admin -d appdb -v ON_ERROR_STOP=1 -c 'SELECT 1' >/dev/null; then
  echo "Falló la comprobación de autenticación de PostgreSQL (rol admin, base appdb)." >&2
  exit 1
fi

# Usa DATABASE_URL del servicio, inyectada por env_file, sin imprimirla.
if ! docker-compose run --rm --no-deps -T app node -e 'try{if(!process.env.DATABASE_URL){console.error("DATABASE_URL no esta disponible en el contenedor.");process.exit(1);}const {PrismaClient}=require("@prisma/client");const p=new PrismaClient({log:[],errorFormat:"minimal"});p.$queryRawUnsafe("SELECT 1").then(function(){return p.$disconnect();}).catch(function(){console.error("No se pudo autenticar contra PostgreSQL con la configuracion de la aplicacion.");process.exit(1);});}catch(e){console.error("No se pudo autenticar contra PostgreSQL con la configuracion de la aplicacion.");process.exit(1);}'; then
  echo "La aplicación no pudo autenticarse en PostgreSQL. No se aplican migraciones." >&2
  exit 1
fi

LOG="$(mktemp)"
trap 'rm -f "$LOG"' EXIT

set +e
docker-compose run --rm --no-deps app npx prisma migrate deploy 2>&1 | tee "$LOG"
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
