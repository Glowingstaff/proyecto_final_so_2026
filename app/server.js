'use strict';

// ==============================================================================
// server.js - Rol 2: Desarrollador de App y Escalabilidad Horizontal
// API Node.js con cluster, pool libuv (UV_THREADPOOL_SIZE), Cache-Aside sobre
// Redis Sentinel (degradacion sin 5xx) y failover automatico MySQL primario/replica.
// ==============================================================================
process.env.UV_THREADPOOL_SIZE = process.env.UV_THREADPOOL_SIZE || '4';

const cluster = require('cluster');
const os = require('os');
const crypto = require('crypto');
const express = require('express');
const Redis = require('ioredis');
const mysql = require('mysql2/promise');

const PORT = parseInt(process.env.PORT || '3000', 10);
const WORKERS = parseInt(process.env.APP_WORKERS || '2', 10);

if (cluster.isPrimary) {
  console.log('[master pid=' + process.pid + '] Iniciando ' + WORKERS + ' workers (UV_THREADPOOL_SIZE=' + process.env.UV_THREADPOOL_SIZE + ')');
  for (let i = 0; i < WORKERS; i++) {
    cluster.fork();
  }
  cluster.on('exit', (worker, code, signal) => {
    console.error('[master] Worker pid=' + worker.process.pid + ' salio (code=' + code + ', signal=' + signal + '). Reiniciando...');
    cluster.fork();
  });
} else {
  const poolSize = parseInt(process.env.UV_THREADPOOL_SIZE || '4', 10);
  for (let i = 0; i < poolSize; i++) {
    crypto.pbkdf2('warmup', 'salt', 1000, 32, 'sha256', () => {});
  }
  startWorker();
}

function createRedisClient() {
  const directHost = process.env.REDIS_DIRECT_HOST || '';
  const baseOpts = {
    connectTimeout: 500,
    commandTimeout: 400,
    maxRetriesPerRequest: 1,
    enableOfflineQueue: false,
    retryStrategy(times) {
      return Math.min(times * 150, 1500);
    }
  };

  if (directHost) {
    return new Redis({
      ...baseOpts,
      host: directHost,
      port: parseInt(process.env.REDIS_PORT || '6379', 10)
    });
  }

  const sentinelEnv = process.env.REDIS_SENTINELS || 'redis-sentinel-1:26379,redis-sentinel-2:26379,redis-sentinel-3:26379';
  const sentinels = sentinelEnv.split(',').map((entry) => {
    const [host, port] = entry.trim().split(':');
    return { host, port: parseInt(port || '26379', 10) };
  });

  return new Redis({
    ...baseOpts,
    sentinels,
    name: process.env.REDIS_MASTER_NAME || 'mymaster',
    sentinelRetryStrategy(times) {
      return Math.min(times * 200, 1500);
    }
  });
}

function startWorker() {
  const app = express();
  app.use(express.json());

  const redis = createRedisClient();
  redis.on('error', (err) => {
    // Evitar saturar logs durante promocion de Sentinel; Cache-Aside cae a MySQL
    if (!err.message.includes('enableOfflineQueue')) {
      console.warn('[worker pid=' + process.pid + '] Redis aviso: ' + err.message);
    }
  });

  const useMysqlSsl = (process.env.MYSQL_SSL || 'true').toLowerCase() !== 'false';
  const dbConfigBase = {
    port: parseInt(process.env.MYSQL_PORT || '3306', 10),
    user: process.env.MYSQL_USER || 'appuser',
    password: process.env.MYSQL_PASSWORD || 'apppass123',
    database: process.env.MYSQL_DATABASE || 'ha_db',
    waitForConnections: true,
    connectionLimit: 25,
    queueLimit: 0,
    connectTimeout: 1500,
    ...(useMysqlSsl ? { ssl: { rejectUnauthorized: false } } : {})
  };

  const mysqlPrimaryHost = process.env.MYSQL_PRIMARY_HOST || 'mysql-master';
  const mysqlReplicaHost = process.env.MYSQL_REPLICA_HOST || 'mysql-replica';

  const primaryPool = mysql.createPool({ ...dbConfigBase, host: mysqlPrimaryHost });
  const replicaPool = mysql.createPool({ ...dbConfigBase, host: mysqlReplicaHost });

  async function queryWithFailover(sql, params = [], requireWrite = false) {
    if (!requireWrite) {
      try {
        const [rows] = await primaryPool.query({ sql, timeout: 1200 }, params);
        return { rows, host: mysqlPrimaryHost };
      } catch (_err) {
        const [rows] = await replicaPool.query({ sql, timeout: 1200 }, params);
        return { rows, host: mysqlReplicaHost };
      }
    }

    try {
      const [result] = await primaryPool.query({ sql, timeout: 1500 }, params);
      return { rows: result, host: mysqlPrimaryHost };
    } catch (_err) {
      // Si el primario cayo, intenta escribir en la replica promovida (read_only=OFF)
      const [result] = await replicaPool.query({ sql, timeout: 1500 }, params);
      return { rows: result, host: mysqlReplicaHost };
    }
  }

  function runCpuWork(iterations) {
    return new Promise((resolve, reject) => {
      crypto.pbkdf2('carga-ha-so', 'grupo-1il143', iterations, 32, 'sha256', (err, key) => {
        if (err) return reject(err);
        resolve(key.toString('hex').slice(0, 16));
      });
    });
  }

  // Endpoint de salud para nginx-lb y sondeo.sh
  app.get('/health', async (_req, res) => {
    let dbHost = null;
    try {
      const result = await queryWithFailover('SELECT 1 AS ok', [], false);
      dbHost = result.host;
    } catch (_err) {
      if (process.env.STRICT_HEALTH === '1') {
        return res.status(503).json({
          status: 'degraded',
          container: os.hostname(),
          pid: process.pid,
          mysql_active: 'unavailable'
        });
      }
    }

    let redisStatus = 'failover_fallback';
    try {
      const pong = await redis.ping();
      if (pong === 'PONG') redisStatus = 'up';
    } catch (_err) {
      redisStatus = 'failover_fallback';
    }

    res.json({
      status: dbHost ? 'ok' : 'degraded_no_db',
      container: os.hostname(),
      pid: process.pid,
      mysql_active: dbHost || 'unavailable',
      redis_status: redisStatus,
      uptime_s: Math.round(process.uptime())
    });
  });

  // Endpoint principal Cache-Aside (Redis Sentinel -> MySQL con failover) + carga CPU (?work=N)
  app.get('/api/datos', async (req, res) => {
    const id = parseInt(req.query.id || '1', 10);
    const nocache = req.query.nocache === '1';
    const workIter = parseInt(req.query.work || '0', 10);
    const cacheKey = 'registro:' + id;

    try {
      let digest = null;
      if (workIter > 0) {
        digest = await runCpuWork(Math.min(workIter, 100000));
      }

      if (!nocache) {
        try {
          const cached = await redis.get(cacheKey);
          if (cached) {
            return res.json({
              source: 'redis',
              container: os.hostname(),
              pid: process.pid,
              digest,
              data: JSON.parse(cached)
            });
          }
        } catch (_redisErr) {
          // Degradacion elegante a MySQL mientras Sentinel promueve la replica
        }
      }

      const { rows, host } = await queryWithFailover(
        'SELECT id, clave, valor, creado_en FROM registros WHERE id = ? LIMIT 1',
        [id],
        false
      );

      if (!rows || rows.length === 0) {
        return res.status(404).json({ error: 'Registro no encontrado', id });
      }

      const record = rows[0];
      try {
        await redis.set(cacheKey, JSON.stringify(record), 'EX', 30);
      } catch (_redisSetErr) {
        // No bloquear la respuesta si Redis esta en failover
      }

      return res.json({
        source: 'mysql:' + host,
        container: os.hostname(),
        pid: process.pid,
        digest,
        data: record
      });
    } catch (err) {
      return res.status(500).json({ error: err.message, container: os.hostname() });
    }
  });

  // Escritura de registros (incluyendo registro canario del Exp. 5.4)
  app.post('/api/datos', async (req, res) => {
    const clave = String((req.body && req.body.clave) || ('k-' + Date.now()));
    const valor = String((req.body && req.body.valor) || 'valor-ha');

    try {
      const { rows: result, host } = await queryWithFailover(
        'INSERT INTO registros (clave, valor) VALUES (?, ?)',
        [clave, valor],
        true
      );
      const insertedId = result.insertId;
      try {
        await redis.del('registro:' + insertedId);
      } catch (_err) {
        // Ignorar fallo de invalidacion durante failover de Redis
      }
      return res.status(201).json({
        status: 'created',
        id: insertedId,
        clave,
        mysql_host: host,
        container: os.hostname()
      });
    } catch (err) {
      return res.status(500).json({ error: err.message, container: os.hostname() });
    }
  });

  // Conteo de filas para verificar 0 perdida de datos tras failover MySQL
  app.get('/api/stats', async (_req, res) => {
    try {
      const { rows, host } = await queryWithFailover(
        'SELECT COUNT(*) AS total, COALESCE(MAX(id), 0) AS max_id FROM registros',
        [],
        false
      );
      return res.json({
        mysql_host: host,
        total_registros: rows[0].total,
        max_id: rows[0].max_id,
        container: os.hostname()
      });
    } catch (err) {
      return res.status(500).json({ error: err.message });
    }
  });

  app.listen(PORT, '0.0.0.0', () => {
    console.log('[worker pid=' + process.pid + '] Escuchando en puerto ' + PORT);
  });
}
