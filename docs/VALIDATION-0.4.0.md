# Validación para la 0.4.0

Pruebas del 29 de diciembre de 2026 en Apple Silicon con macOS 27.3.1, la app
0.4.0 instalada y notarizada y la extensión 48, que no cambia. Dos discos a la
vez: uno en memoria, en el mismo Mac, y una LUN exclusiva de 16 GiB en un NAS
ASUSTOR. Las órdenes se dieron por el mismo canal que usa la app.

| Prueba | Resultado |
|---|---|
| Un target apagado al arrancar | El otro se conecta; el apagado entra solo al volver |
| Desconectar y conectar el disco en memoria 5 veces mientras se escribe en el NAS | Sin errores de escritura; pausa máxima de 0,4 s |
| Desconectar con un archivo abierto | Rechazado; el disco sigue conectado y se puede reintentar |
| Matar el daemon durante las escrituras | Los dos discos siguen, cada uno en su sitio; fallan con `EIO` los 2 archivos en curso |
| Comprobación posterior | 48 archivos sincronizados coinciden por SHA256; `verifyVolume` correcto |
| Desconectar uno y reiniciar el daemon | Sigue desconectado; el otro se conecta |

Las pruebas sin driver cubren además: perder el registro de posiciones, un
disco de otro daemon que sigue en uso, y una parada rechazada.

## Sin probar

Los botones de la ventana en la app instalada, más de dos discos a la vez y
otros modelos de NAS.
