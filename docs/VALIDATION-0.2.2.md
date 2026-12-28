# Validación para la 0.2.2

Pruebas del 28 de diciembre de 2026 en Apple Silicon con macOS 27.3.1, la app
0.2.1 publicada (extensión 46) y una LUN exclusiva de 16 GiB en un NAS ASUSTOR.
La 0.2.2 no cambia el camino de E/S ni el código de la extensión, que solo pasa
a la compilación 47.

## Cortes de red durante escrituras

Seis hilos escribían archivos de 16 MiB con `fsync` y `F_FULLFSYNC`. Un
intermediario TCP dejaba de mover datos en ambos sentidos sin cerrar nada. Al
volver entregaba tarde lo que había retenido. No se desconectó ningún cable.

| Corte | Escrituras reanudadas tras volver | Archivos con error de E/S |
|---:|---:|---:|
| 5 s | 0,6 s | 0 |
| 15 s | 5,3 s | 0 |
| 5 s | 0,6 s | 0 |
| 30 s | 6,5 s | 0 |
| 60 s | 10,6 s | 2 |
| 150 s | 4,9 s | 2 |

El volumen siguió montado. Los 74 archivos sincronizados que se conservaban
coincidieron por SHA256 y `verifyVolume` devolvió 0, también después de
reconectar sin el intermediario. Los archivos con error estaban a medio
escribir: la aplicación recibió `EIO`.

## Suspensión durante escrituras

Una sola suspensión, de unos 49 minutos, con despertares parciales de pocos
segundos en los que la red a veces no estaba disponible. El daemon hizo 92
intentos de login fallidos seguidos y restableció la sesión al despertar del
todo. Las escrituras se reanudaron solas y el equipo no se reinició. Los 78
archivos conservados y el volumen eran correctos antes y después de reconectar.
Se recibieron y completaron 55.905 órdenes, sin vencimientos en el driver.

La prueba perdió los SHA256. Se comprobó la estructura interna de cada archivo,
que detecta bloques perdidos, a cero o cambiados de sitio dentro del archivo,
pero no una versión anterior completa.

## Desconectar sin NAS

En la 0.2.1, pedir la parada con un volumen montado y el NAS inaccesible se
rechazaba, pero macOS conservaba la petición de desmontaje y la cumplía al
volver la conexión: el volumen quedaba desmontado y el disco conectado. La
0.2.2 comprueba antes que el NAS responde y, si no, no toca el volumen.

Probado con la app 0.2.2 (extensión 47), pidiendo la parada 0,2 s y 15 s
después del corte: rechazada a los 10,2 s las dos veces, y al volver la
conexión el volumen seguía montado y admitía escrituras. Después, una parada
normal tardó 0,8 s. Otra con cuatro hilos escribiendo terminó sin tomar el NAS
por inaccesible.

## Problemas abiertos

* **Borrar un disco en un Mac con AppleRAID (macOS, no iSCSIKit).** Cada
  `diskutil eraseDisk` hizo que `storagekitd` intentara desmontar también el
  volumen RAID del equipo, un RAID 0 sobre tres espejos: 11 de 11 borrados,
  ocho de la LUN y tres de una imagen de disco local. El intento no depende,
  por tanto, del driver. El RAID estaba en uso y no llegó a desmontarse. Con
  la LUN montada, macOS lo intentó antes que con el volumen de la LUN, abandonó
  y el borrado falló con `-69877`. Con `diskutil unmountDisk` sobre la LUN
  antes, el borrado termina. No se probó con otros tipos de RAID ni con un
  disco USB. En un Mac así, conviene cerrar lo que use el RAID antes de borrar
  cualquier disco, y volver a montarlo si hace falta.
* **Corte durante el propio desmontaje.** Si la conexión cae después de que el
  daemon la compruebe y antes de que macOS termine de desmontar, el volumen
  todavía puede acabar desmontado con el disco conectado. Una segunda
  petición de parada lo retira.

## Sin probar

Reinicio del NAS, desconexión física del cable, suspensiones repetidas, otros
modelos de NAS y uso de varios días.
