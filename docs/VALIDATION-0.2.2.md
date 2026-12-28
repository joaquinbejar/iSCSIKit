# Validación para la 0.2.2

Pruebas del 28 de diciembre de 2026 en Apple Silicon con macOS 27.3.1, la app
0.2.1 publicada (extensión 46) y una LUN exclusiva de 16 GiB en un NAS ASUSTOR.
La 0.2.2 no cambia el camino de E/S ni la extensión.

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

## Problemas abiertos

* **Borrar un disco en un Mac con AppleRAID.** Al ejecutar `diskutil eraseDisk`
  sobre la LUN, `storagekitd` intentó desmontar también el volumen RAID del
  equipo, que no tiene relación con ella. Como estaba en uso, el borrado
  falló con `-69877`, tres de tres veces con el volumen de la LUN montado. Con
  `diskutil unmountDisk` antes, el borrado terminó, aunque el intento sobre el
  RAID se repitió. El RAID no sufrió cambios. Con una imagen de disco no
  ocurrió. No se conoce la causa. Hasta entonces, no conviene borrar discos
  iSCSI en un Mac con un volumen AppleRAID.
* **Desconectar sin NAS.** Con un volumen montado y el NAS inaccesible, el
  daemon rechaza la parada. Al volver la conexión el volumen quedó desmontado
  y el disco conectado. Una segunda petición lo retiró en 2 s.

## Sin probar

Reinicio del NAS, desconexión física del cable, suspensiones repetidas, otros
modelos de NAS y uso de varios días.
