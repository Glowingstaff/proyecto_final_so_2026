#!/usr/bin/env bash
# ==============================================================================
# cache_up.sh - Rol 3: Especialista en Cache HA y Memoria
# Redis Master, Redis Replica y tres instancias de Redis Sentinel.
# Grupo 1IL143
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
NET_NAME="ha-net"
IMAGE="redis:7-alpine"

HOST_CPUS="$(nproc)"
HOST_MEM_MB="$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"

echo "[cache_up] VM detectada: ${HOST_CPUS} vCPUs | ${HOST_MEM_MB} MB RAM"

# Presupuesto de recursos configurable
REDIS_CPUS="${REDIS_CPUS:-0.75}"
REDIS_MEM="${REDIS_MEM:-512m}"
REDIS_MEM_RES="${REDIS_MEM_RES:-256m}"
REDIS_PIDS="${REDIS_PIDS:-64}"

SENTINEL_CPUS="${SENTINEL_CPUS:-0.15}"
SENTINEL_MEM="${SENTINEL_MEM:-64m}"
SENTINEL_MEM_RES="${SENTINEL_MEM_RES:-32m}"
SENTINEL_PIDS="${SENTINEL_PIDS:-32}"

# Evitar reemplazar accidentalmente una topologia existente
for node in redis-master redis-replica redis-sentinel-{1..3}; do
    if docker container inspect "$node" >/dev/null 2>&1; then
        echo "[ERROR] El contenedor $node ya existe." >&2
        echo "[ERROR] Revise la topologia antes de redesplegar." >&2
        exit 1
    fi
done

# Descargar imagen si no existe
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker pull "$IMAGE"
fi

# Red compartida
if ! docker network inspect "$NET_NAME" >/dev/null 2>&1; then
    docker network create "$NET_NAME"
fi

# Volumenes persistentes independientes
docker volume create redis_master_data
docker volume create redis_replica_data

# Configuraciones persistentes y reescribibles
init_config() {
    local volume="$1"
    local source="$2"
    local target="$3"

    docker volume create "$volume"

    docker run --rm \
        -v "${volume}:/data" \
        -v "${source}:/seed.conf:ro" \
        "$IMAGE" sh -ec '
            if [ ! -f "/data/$1" ]; then
                cp /seed.conf "/data/$1"
            fi
            chown redis:redis /data "/data/$1"
            chmod 750 /data
            chmod 640 "/data/$1"
        ' sh "$target"
}

init_config redis_master_data \
    "${ROOT_DIR}/config/redis/redis_master.conf" redis.conf

init_config redis_replica_data \
    "${ROOT_DIR}/config/redis/redis_replica.conf" redis.conf

# Esperar disponibilidad de Redis o Sentinel
wait_redis() {
    local node="$1"
    local port="$2"

    for ((attempt=1; attempt<=60; attempt++)); do
        if timeout 10s docker exec "$node" redis-cli -p "$port" ping \
            2>/dev/null | grep -qx PONG; then
            echo "[OK] $node disponible."
            return 0
        fi
        sleep 1
    done

    echo "[ERROR] $node no responde." >&2
    docker logs --tail 30 "$node" >&2 || true
    return 1
}

# Redis Master
echo "[cache_up] Desplegando redis-master..."

docker run -d \
    --name redis-master \
    --network "$NET_NAME" \
    --cpus "$REDIS_CPUS" \
    --memory "$REDIS_MEM" \
    --memory-reservation "$REDIS_MEM_RES" \
    --memory-swap "$REDIS_MEM" \
    --pids-limit "$REDIS_PIDS" \
    --oom-score-adj=400 \
    --restart no \
    -v redis_master_data:/data \
    "$IMAGE" \
    redis-server /data/redis.conf

wait_redis redis-master 6379

# Redis Replica
echo "[cache_up] Desplegando redis-replica..."

docker run -d \
    --name redis-replica \
    --network "$NET_NAME" \
    --cpus "$REDIS_CPUS" \
    --memory "$REDIS_MEM" \
    --memory-reservation "$REDIS_MEM_RES" \
    --memory-swap "$REDIS_MEM" \
    --pids-limit "$REDIS_PIDS" \
    --oom-score-adj=400 \
    --restart no \
    -v redis_replica_data:/data \
    "$IMAGE" \
    redis-server /data/redis.conf

wait_redis redis-replica 6379

# Esperar sincronizacion de la replica
echo "[cache_up] Esperando replicacion..."

REPL_OK=0

for ((attempt=1; attempt<=60; attempt++)); do
    if timeout 10s docker exec redis-replica redis-cli INFO replication \
        | tr -d '\r' | grep -qx 'master_link_status:up'; then
        REPL_OK=1
        break
    fi
    sleep 1
done

if [ "$REPL_OK" -ne 1 ]; then
    echo "[ERROR] La replica no se sincronizo." >&2
    docker logs --tail 30 redis-replica >&2
    exit 1
fi

# Tres instancias independientes de Sentinel
for i in 1 2 3; do
    SENTINEL_VOLUME="redis_sentinel_${i}_data"

    init_config "$SENTINEL_VOLUME" \
        "${ROOT_DIR}/config/redis/sentinel.conf" sentinel.conf

    echo "[cache_up] Desplegando redis-sentinel-${i}..."

    docker run -d \
        --name "redis-sentinel-${i}" \
        --network "$NET_NAME" \
        --cpus "$SENTINEL_CPUS" \
        --memory "$SENTINEL_MEM" \
        --memory-reservation "$SENTINEL_MEM_RES" \
        --memory-swap "$SENTINEL_MEM" \
        --pids-limit "$SENTINEL_PIDS" \
        --oom-score-adj=0 \
        --restart no \
        --user redis \
        -v "${SENTINEL_VOLUME}:/data" \
        "$IMAGE" \
        redis-sentinel /data/sentinel.conf

    wait_redis "redis-sentinel-${i}" 26379
done

# Verificar descubrimiento y quorum de los tres Sentinels
echo "[cache_up] Verificando quorum..."

QUORUM_OK=0

for ((attempt=1; attempt<=60; attempt++)); do
    READY=0

    for i in 1 2 3; do
        RESULT="$(timeout 10s docker exec "redis-sentinel-${i}" \
            redis-cli -p 26379 SENTINEL CKQUORUM mymaster || true)"

        if [[ "$RESULT" == "OK 3 usable Sentinels"* ]]; then
            READY=$((READY + 1))
        fi
    done

    if [ "$READY" -eq 3 ]; then
        QUORUM_OK=1
        break
    fi

    sleep 1
done

if [ "$QUORUM_OK" -ne 1 ]; then
    echo "[ERROR] No se confirmo el quorum de los tres Sentinels." >&2
    exit 1
fi

echo "===== REDIS MASTER ====="
docker exec redis-master redis-cli INFO replication

echo "===== REDIS REPLICA ====="
docker exec redis-replica redis-cli INFO replication

echo "===== SENTINEL MASTER ====="
docker exec redis-sentinel-1 redis-cli -p 26379 \
    SENTINEL master mymaster

echo "===== SENTINEL QUORUM ====="
for i in 1 2 3; do
    docker exec "redis-sentinel-${i}" redis-cli -p 26379 \
        SENTINEL CKQUORUM mymaster
done

echo "===== CONTENEDORES REDIS ====="
docker ps --filter name=redis \
    --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'

echo "[OK] Redis HA desplegado correctamente."
