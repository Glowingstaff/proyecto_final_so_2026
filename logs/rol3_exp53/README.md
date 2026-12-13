# Rol 3 - Experimento 5.3

Grupo: 1IL143
Responsable: Andres
Fecha: 13 de diciembre de 2026

## Condiciones experimentales

- 5000 solicitudes SET.
- 5 clientes concurrentes.
- Valores de 4096 bytes.
- Rango de 5000 claves aleatorias.
- Redis master aislado.
- Politica noeviction durante las pruebas.
- Swap del cgroup deshabilitado.

## Repeticiones oficiales

| Escenario | Directorio | p99 (ms) | OOM |
|---|---|---:|---|
| Baseline 1 | baseline_20261213_010933 | 1.639 | No |
| Baseline 2 | baseline_20261213_011043 | 0.887 | No |
| Baseline 3 | baseline_20261213_011202 | 2.719 | No |
| High 1 | oom_high_20261213_011425 | 45.599 | No |
| High 2 | oom_high_20261213_011553 | 22.783 | No |
| High 3 | oom_high_20261213_011656 | 2.783 | No |
| Max 1 | oom_max_20261213_012124 | N/D | Si |
| Max 2 | oom_max_20261213_012719 | N/D | Si |
| Max 3 | oom_max_20261213_012841 | N/D | Si |

## Limites evaluados

- Baseline: memory.max = 512 MiB.
- High: memory.high = 48 MiB.
- Max: memory.max = 32 MiB.

## Resultados

- p99 promedio baseline: 1.748 ms.
- p99 promedio memory.high: 23.722 ms.
- Eventos memory.high acumulados: 225.
- OOM confirmados: 3 de 3.
- ExitCode de los contenedores afectados: 137.
- OOMKilled: true.

## Pruebas adicionales

Los demas directorios corresponden a pruebas piloto
o ejecuciones inconclusas. Se conservan por trazabilidad
y no se incluyen en los promedios oficiales.

## Limitaciones

La VM presento anomalias de temporizacion que afectan
la interpretacion de las latencias observadas.

No se atribuye exclusivamente a memory.high toda
la diferencia de latencia entre escenarios.

Los escenarios OOM no produjeron una medicion p99
completa. Por ello se reportan como N/D.

Las pruebas se realizaron sobre Redis aislado y no
representan una medicion integral de toda la aplicacion.
