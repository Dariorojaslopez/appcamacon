#!/usr/bin/env bash
# Comprueba la contraseña efectiva de DATABASE_URL por TCP.
# No imprime la URL, el usuario ni la contraseña.
# pg_isready y el socket local no sirven como autenticación.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

JS_FILE="$(mktemp)"
cat > "$JS_FILE" <<'JS'
const fs = require('fs');
function say(msg) { fs.writeSync(1, msg + '\n'); }
function fail(msg) { say(msg); process.exit(1); }
const raw = process.env.DATABASE_URL;
if (!raw || !String(raw).trim()) fail('DATABASE_URL no esta disponible en el contenedor.');
let parsed;
try {
  parsed = new URL(String(raw).trim().replace(/^postgres(ql)?:/i, 'http:'));
} catch (e) {
  fail('DATABASE_URL no tiene formato de URL TCP.');
}
const socketHost = parsed.searchParams.get('host') || '';
if (!parsed.hostname || socketHost.startsWith('/') || String(parsed.hostname).includes('/')) {
  fail('DATABASE_URL no usa un host TCP.');
}
const port = parsed.port || '5432';
if (!/^\d+$/.test(port)) fail('DATABASE_URL no tiene un puerto TCP valido.');
if (!parsed.username) fail('DATABASE_URL no incluye usuario.');
if (!parsed.password) fail('DATABASE_URL no incluye contrasena.');
if (process.env.CAMACON_DB_CHECK_PARSE_ONLY === '1') {
  say('DATABASE_URL usa host TCP, puerto y contrasena.');
  process.exit(0);
}
const { PrismaClient } = require('@prisma/client');
const prisma = new PrismaClient({ log: [], errorFormat: 'minimal' });
prisma.$queryRawUnsafe('SELECT 1').then(function () {
  return prisma.$disconnect();
}).then(function () {
  say('PostgreSQL acepto la contrasena de DATABASE_URL por TCP.');
  process.exit(0);
}).catch(function () {
  fail('No se pudo autenticar contra PostgreSQL por TCP con la contrasena de DATABASE_URL.');
});
JS

if [ "${CAMACON_DB_CHECK_PARSE_ONLY:-0}" = "1" ]; then
  node "$JS_FILE"
  ec=$?
  rm -f "$JS_FILE"
  exit "$ec"
fi

OUT="$(mktemp)"
ERR="$(mktemp)"
cleanup_tmp() { rm -f "$OUT" "$ERR" "$JS_FILE"; }
trap cleanup_tmp EXIT

set +e
# El programa entra por stdin. Así Bash no expande $queryRawUnsafe.
if docker inspect next_monolith >/dev/null 2>&1; then
  docker exec -i next_monolith node - < "$JS_FILE" >"$OUT" 2>"$ERR"
else
  docker-compose run --rm --no-deps --no-build -T app node - < "$JS_FILE" >"$OUT" 2>"$ERR"
fi
EC=$?
set -e

if grep -Eq 'postgres(ql)?://|PGPASSWORD=|[Pp]assword=' "$OUT"; then
  echo "La comprobación TCP produjo una salida con datos de conexión. Esa salida no se muestra." >&2
  exit 1
fi

if [ "$EC" -ne 0 ]; then
  if [ -s "$OUT" ]; then
    cat "$OUT" >&2
  else
    echo "No se pudo autenticar contra PostgreSQL por TCP con la contrasena de DATABASE_URL." >&2
  fi
  exit "$EC"
fi

if [ -s "$OUT" ]; then
  cat "$OUT"
fi
