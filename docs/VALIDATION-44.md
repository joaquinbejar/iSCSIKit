# Validación de la build 44

Pruebas del 27 de diciembre de 2026 con Apple Silicon, macOS 27.3.1,
extensión 44 y protocolo 3. Se usó la app Release firmada y notarizada.
La actualización de la extensión y las pruebas con el target en memoria
terminaron sin reiniciar el equipo.

## Alcance

El controlador publicó `Software I/O` activo, 256 segmentos y un máximo
de 1 MiB por lectura y escritura. El camino anterior conserva un segmento
de 16 KiB. Falta repetir las medidas en un sistema que use ese camino.

En las builds 38 y 43, ocho escritores de 8 MiB bloquearon APFS. El
contenedor se quedó en 94 lecturas y 48 escrituras. La captura anterior
de la build 43 está truncada. No permite identificar la última orden.

En la primera repetición con la build 44, el contador de solicitudes de
escritura del volumen pasó de 125 a 190. El incremento de 65 coincide con
el control en RAM. Se observaron 64 escrituras y 64 lecturas de 1 MiB,
además de operaciones menores. El contenedor siguió avanzando. Los datos
apoyan la hipótesis de que la fragmentación influía en el cuelgue. No se
identificó el recurso agotado ni se obtuvieron las pilas de aquel bloqueo.

## Target en memoria

Se usó un disco de 512 MiB, con la traza, los registros y los hashes
fuera del volumen. En las pruebas de archivos se ejecutaron ocho
escritores y ocho lectores por fases, 8 MiB por archivo, con caché de
archivo desactivada, `fsync`, `F_FULLFSYNC` y comparación SHA256. En
las pruebas con fallos se comprobó también el contenido después de
detener el daemon, reconectar el mismo target y remontar el volumen.

| Prueba | Resultado observado |
|---|---|
| Lectura inicial | 89 tareas, cierre limpio y cero escrituras |
| FAT32 | Archivo de 64 MiB con `dd`, idéntico tras remontar y reconectar. El dispositivo en bruto requería permisos adicionales |
| FAT32 con fallos | Datos íntegros tras cinco fallos de transporte, dos muertes del daemon y una pausa de 75 s |
| APFS | Cinco formatos y montajes, 31 comprobaciones de `diskutil verifyVolume` con código 0 |
| APFS durante la carga | Cinco fallos de transporte, dos muertes del daemon y una pausa de 75 s |
| APFS en órdenes de 1 MiB | Cinco fallos de escritura y cuatro de lectura, dos muertes y una pausa tras recibir los datos en el target |
| APFS con un intermediario TCP local | Corte antes de enviar, pérdida de respuesta, retraso de 3 s y silencio. Se probaron en lectura y escritura |
| Volumen ocupado | Con un archivo abierto el daemon rechazó la parada en FAT y APFS. Al cerrarlo se pudo desmontar y retirar el disco |

Con el reinicio rápido, el target canceló una escritura programada para
3 s más tarde al recibir el reset. Con 11 s de espera la ejecutó antes
del siguiente login. En ambos casos se verificaron los archivos tras
vencer el temporizador y al remontar. Con el daemon congelado durante
una escritura entregada, el dext registró `ClientFenced` al vencer el
plazo y el proceso salió al reanudarlo. El arnés arrancó otro daemon.

Las recuperaciones más lentas de transporte tardaron unos 61 s. Hubo
procesos a la espera de E/S. En las dos pausas de 75 s sobre APFS,
las consultas de servicio a `launchd` siguieron respondiendo y avanzó
el contador de bytes escritos en el volumen de datos del sistema.

## Cómo comprobar las trazas

Para una ejecución sin interrupciones se usa `scripts/check-trace.py`.
Un proceso matado puede perder los últimos eventos. Las tareas pendientes
pueden aparecer en el proceso siguiente. Una devolución de llamada tardía
tras expirar la tarea deja un aviso `DequeueNotFound` que hay que cotejar
con su secuencia. El verificador individual mantiene esos avisos.

Para una serie completa de la misma instancia del dext, guardar todos
los ficheros en orden, desde la secuencia 1 hasta una parada limpia.

```sh
python3 scripts/check-dext-lifetimes.py --block-size 512 /ruta/a/trazas/trace-*.log
```

En los 44 ficheros del target en memoria se verificaron 67.349 recepciones
y 67.349 finalizaciones, sin huecos ni duplicados. Hubo 106 lecturas o
escrituras con resultado de error en el conjunto con fallos inyectados.
Las órdenes de bloque registradas con éxito concordaron en longitud de
CDB, solicitud y finalización. Los hashes de los ficheros de traza
coincidieron en los dos equipos. La traza comprueba los eventos del dext.
La comprobación de contenido se hizo por separado.

## Almacenamiento físico

El descubrimiento confirmó el portal y el nombre de la LUN de prueba.
Se cotejaron 33.554.432 bloques de 512 bytes, la identificación VPD y
el número de serie con el registro del sistema. Con el mismo ISID, un
nuevo login cerró la conexión previa y la nueva sesión siguió leyendo.

En la primera prueba del daemon en solo lectura el sistema denegó las
reconexiones TCP por política de red. El contador de escrituras quedó a
cero. La parada intentó desmontar y luego montar un disco sin particiones
ni volúmenes montados, con dos esperas de 60 s. El ensayo se interrumpió.
Queda pendiente validar el reset y las escrituras sobre la LUN exclusiva.
