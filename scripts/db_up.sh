#!/usr/bin/env bash
# ==============================================================================
# db_up.sh - Rol 4: Administrador de Datos, Almacenamiento y E/S
# MySQL 8.0, replicacion GTID, persistencia y limites cgroups v2.
# ==============================================================================
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

NET_NAME="ha-net"
MYSQL_IMAGE="mysql:8.0"

# Credenciales de laboratorio
MYSQL_ROOT_PASSWORD="${MYSQL_ROOT_PASSWORD:-rootpass123}"
MYSQL_USER="${MYSQL_USER:-appuser}"
MYSQL_PASSWORD="${MYSQL_PASSWORD:-apppass123}"
MYSQL_DATABASE="${MYSQL_DATABASE:-ha_db}"
REPL_USER="${REPL_USER:-repl}"
REPL_PASSWORD="${REPL_PASSWORD:-replpass123}"

# Recursos del primario
MASTER_CPUS="${MASTER_CPUS:-1.5}"
MASTER_MEM="${MASTER_MEM:-1536m}"
MASTER_MEM_RES="${MASTER_MEM_RES:-768m}"
MASTER_PIDS="${MASTER_PIDS:-512}"

# Recursos de la replica
REPLICA_CPUS="${REPLICA_CPUS:-1}"
REPLICA_MEM="${REPLICA_MEM:-1536m}"
REPLICA_MEM_RES="${REPLICA_MEM_RES:-768m}"
REPLICA_PIDS="${REPLICA_PIDS:-512}"

log() {
    echo "[db_up] $*"
}

die() {
    echo "[db_up] ERROR: $*" >&2
    exit 1
}

mysql_sql() {
    local container="$1"
    shift

    docker exec -i \
        -e MYSQL_PWD="${MYSQL_ROOT_PASSWORD}" \
        "${container}" mysql -uroot "$@"
}

container_exists() {
    docker container inspect "$1" >/dev/null 2>&1
}

volume_exists() {
    docker volume inspect "$1" >/dev/null 2>&1
}

container_running() {
    [[ "$(docker inspect -f '{{.State.Running}}' "$1")" == "true" ]]
}

wait_mysql() {
    local container="$1"

    log "Esperando disponibilidad de ${container}..."

    for attempt in $(seq 1 180); do
        if docker exec "${container}" \
            mysqladmin --protocol=tcp -h 127.0.0.1 \
            ping --silent >/dev/null 2>&1 &&
           mysql_sql "${container}" -Nse \
            "SELECT 1;" >/dev/null 2>&1; then

            log "${container} disponible."
            return 0
        fi

        sleep 1
    done

    docker logs --tail 50 "${container}" >&2
    die "${container} no esta disponible."
}

status_field() {
    local field="$1"

    awk -v key="${field}:" \
        '$1 == key {print $2}'
}

# ==============================================================================
# 1. Validaciones iniciales
# ==============================================================================

docker info >/dev/null 2>&1 ||
    die "Docker no esta disponible."

# Validar archivos de configuracion y permisos
for config in \
    "${ROOT_DIR}/config/mysql/my_master.cnf" \
    "${ROOT_DIR}/config/mysql/my_replica.cnf"; do

    [[ -f "${config}" ]] ||
        die "No existe el archivo ${config}."

    chmod 644 "${config}" ||
        die "No se pudieron corregir los permisos de ${config}."

done

log "Archivos de configuracion verificados (permisos 644)."


for value in "${MYSQL_DATABASE}" "${MYSQL_USER}" \
             "${MYSQL_PASSWORD}" "${REPL_USER}" \
             "${REPL_PASSWORD}"; do

    [[ "${value}" =~ ^[a-zA-Z0-9_-]+$ ]] ||
        die "Valor SQL no admitido."

done

[[ "${MYSQL_DATABASE}" == "ha_db" ]] ||
    die "La base de datos del proyecto debe ser ha_db."

[[ "${MYSQL_USER}" == "appuser" ]] ||
    die "El usuario de la aplicacion debe ser appuser."

[[ "${REPL_USER}" == "repl" ]] ||
    die "El usuario de replicacion debe ser repl."

HOST_CPUS="$(nproc)"
HOST_MEM_MB="$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"

log "VM detectada: ${HOST_CPUS} vCPUs | ${HOST_MEM_MB} MB RAM"

# ==============================================================================
# 2. Determinar si es una instalacion nueva
# ==============================================================================

FRESH_INSTALL=0

if ! container_exists mysql-master &&
   ! container_exists mysql-replica &&
   ! volume_exists mysql_master_data &&
   ! volume_exists mysql_replica_data; then

    FRESH_INSTALL=1
    log "Instalacion nueva detectada."

else

    log "Instalacion existente detectada."

    container_exists mysql-master ||
        die "Falta mysql-master. Se requiere recuperacion controlada."

    container_exists mysql-replica ||
        die "Falta mysql-replica. Se requiere recuperacion controlada."

    volume_exists mysql_master_data ||
        die "Falta el volumen del primario."

    volume_exists mysql_replica_data ||
        die "Falta el volumen de la replica."

    container_running mysql-master ||
        die "Primario detenido. Verificar si hubo failover."

    container_running mysql-replica ||
        die "Replica detenida. Se requiere recuperacion controlada."

fi

# ==============================================================================
# 3. Creacion de red, volumenes y contenedores
# ==============================================================================

if [[ "${FRESH_INSTALL}" == "1" ]]; then

    docker network inspect "${NET_NAME}" >/dev/null 2>&1 ||
        docker network create "${NET_NAME}" >/dev/null

    docker volume create mysql_master_data >/dev/null
    docker volume create mysql_replica_data >/dev/null

    log "Creando mysql-master..."

    docker run -d \
        --name mysql-master \
        --hostname mysql-master \
        --network "${NET_NAME}" \
        --cpus "${MASTER_CPUS}" \
        --memory "${MASTER_MEM}" \
        --memory-reservation "${MASTER_MEM_RES}" \
        --pids-limit "${MASTER_PIDS}" \
        --oom-score-adj=-800 \
        --restart=no \
        -e MYSQL_ROOT_PASSWORD="${MYSQL_ROOT_PASSWORD}" \
        -e MYSQL_ROOT_HOST=localhost \
        -v mysql_master_data:/var/lib/mysql \
        -v "${ROOT_DIR}/config/mysql/my_master.cnf:/etc/mysql/conf.d/ha.cnf:ro" \
        "${MYSQL_IMAGE}" >/dev/null

    log "Creando mysql-replica..."

    docker run -d \
        --name mysql-replica \
        --hostname mysql-replica \
        --network "${NET_NAME}" \
        --cpus "${REPLICA_CPUS}" \
        --memory "${REPLICA_MEM}" \
        --memory-reservation "${REPLICA_MEM_RES}" \
        --pids-limit "${REPLICA_PIDS}" \
        --oom-score-adj=-500 \
        --restart=no \
        -e MYSQL_ROOT_PASSWORD="${MYSQL_ROOT_PASSWORD}" \
        -e MYSQL_ROOT_HOST=localhost \
        -v mysql_replica_data:/var/lib/mysql \
        -v "${ROOT_DIR}/config/mysql/my_replica.cnf:/etc/mysql/conf.d/ha.cnf:ro" \
        "${MYSQL_IMAGE}" >/dev/null

fi

wait_mysql mysql-master
wait_mysql mysql-replica

# Verificar que MySQL cargo correctamente los archivos .cnf
log "Verificando parametros activos de MySQL..."

for node in mysql-master mysql-replica; do

    docker exec -u mysql "${node}" \
        test -r /etc/mysql/conf.d/ha.cnf ||
        die "Archivo de configuracion no legible en ${node}."

    if [[ "${node}" == "mysql-master" ]]; then
        EXPECTED_ID=1
    else
        EXPECTED_ID=2
    fi

    ACTIVE_CONFIG="$(mysql_sql "${node}" -Nse "
        SELECT
            @@GLOBAL.server_id,
            @@GLOBAL.gtid_mode,
            @@GLOBAL.enforce_gtid_consistency,
            @@GLOBAL.log_bin,
            @@GLOBAL.log_replica_updates,
            @@GLOBAL.sync_binlog,
            @@GLOBAL.innodb_flush_log_at_trx_commit,
            @@GLOBAL.innodb_flush_method,
            @@GLOBAL.max_connections,
            @@GLOBAL.innodb_buffer_pool_size;
    ")"

    EXPECTED_CONFIG="${EXPECTED_ID}"$'\tON\tON\t1\t1\t1\t1\tO_DIRECT\t200\t536870912'

    if [[ "${ACTIVE_CONFIG}" != "${EXPECTED_CONFIG}" ]]; then

        log "Configuracion obtenida: ${ACTIVE_CONFIG}"
        log "Configuracion esperada: ${EXPECTED_CONFIG}"

        die "Configuracion incorrecta en ${node}."

    fi

    log "${node}: configuracion activa correcta."

done



# Comprobar que los volumenes montados sean los correctos
for node in mysql-master mysql-replica; do

    MOUNTED_VOLUME="$(docker inspect -f \
        '{{range .Mounts}}{{if eq .Destination "/var/lib/mysql"}}{{.Name}}{{end}}{{end}}' \
        "${node}")"

    EXPECTED_VOLUME="${node//-/_}_data"

    [[ "${MOUNTED_VOLUME}" == "${EXPECTED_VOLUME}" ]] ||
        die "Volumen incorrecto en ${node}."

done

# ==============================================================================
# 4. Inicializacion de usuarios, esquema y datos
# ==============================================================================

if [[ "${FRESH_INSTALL}" == "1" ]]; then

    log "Configurando esquema y usuarios del primario..."

    mysql_sql mysql-master <<SQL

CREATE DATABASE \`${MYSQL_DATABASE}\`
    CHARACTER SET utf8mb4
    COLLATE utf8mb4_unicode_ci;

CREATE USER '${MYSQL_USER}'@'%'
IDENTIFIED BY '${MYSQL_PASSWORD}';

GRANT SELECT, INSERT ON \`${MYSQL_DATABASE}\`.*
TO '${MYSQL_USER}'@'%';

CREATE USER '${REPL_USER}'@'%'
IDENTIFIED BY '${REPL_PASSWORD}';

GRANT REPLICATION SLAVE ON *.*
TO '${REPL_USER}'@'%';

USE \`${MYSQL_DATABASE}\`;

CREATE TABLE registros (
    id INT UNSIGNED NOT NULL AUTO_INCREMENT,
    clave VARCHAR(255) NOT NULL,
    valor TEXT NOT NULL,
    creado_en TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id)
) ENGINE=InnoDB;

INSERT INTO registros (clave, valor)
WITH RECURSIVE secuencia AS (
    SELECT 1 AS n
    UNION ALL
    SELECT n + 1
    FROM secuencia
    WHERE n < 1000
)
SELECT CONCAT('registro-', n),
       CONCAT('valor-ha-', n)
FROM secuencia;

SQL

    log "1000 registros iniciales creados."

    # ==========================================================================
    # 5. Preparacion de la copia inicial GTID
    # ==========================================================================

    REPL_STATUS="$(mysql_sql mysql-replica -Nse \
        "SHOW REPLICA STATUS;")"

    USER_DATABASES="$(mysql_sql mysql-replica -Nse "
        SELECT COUNT(*)
        FROM information_schema.schemata
        WHERE schema_name NOT IN
        ('mysql','sys','information_schema','performance_schema');
    ")"

    [[ -z "${REPL_STATUS}" ]] ||
        die "La replica ya tiene una configuracion previa."

    [[ "${USER_DATABASES}" == "0" ]] ||
        die "La replica ya contiene bases de datos."

    BACKUP_DIR="$(mktemp -d /tmp/ha-gtid.XXXXXX)"

    log "Respaldo inicial: ${BACKUP_DIR}"

    docker exec -e MYSQL_PWD="${MYSQL_ROOT_PASSWORD}" \
        mysql-master mysqldump -uroot \
        --single-transaction \
        --set-gtid-purged=ON \
        --databases "${MYSQL_DATABASE}" \
        > "${BACKUP_DIR}/ha_db.sql"

    [[ -s "${BACKUP_DIR}/ha_db.sql" ]] ||
        die "El respaldo esta vacio."

    grep -q 'GTID_PURGED' "${BACKUP_DIR}/ha_db.sql" ||
        die "El respaldo no contiene GTID."

    # Respaldar el historial inicial de la replica nueva
    mysql_sql mysql-replica -Nse \
        "SELECT @@GLOBAL.gtid_executed;" \
        > "${BACKUP_DIR}/replica_gtid_inicial.txt"

    BINLOGS="$(mysql_sql mysql-replica -Nse \
        "SHOW BINARY LOGS;" | awk '{print $1}')"

    [[ -n "${BINLOGS}" ]] ||
        die "No se encontraron binlogs de la replica."

    for logfile in ${BINLOGS}; do
        docker cp \
            "mysql-replica:/var/lib/mysql/${logfile}" \
            "${BACKUP_DIR}/"
    done

    docker cp \
        mysql-replica:/var/lib/mysql/mysql-bin.index \
        "${BACKUP_DIR}/"

    # Exclusivamente para la replica nueva de esta instalacion
    mysql_sql mysql-replica -e "RESET MASTER;"

    mysql_sql mysql-replica < "${BACKUP_DIR}/ha_db.sql"

    log "Copia inicial importada en mysql-replica."

    # ==========================================================================
    # 6. Crear cuentas excluidas del respaldo parcial
    # ==========================================================================

    mysql_sql mysql-replica <<SQL

SET SESSION sql_log_bin = 0;

CREATE USER '${MYSQL_USER}'@'%'
IDENTIFIED BY '${MYSQL_PASSWORD}';

GRANT SELECT, INSERT ON \`${MYSQL_DATABASE}\`.*
TO '${MYSQL_USER}'@'%';

CREATE USER '${REPL_USER}'@'%'
IDENTIFIED BY '${REPL_PASSWORD}';

GRANT REPLICATION SLAVE ON *.*
TO '${REPL_USER}'@'%';

SET SESSION sql_log_bin = 1;

SQL

    # ==========================================================================
    # 7. Configuracion GTID y proteccion de escritura
    # ==========================================================================

    mysql_sql mysql-replica <<SQL

CHANGE REPLICATION SOURCE TO
    SOURCE_HOST = 'mysql-master',
    SOURCE_PORT = 3306,
    SOURCE_USER = '${REPL_USER}',
    SOURCE_PASSWORD = '${REPL_PASSWORD}',
    SOURCE_AUTO_POSITION = 1,
    GET_SOURCE_PUBLIC_KEY = 1,
    SOURCE_CONNECT_RETRY = 2;

SET PERSIST read_only = ON;
SET PERSIST super_read_only = ON;

START REPLICA;

SQL

    log "Replicacion GTID configurada."

else

    log "Se conservan los usuarios, esquema y registros existentes."
    log "Se conserva la configuracion GTID existente."

fi

# ==============================================================================
# 8. Verificacion del estado de los servidores
# ==============================================================================

MASTER_RO="$(mysql_sql mysql-master -Nse \
    "SELECT @@GLOBAL.read_only, @@GLOBAL.super_read_only;")"

REPLICA_RO="$(mysql_sql mysql-replica -Nse \
    "SELECT @@GLOBAL.read_only, @@GLOBAL.super_read_only;")"

[[ "${MASTER_RO}" == $'0\t0' ]] ||
    die "El primario no esta en modo lectura/escritura."

[[ "${REPLICA_RO}" == $'1\t1' ]] ||
    die "La replica no esta protegida. Posible promocion previa."

MASTER_STATUS="$(mysql_sql mysql-master -e \
    "SHOW REPLICA STATUS\G")"

[[ -z "${MASTER_STATUS}" ]] ||
    die "El primario tiene una configuracion de replica."

MASTER_UUID="$(mysql_sql mysql-master -Nse \
    "SELECT @@server_uuid;")"

# ==============================================================================
# 9. Esperar replicacion saludable
# ==============================================================================

log "Verificando hilos de replicacion..."

REPLICATION_OK=0

for attempt in $(seq 1 60); do

    STATUS="$(mysql_sql mysql-replica -e \
        "SHOW REPLICA STATUS\G")"

    IO_RUNNING="$(status_field Replica_IO_Running <<< "${STATUS}")"
    SQL_RUNNING="$(status_field Replica_SQL_Running <<< "${STATUS}")"
    IO_ERROR="$(status_field Last_IO_Errno <<< "${STATUS}")"
    SQL_ERROR="$(status_field Last_SQL_Errno <<< "${STATUS}")"
    AUTO_POSITION="$(status_field Auto_Position <<< "${STATUS}")"
    SOURCE_HOST="$(status_field Source_Host <<< "${STATUS}")"
    SOURCE_UUID="$(status_field Source_UUID <<< "${STATUS}")"

    if [[ "${IO_RUNNING}" == "Yes" &&
          "${SQL_RUNNING}" == "Yes" &&
          "${IO_ERROR}" == "0" &&
          "${SQL_ERROR}" == "0" &&
          "${AUTO_POSITION}" == "1" &&
          "${SOURCE_HOST}" == "mysql-master" &&
          "${SOURCE_UUID}" == "${MASTER_UUID}" ]]; then

        REPLICATION_OK=1
        break

    fi

    sleep 1

done

if [[ "${REPLICATION_OK}" != "1" ]]; then
    echo "${STATUS}"
    die "La replicacion no se encuentra saludable."
fi

log "Replica_IO_Running=Yes"
log "Replica_SQL_Running=Yes"
log "Auto_Position=1"

# ==============================================================================
# 10. Verificar sincronizacion GTID e integridad de datos
# ==============================================================================

GTID_MASTER="$(mysql_sql mysql-master -Nse \
    "SELECT @@GLOBAL.gtid_executed;")"

SYNC_RESULT="$(mysql_sql mysql-replica -Nse "
    SELECT WAIT_FOR_EXECUTED_GTID_SET('${GTID_MASTER}', 30);
")"

[[ "${SYNC_RESULT}" == "0" ]] ||
    die "Tiempo de espera GTID agotado."

GTID_REPLICA="$(mysql_sql mysql-replica -Nse \
    "SELECT @@GLOBAL.gtid_executed;")"

[[ "${GTID_MASTER}" == "${GTID_REPLICA}" ]] ||
    die "Historial GTID diferente. Verificar sin carga."

MASTER_COUNT="$(mysql_sql mysql-master -Nse \
    "SELECT COUNT(*) FROM \`${MYSQL_DATABASE}\`.registros;")"

REPLICA_COUNT="$(mysql_sql mysql-replica -Nse \
    "SELECT COUNT(*) FROM \`${MYSQL_DATABASE}\`.registros;")"

MASTER_CHECKSUM="$(mysql_sql mysql-master -Nse \
    "CHECKSUM TABLE \`${MYSQL_DATABASE}\`.registros;" |
    awk '{print $2}')"

REPLICA_CHECKSUM="$(mysql_sql mysql-replica -Nse \
    "CHECKSUM TABLE \`${MYSQL_DATABASE}\`.registros;" |
    awk '{print $2}')"

[[ "${MASTER_COUNT}" == "${REPLICA_COUNT}" ]] ||
    die "Cantidad de registros diferente."

[[ "${MASTER_CHECKSUM}" != "NULL" &&
   -n "${MASTER_CHECKSUM}" &&
   "${MASTER_CHECKSUM}" == "${REPLICA_CHECKSUM}" ]] ||
    die "Checksum diferente o no disponible."

# ==============================================================================
# 11. Resumen final
# ==============================================================================

log "GTID sincronizado: ${GTID_MASTER}"
log "Registros primario: ${MASTER_COUNT}"
log "Registros replica: ${REPLICA_COUNT}"
log "Checksum primario: ${MASTER_CHECKSUM}"
log "Checksum replica: ${REPLICA_CHECKSUM}"
log "Primario: lectura y escritura."
log "Replica: solo lectura."

log "MySQL HA desplegado y verificado correctamente."
