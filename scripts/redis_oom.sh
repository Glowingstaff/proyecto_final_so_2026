#!/usr/bin/env bash
# Rol 3 - Experimento 5.3: memoria, PSI y OOM.
set -euo pipefail
export LC_ALL=C

MODE="${1:-}"
case "$MODE" in
    baseline|oom_high|oom_max) ;;
    *)
        echo "Uso: $0 baseline|oom_high|oom_max"
        exit 1
        ;;
esac

NODE="redis-master"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT_DIR/logs/rol3_exp53/${MODE}_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$OUT"

PID="$(timeout 10s docker inspect -f '{{.State.Pid}}' "$NODE")"
[[ "$PID" -gt 0 ]] || {
    echo "Error: Redis no esta iniciado."
    exit 1
}

CG="/sys/fs/cgroup$(awk -F: '$1=="0"{print $3}' "/proc/$PID/cgroup")"
IP="$(timeout 10s docker inspect -f '{{(index .NetworkSettings.Networks "ha-net").IPAddress}}' "$NODE")"

[[ -f "$CG/memory.high" ]] || exit 1
[[ -n "$IP" ]] || exit 1

[[ "$(timeout 5s redis-cli -h "$IP" PING)" == "PONG" ]] || exit 1

ROLE="$(timeout 5s redis-cli -h "$IP" --raw ROLE | sed -n '1p')"
[[ "$ROLE" == "master" ]] || {
    echo "Error: redis-master no tiene el rol maestro."
    exit 1
}

sudo -v

OLD_HIGH="$(cat "$CG/memory.high")"
OLD_MAX="$(cat "$CG/memory.max")"
OLD_SWAP="$(cat "$CG/memory.swap.max")"

OLD_POLICY="$(timeout 5s redis-cli -h "$IP" --raw CONFIG GET maxmemory-policy | tail -n 1)"

SAMPLER=""

write_cg() {
    printf '%s\n' "$2" | sudo tee "$CG/$1" >/dev/null
}

cleanup() {
    if [[ -n "$SAMPLER" ]]; then
        kill "$SAMPLER" 2>/dev/null || true
        wait "$SAMPLER" 2>/dev/null || true
    fi

    if [[ -d "$CG" ]]; then
        write_cg memory.max "$OLD_MAX" || true
        write_cg memory.high "$OLD_HIGH" || true
        write_cg memory.swap.max "$OLD_SWAP" || true
    fi

    timeout 5s redis-cli -h "$IP" CONFIG SET maxmemory-policy "$OLD_POLICY" \
        >/dev/null 2>&1 || true
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

snapshot() {
    echo "Fecha: $(date -Iseconds)"
    for f in memory.current memory.low memory.high \
        memory.max memory.swap.max memory.events memory.pressure
    do
        echo "===== $f ====="
        cat "$CG/$f" 2>/dev/null || echo "No disponible"
    done

    echo "===== PSI global ====="
    cat /proc/pressure/memory

    echo "===== Docker ====="
    timeout 5s docker inspect \
        -f 'Running={{.State.Running}} ExitCode={{.State.ExitCode}} OOMKilled={{.State.OOMKilled}}' \
        "$NODE" || true
}

snapshot > "$OUT/antes.txt"

echo "Escenario: $MODE"
echo "PID: $PID"
echo "Cgroup: $CG"
echo "Resultados: $OUT"

# Evitar que la expulsion de claves oculte el OOM.
timeout 5s redis-cli -h "$IP" CONFIG SET maxmemory-policy noeviction

write_cg memory.swap.max 0

case "$MODE" in
    baseline)
        write_cg memory.high max
        ;;
    oom_high)
        write_cg memory.high 67108864
        ;;
    oom_max)
        write_cg memory.high max
        write_cg memory.max 100663296
        ;;
esac

snapshot > "$OUT/configuracion.txt"

(
    while [[ -d "$CG" ]]; do
        snapshot
        sleep 1
    done
) > "$OUT/muestras.txt" 2>&1 &
SAMPLER=$!

echo "Iniciando carga controlada..."

set +e
timeout 60s redis-benchmark \
    -h "$IP" -p 6379 \
    -n 60000 -c 10 -r 60000 -d 4096 \
    --csv SET 'rol3:exp53:__rand_int__' \
    "$(head -c 4096 /dev/zero | tr '\000' 'x')" \
    2>"$OUT/benchmark_error.txt" \
    | tee "$OUT/benchmark.csv"

RC=${PIPESTATUS[0]}
set -e

echo "$RC" > "$OUT/benchmark_exitcode.txt"

snapshot | tee "$OUT/despues.txt"

sudo dmesg -T | grep -iE 'oom|killed process|out of memory' \
    | tail -n 30 > "$OUT/oom_kernel.txt" || true

echo "===== Eventos OOM ====="
cat "$OUT/oom_kernel.txt"

echo "Codigo benchmark: $RC"
echo "Resultados guardados en: $OUT"
