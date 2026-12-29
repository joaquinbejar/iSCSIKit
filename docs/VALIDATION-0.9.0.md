# Validación para la 0.9.0

Pruebas del 29 de diciembre de 2026 en Apple Silicon con macOS 27.3.1, la
extensión 48, que no cambia, y el daemon 0.9.0 firmado.

## El fallo que corrige

Un target con caché de escritura responde antes de guardar. Si se queda sin
corriente pierde lo que tenía en la caché, y al volver contesta que sí a la
siguiente orden de sincronizar, aunque ya no tenga nada que guardar. Hasta la
0.8.0, macOS recibía esa respuesta y daba los datos por seguros.

Un archivo de 200 MiB sobrescrito a trozos, como hace una base de datos. Se corta
la corriente al target, vuelve, `F_FULLFSYNC`, se corta otra vez y se compara:

| Target | Versión | Cortes tras escribir | Bloques escritos | Dados por seguros y perdidos |
|---|---|---|---|---|
| Linux LIO con caché | 0.8.0 | 4 | 1440 | 1280 |
| Linux LIO con caché | Candidata a la 0.9.0 | 4 | 1440 | 0 |
| TrueNAS 25.10.10, ZFS en espejo | 0.8.0 | 2 | | El volumen APFS quedó dañado |
| TrueNAS 25.10.10, ZFS en espejo | 0.9.0 | 3 | 1080 | 0 |

En uno de los tres cortes de TrueNAS, con 124 segundos de parada, `F_FULLFSYNC`
devolvió un error: venció el plazo que da macOS. Los datos estaban completos.

La candidata que se probó con LIO no tenía aún el arreglo de `WRITE SAME` de más
abajo; en lo demás es la 0.9.0.

## Cómo funciona

- El daemon guarda en memoria cada escritura respondida hasta que una orden de
  sincronizar la cubre. Al reconectar las repite todas, en orden donde se solapan
  y antes que cualquier otra cosa.
- Con 64 MiB pendientes pide él mismo una sincronización. Con 128 MiB, las
  órdenes nuevas esperan a que termine. No descarta nada para hacer sitio.
- Si el target está ocupado al repetir, insiste. Si rechaza una escritura, la
  siguiente sincronización falla y la aplicación lo sabe.
- La copia está en la memoria del daemon. No cubre que el target se quede sin
  corriente a la vez que el Mac, ni mientras el daemon no está en marcha.

Una prueba automática repite 400 secuencias al azar de escrituras,
sincronizaciones, cortes y reinicios con pérdida de caché, y comprueba que ninguna
sincronización correcta mienta. Sin la repetición, falla.

## TrueNAS

TrueNAS rechazaba el `WRITE SAME` sin datos con el que macOS libera espacio,
porque se le anunciaba como una escritura con datos. Corregido: ningún rechazo.

## Lo demás

| Prueba | Resultado |
|---|---|
| Reiniciar el servicio del target durante escrituras: LIO, tgt, `ctld` y TrueNAS, con CHAP y CHAP mutuo | Ningún archivo con error |
| NAS físico, 11 cortes de red de 1 a 17 s durante escrituras | Ningún archivo con error |
| Matar el daemon durante escrituras | 2 archivos con error; los sincronizados, intactos |
| LUN de solo lectura en TrueNAS | Se monta en solo lectura |
| NAS físico, velocidad frente a la 0.8.0 | En el mismo rango: escribe de 240 a 311 MiB/s y lee de 575 a 696 |

## Sin probar

- Cortar la corriente a un NAS físico, y Synology y QNAP como producto.
- Varios días de uso seguido.
- Tras unos 15 minutos sin target, la sesión volvió y las escrituras pendientes
  se repitieron, pero macOS ya había retirado el disco: hay que desconectar y
  conectar de nuevo.
