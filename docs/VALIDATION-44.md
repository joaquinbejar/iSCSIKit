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

## Pruebas posteriores de cierre

Se mantuvo la extensión 44 activa y se ejecutaron los daemons firmados
de las revisiones `348aba0` y `12aeb94`. Estas pruebas usan también
un target en memoria. Se amplió a 3 GiB para la prueba de tres volúmenes.

* En APFS había dos volúmenes montados y otro desmontado. Con un archivo
  abierto, el daemon rechazó la parada en 1,19 s. Se conservó el conjunto
  de montajes. Al cerrar el archivo, la retirada terminó en 0,8 s. Tras
  reconectar se verificaron los datos de ambos volúmenes y pasó la
  comprobación del sistema de archivos del volumen principal.
* Se cerró el target de un disco vacío de 512 MiB y se comprobó el error de
  red en el log. El daemon atendió la señal de parada en 0,14 s y el disco
  desapareció del registro sin llamar a `diskutil` para montar ni desmontar.
* Se comprobó en el equipo de pruebas que la consulta de actividad de la
  app distinguía un controlador libre de otro con el daemon y un disco.
  Las decisiones de espera y rechazo se probaron con dobles. No se
  instaló ni se eliminó un agente real de inicio de sesión.
* En otro formato APFS se escribieron doce archivos con huecos y zonas
  solapadas dentro de cada archivo. Doce hilos hicieron 528 escrituras
  entre 1 y 2.097.153 bytes, con lecturas intercaladas. Un modelo en RAM
  dio el SHA256 esperado de cada archivo. Se cotejaron unos 192 MiB al
  terminar y después de retirar, reconectar y remontar el disco.
* Se mantuvieron estos doce archivos mientras se repetía la carga de
  ocho escritores con cada uno de los cinco fallos, dos muertes del
  daemon y una pausa de 75 s. Las ocho veces se verificaron los veinte
  archivos tras reconectar y remontar. Las ocho comprobaciones de APFS
  terminaron con código 0. Durante la pausa el contador de escrituras
  del volumen de datos de arranque avanzó 1.855.488 bytes entre las
  muestras de la prueba. Las 42 consultas a `launchd` de ese intervalo
  respondieron en 31 ms o menos.

## Escrituras pequeñas y parada durante un fallo

En un volumen APFS de 512 MiB se clonaron ocho archivos de 8 MiB con
`clonefile` y se reescribieron los originales en paralelo, por bloques
aleatorios de 4 KiB. Se repitió con otros ocho archivos y dos pasadas
con contenido distinto, la segunda en orden inverso. Cada hilo leyó de
inmediato uno de cada 128 bloques y acabó con `fsync` y `F_FULLFSYNC`.

| Pasadas | Escrituras de la prueba | Solicitudes de escritura del volumen | Tiempo hasta sincronizar |
|---|---:|---:|---:|
| Una | 16.384 | 8.522 | 1,194 s |
| Dos | 32.768 | 17.130 | 2,075 s |

Las solicitudes son incrementos del contador de `AppleAPFSVolume`
entre muestras. Incluyen actividad ajena a los hilos de prueba dentro
del mismo volumen. El segundo incremento supera las 10.279 solicitudes
observadas durante el bloqueo antiguo. Un contador acumulado no mide
el número de buffers ocupados simultáneamente. Se comprobaron los
SHA256 de los originales y de los clones después de reconectar.

Después, con los 32 archivos todavía en el disco, el target en memoria
dejó de contestar al recibir una escritura de 1 MiB. Se envió `SIGTERM`
al daemon con esa escritura pendiente y el archivo abierto. La escritura
y la sincronización terminaron a los 10,77 s. El daemon rechazó la
parada, siguió atendiendo el disco y lo retiró en 0,61 s al repetir la
señal con el archivo cerrado. Los 33 archivos coincidieron tras otro
montaje y `diskutil verifyVolume` devolvió código 0.

## Pérdida de respuesta y varios intentos de login fallidos

Se abrió el daemon firmado de `12aeb94` con LaunchServices. En otro
volumen APFS de 512 MiB se simuló la caída del target en memoria.
Un intermediario local esperó la respuesta de éxito a una orden de
1 MiB, cortó la conexión antes de entregarla al iniciador y rechazó
los nuevos logins durante 15 o 60 s. En cada reconexión se observó
la confirmación del reset. No se interrumpió la red del equipo.

| Operación | Corte | Logins rechazados | Hasta verificar los 64 MiB |
|---|---:|---:|---:|
| Escritura | 15 s | 4 | 18,38 s |
| Escritura | 60 s | 7 | 66,58 s |
| Lectura | 60 s | 7 | 66,22 s |

En el corte largo de escritura, el daemon dio por incierto el resultado
de una orden y vencieron otras siete sin salir. En el de lectura vencieron
ocho órdenes enviadas. En ambos casos se registraron nuevas peticiones
con las mismas operaciones, direcciones y longitudes tras las respectivas
finalizaciones. Las nuevas peticiones terminaron con éxito. Por ejemplo,
la escritura 202.155 falló a los 60,30 s y la 202.168 terminó con
1.048.576 bytes transferidos a los 66,32 s desde la primera recepción.

En los tres casos se retiró y volvió a conectar el disco. Pasaron
`verifyVolume` y la comparación de SHA256 de los 64 MiB y de otros
16 MiB sincronizados antes de la serie. En los dos cortes largos se
observó un hilo de `launchd` en espera no interrumpible. Las 66 consultas
a `launchd` respondieron en 32 ms o menos. El contador de bytes escritos
en el volumen de datos del sistema aumentó en ambos intervalos.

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

Al ampliar la serie hasta 63 ficheros, incluidos el primer ensayo en
solo lectura sobre almacenamiento físico y los ensayos de cierre, se
contabilizaron 116.935 recepciones y otras tantas finalizaciones, sin
huecos ni duplicados. Hubo 38 vencimientos y 27 avisos tardíos con la
misma secuencia e identificador de tarea que un vencimiento anterior.
Las diez tareas abiertas al terminar una de las trazas de pausa pasaron
al proceso siguiente. Cada una tuvo una extracción, una respuesta y una
finalización. El verificador individual mantiene ese fichero como
incompleto.

## Almacenamiento físico

El descubrimiento confirmó el portal y el nombre de la LUN de prueba.
Se cotejaron 33.554.432 bloques de 512 bytes, la identificación VPD y
el número de serie con el registro del sistema. Con el mismo ISID, un
nuevo login cerró la conexión previa y la nueva sesión siguió leyendo.

En la primera prueba del daemon en solo lectura el sistema denegó las
reconexiones TCP por política de red. El contador de escrituras quedó a
cero. La parada intentó desmontar y luego montar un disco sin particiones
ni volúmenes montados, con dos esperas de 60 s. El ensayo se interrumpió.

En el segundo ensayo se volvió a verificar la identidad, se observaron
24 lecturas y cero escrituras y el equipo denegó de nuevo la reconexión
TCP antes de enviar el SYN. Con el daemon de `12aeb94` la retirada del
disco vacío tardó 0,63 s. El registro de Red local no encontraba el
identificador de aplicación para el UUID del proceso de la sesión SSH.
Al abrir el daemon firmado con LaunchServices, el sistema identificó
su bundle y solicitó el permiso de Red local. Con el permiso concedido se
hicieron las pruebas de escritura que se describen a continuación.

## APFS sobre un NAS

Con el daemon firmado de `e515cb5`, la extensión 44 y una LUN exclusiva de
16 GiB en un NAS ASUSTOR. Antes de escribir se cotejaron capacidad y número
de serie, el NAS confirmó el LOGICAL UNIT RESET y la sesión en solo lectura
se mantuvo 70 s sin cortes ni escrituras.

| Prueba | Resultado observado |
|---|---|
| Formato APFS y ocho escritores de 8 MiB | SHA256 correcto |
| 1 GiB secuencial en ocho ficheros | 272 MiB/s al escribir con `F_FULLFSYNC`; 727 a 984 MiB/s al leer, en parte desde la caché del NAS |
| 16.384 escrituras aleatorias de 4 KiB sobre ficheros clonados | 1,96 s. Originales y clones correctos |
| Parada con un archivo abierto | Rechazada en 0,29 s. El disco siguió disponible |
| Muerte del daemon, reinicio a los 0,5 s y a los 11 s | Datos sincronizados y correctos |
| Daemon congelado 75 s | Datos correctos a los 85 s |
| Retirada, reconexión y montaje | 24 ficheros y `verifyVolume` correctos |
| Carga mixta de 4 minutos | 24 GiB escritos y 24 GiB leídos en ficheros grandes, más 722.000 ficheros pequeños, sin diferencias. 762.641 escrituras y cero errores |

El equipo no se reinició. Las consultas a `launchd` respondieron en 29 ms o
menos durante toda la sesión, incluida la repetición previa de los fallos
con el target en memoria. En esa repetición el target respondió `GOOD` a una
lectura y a una escritura de 1 MiB con un bloque de menos. El daemon
rechazó ambas respuestas y los ficheros quedaron correctos.

Las once trazas de esta sesión se añadieron a las 74 anteriores. En total
hubo 1.077.226 recepciones, 1.077.224 finalizaciones y dos rechazos: los dos
avisos descritos en el apartado siguiente, anteriores a `eb7350a`.

No se cortó la red ni se reinició el NAS durante una escritura. Tampoco se
probaron la suspensión del equipo, otros modelos de NAS ni periodos de días.

## Respuesta tardía al retirar un disco sin conexión

En este segundo ensayo y en la reproducción con el target en memoria,
el dext completó un `TEST UNIT READY` durante la retirada. Después el
daemon cerró la sesión y devolvió el fallo del mismo sondeo. El dext
rechazó esa respuesta. Las secuencias 117.000 y 117.062 tienen una sola
finalización cada una. Se mantiene el error `ResponseNotFound` en la
verificación de las 65 trazas. Los dos reintentos recibieron
`TargetRefused`. En conjunto fueron 117.063 recepciones, 117.061
finalizaciones y dos rechazos. Los 65 hashes de traza coincidieron.

La tanda posterior de escrituras pequeñas y parada con el archivo
abierto añadió cuatro trazas, 80.570 recepciones y 80.570 finalizaciones.
Las cuatro pasaron la verificación individual con errores de transporte
permitidos. Hubo dos fallos de lectura o escritura durante la tanda.
Los 69 hashes coincidieron. El verificador acumulado sigue señalando las
dos respuestas tardías anteriores, sin avisos nuevos.

Las tres pérdidas de respuesta con rechazos de login añadieron cinco
trazas y 8.288 tareas completas. En el conjunto de 74 ficheros hubo
205.921 recepciones, 205.919 finalizaciones y dos rechazos. Coincidieron
los 74 hashes. Persisten los dos avisos de retirada sin conexión.

El cambio de orden de `eb7350a` pasó la prueba con un sondeo en espera
y una lectura perdida usando libiscsi y el target en memoria. Repetida
con el dext y el daemon de `e515cb5`, la retirada tardó 0,17 s y no hubo
`ResponseNotFound`.

## Pruebas sin la extensión

En `d499f8a` pasaron 46 pruebas Swift de host, incluidas las de
desmontaje, cierre y escritura concurrente de trazas. En el equipo de
pruebas se ejecutaron los 13 casos de `LiveSessionTests` con libiscsi y
el target en memoria. Allí solo había Command Line Tools. Se compilaron
los mismos métodos de prueba con `swiftc` y un adaptador de aserciones
en lugar del ejecutor de XCTest.

Para cada grupo pasaron una ejecución normal, una con AddressSanitizer
y cinco con ThreadSanitizer, sin avisos. Esto no identifica la carrera
observada en una revisión anterior cuyo informe no se conservó.
