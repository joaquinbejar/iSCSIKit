# Validación para la 1.0.0

Pruebas del 29 al 31 de diciembre de 2026 en Apple Silicon con macOS 27.3.1, la
extensión 48, que no cambia, y el daemon 1.0.0 firmado que se publica.

## Prueba de resistencia

Cinco discos a la vez: un NAS físico ASUSTOR y, en máquinas virtuales, TrueNAS
25.10 con CHAP, Linux LIO, tgt y FreeBSD `ctld`. En cada uno se escriben archivos
sin parar y se sincronizan. Tras cada uno se relee del target otro de los 30
últimos, al azar, y se compara su SHA-256.
Entre medias hay cortes y paradas del daemon (`Tests/endurance/endurance.py`).

Estaba prevista para 72 horas y **se paró a mano a las 15**, sin ningún error:

| | |
|---|---|
| Archivos de 16 MiB escritos y sincronizados | Más de 12 500, 195 GiB |
| Errores de escritura o de datos | 0 |
| Cortes de red de 1 a 90 s | 20 |
| Reinicios en seco de la máquina de LIO y tgt | 7 |
| Paradas del daemon, comprobando después los 30 últimos archivos de cada disco | 3 |
| Memoria del daemon | De 113 a 145 MiB, sin crecer |

Al parar quedaban 150 archivos: todos completos y correctos, antes y después de
reiniciar el daemon, y `diskutil verifyVolume` sin errores en los cinco volúmenes.
Los cortes de red fueron en los cuatro targets virtuales; el NAS físico solo tuvo
las paradas del daemon.

## Lo que encontraron los dos intentos anteriores

1. **A las 8 horas, el daemon no quiso parar.** Un volumen estaba ocupado un
   momento porque su target iba lento, y desmontar se intentaba una sola vez.
   Ahora se intenta hasta tres veces más. No se perdió ningún dato.
2. **A las 13 horas, una aplicación recibió un error al guardar.** Un target tardó
   más de 30 segundos en sincronizar. macOS no repite esa orden si vence su plazo:
   da el error a la aplicación. Tampoco la repite si la respuesta es BUSY, UNIT
   ATTENTION, NOT READY o ABORTED COMMAND; solo con TASK SET FULL, unas tres
   veces. El daemon contesta ahora eso cuando una sincronización se queda sin
   terminar. Los errores reales del target llegan igual que antes.

| Sincronización atascada | Antes | 1.0.0 |
|---|---|---|
| 30 segundos | Error | Correcta a los 33 s |
| Dos veces seguidas, 60 segundos | | Correcta a los 63 s |

## Sin probar

- Más de 15 horas seguidas de uso.
- Cortar la corriente a un NAS físico, y Synology y QNAP como producto.
- Escribir en un macOS distinto del 27.3.1.
- Tras unos 15 minutos sin target, macOS retira el disco: hay que desconectar y
  conectar de nuevo.
