# Validacion final de Redis HA

Se verificaron cinco contenedores activos:
un master, una replica y tres Sentinel.

Inicialmente se comprobo la sincronizacion de ambos
nodos Redis, con 10002 claves en cada uno.

Los tres Sentinel reconocieron redis-master:6379
y reportaron quorum alcanzable.

Durante la comprobacion posterior se observaron:

- Modo TILT activo en los tres Sentinel.
- Retraso de replicacion reportado de 59 segundos.
- Consulta a la replica interrumpida por timeout.
- Sincronizacion NTP no disponible.
- Intervalos anomalos de temporizacion del kernel.

El archivo replica.txt esta vacio debido al timeout.

Estas condiciones limitan la validacion de la
disponibilidad automatica mediante Sentinel.

No se afirma que el failover automatico haya sido
validado completamente en este entorno.
