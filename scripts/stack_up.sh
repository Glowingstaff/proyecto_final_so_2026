#!/usr/bin/env bash
# ==============================================================================
# stack_up.sh - [ESQUELETO: Rol 1 (Entrada/Nginx) y Rol 2 (App Escalabilidad)]
# Uso previsto: ./scripts/stack_up.sh [NUM_REPLICAS] [--build]
# ==============================================================================
set -euo pipefail

REPLICAS="${1:-3}"
BUILD_FLAG="${2:-}"
if [ "${REPLICAS}" = "--build" ]; then
  REPLICAS=3
  BUILD_FLAG="--build"
fi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
NET_NAME="ha-net"

# Deteccion basica de hardware disponible en la VM
HOST_CPUS="$(nproc)"
HOST_MEM_MB="$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
echo "[stack_up] VM detectada: ${HOST_CPUS} vCPUs | ${HOST_MEM_MB} MB RAM | Replicas solicitadas: ${REPLICAS}"

# [Rol 1] Red bridge compartida por todos los contenedores
docker network inspect "${NET_NAME}" >/dev/null 2>&1 || docker network create "${NET_NAME}"

# [Rol 2] Construir imagen 'so-ha-app:1.0' si no existe o si se pasa --build
if [ "${BUILD_FLAG}" = "--build" ] || ! docker image inspect so-ha-app:1.0 >/dev/null 2>&1; then
  echo "[stack_up] Construyendo imagen so-ha-app:1.0..."
  docker build -t so-ha-app:1.0 "${ROOT_DIR}/app"
fi

# [Rol 1] Archivos estaticos de prueba (payload de 20 MB para evidenciar Page Cache)
ASSETS_DIR="/tmp/ha-assets/assets"
mkdir -p "${ASSETS_DIR}"
echo "<h1>nginx-assets OK</h1>" > "${ASSETS_DIR}/index.html"
[ -f "${ASSETS_DIR}/payload.bin" ] || \
  dd if=/dev/urandom of="${ASSETS_DIR}/payload.bin" bs=1M count=20 status=none

# [Rol 1] nginx-assets
docker rm -f nginx-assets >/dev/null 2>&1 || true
docker run -d --name nginx-assets --network "${NET_NAME}" \
  --cpus 0.5 --memory 128m --memory-reservation 64m --pids-limit 100 \
  --oom-score-adj=200 --restart unless-stopped \
  -v "${ROOT_DIR}/config/nginx/nginx_assets.conf:/etc/nginx/nginx.conf:ro" \
  -v "${ASSETS_DIR}:/usr/share/nginx/html/assets:ro" \
  nginx:alpine >/dev/null
echo "[stack_up] nginx-assets listo"

# [Rol 2] Limpiar replicas previas app-* y levantar app-1 .. app-${REPLICAS}
OLD_APPS="$(docker ps -a --format '{{.Names}}' | grep -E '^app-[0-9]+$' || true)"
if [ -n "${OLD_APPS}" ]; then
  docker rm -f ${OLD_APPS} >/dev/null 2>&1 || true
fi

APP_CPUS="${APP_CPUS:-1}"
APP_MEM="${APP_MEM:-512m}"
APP_MEM_RES="${APP_MEM_RES:-256m}"
APP_PIDS="${APP_PIDS:-256}"

for i in $(seq 1 "${REPLICAS}"); do
  docker run -d \
    --name "app-${i}" \
    --hostname "app-${i}" \
    --network "${NET_NAME}" \
    --cpus "${APP_CPUS}" \
    --memory "${APP_MEM}" \
    --memory-reservation "${APP_MEM_RES}" \
    --pids-limit "${APP_PIDS}" \
    --oom-score-adj=0 \
    --restart unless-stopped \
    -e APP_WORKERS="${APP_WORKERS:-2}" \
    -e UV_THREADPOOL_SIZE="${UV_THREADPOOL_SIZE:-4}" \
    -e REDIS_SENTINELS="${REDIS_SENTINELS:-redis-sentinel-1:26379,redis-sentinel-2:26379,redis-sentinel-3:26379}" \
    -e REDIS_MASTER_NAME="${REDIS_MASTER_NAME:-mymaster}" \
    -e REDIS_DIRECT_HOST="${REDIS_DIRECT_HOST:-}" \
    -e MYSQL_PRIMARY_HOST="${MYSQL_PRIMARY_HOST:-mysql-master}" \
    -e MYSQL_REPLICA_HOST="${MYSQL_REPLICA_HOST:-mysql-replica}" \
    -e MYSQL_USER="${MYSQL_USER:-appuser}" \
    -e MYSQL_PASSWORD="${MYSQL_PASSWORD:-apppass123}" \
    -e MYSQL_DATABASE="${MYSQL_DATABASE:-ha_db}" \
    -e MYSQL_SSL="${MYSQL_SSL:-true}" \
    so-ha-app:1.0 >/dev/null
done
echo "[stack_up] ${REPLICAS} replica(s) de app listas (cpus=${APP_CPUS}, mem=${APP_MEM}, pids=${APP_PIDS}, oom=0)"

# [Rol 1] Config del LB en /tmp: upstream para N replicas + worker_processes = vCPUs
GEN_DIR="/tmp/ha-nginx"
mkdir -p "${GEN_DIR}"
: > "${GEN_DIR}/upstream_app.conf"
for i in $(seq 1 "${REPLICAS}"); do
  # nginx no arranca si un host del upstream no existe: solo agrega apps ya creadas
  if docker inspect "app-${i}" >/dev/null 2>&1; then
    echo "server app-${i}:3000 max_fails=1 fail_timeout=3s;" >> "${GEN_DIR}/upstream_app.conf"
  else
    echo "[stack_up] AVISO: app-${i} no existe todavia (Rol 2), no se agrega al upstream"
  fi
done
# Si no hay ninguna app aun, un placeholder deja arrancar el LB (devolvera 502)
[ -s "${GEN_DIR}/upstream_app.conf" ] || \
  echo "server 127.0.0.1:3000 max_fails=1 fail_timeout=3s;" > "${GEN_DIR}/upstream_app.conf"
sed "s/^worker_processes .*/worker_processes ${HOST_CPUS};/" \
  "${ROOT_DIR}/config/nginx/nginx_lb.conf" > "${GEN_DIR}/nginx.conf"

# [Rol 1] nginx-lb
docker rm -f nginx-lb >/dev/null 2>&1 || true
docker run -d --name nginx-lb --network "${NET_NAME}" -p 8080:8080 \
  --cpus 1 --memory 256m --memory-reservation 128m --pids-limit 200 \
  --oom-score-adj=-700 --restart unless-stopped \
  -v "${GEN_DIR}/nginx.conf:/etc/nginx/nginx.conf:ro" \
  -v "${GEN_DIR}/upstream_app.conf:/etc/nginx/upstream_app.conf:ro" \
  nginx:alpine >/dev/null
echo "[stack_up] nginx-lb listo en :8080"

# [Rol 1 y 2] Verificar que /health responda 200 (requiere las apps del Rol 2)
for _ in $(seq 1 30); do
  CODE="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/health || true)"
  if [ "${CODE}" = "200" ]; then
    echo "[stack_up] OK: /health = 200"
    exit 0
  fi
  sleep 1
done
echo "[stack_up] ERROR: /health no devolvio 200 (se necesitan app-1..N del Rol 2 corriendo)" >&2
exit 1