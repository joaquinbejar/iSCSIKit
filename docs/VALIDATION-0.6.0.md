# Validación para la 0.6.0

Pruebas del 29 de diciembre de 2026 en Apple Silicon con macOS 27.3.1, la
extensión 48, que no cambia, y el daemon 0.6.0 firmado.

| Prueba | Resultado |
|---|---|
| Escribir y leer 256 MiB en el NAS y comparar con los contadores | 257,1 MiB escritos (con los metadatos de APFS) y 256,0 leídos |
| 11 cortes de red de 1 a 17 s durante escrituras | Se reanudan solas; 74 archivos sincronizados y el volumen, íntegros |
| Daemon muerto a mitad de escrituras, reinicio y solo lectura | Íntegros |
| NAS y un disco en memoria a la vez: desconectar uno mientras el otro escribe | Correcto |
| Linux LIO 7.0 y tgt, en una máquina virtual: buscar, conectar, APFS y reiniciar el target durante escrituras | Se reanudan sin errores; 48 archivos sincronizados y el volumen de cada uno, íntegros |
| LIO con CHAP mutuo | Conecta; con la segunda contraseña mal, se rechaza al target |
| Tres discos conectados a la vez | Correcto |
| Velocidad frente a la 0.5.0, 6 pasadas alternas de cada una | En el mismo rango: el NAS varía más que la diferencia |

En algunos cortes de unos 15 segundos, y al matar el daemon, dos archivos que se
estaban escribiendo recibieron un error de escritura. Ninguno de los ya
sincronizados se perdió.

LIO destapó un fallo de libiscsi: leía el relleno de una respuesta como datos, y el
CHAP mutuo fallaba según la longitud del nombre de usuario. Está corregido, y el
target falso envía ahora relleno distinto de cero en todas las pruebas.

libiscsi va ahora incluida, con dos correcciones (`Daemon/Sources/CLibISCSI`). Las
pruebas del daemon se ejecutan con AddressSanitizer, también en ella: 36
congelaciones de un target falso bajo carga, de 0,3 a 6,2 segundos, sin errores
de memoria. Antes del cambio, 6 de 24 ejecuciones acababan en uno.

`Tests/Window` dibuja la ventana de actividad con datos inventados.

## Sin probar

La ventana de actividad con un disco real, macOS 15 y 26, activar "Conectar al
iniciar sesión" desde la app instalada, el NAS reiniciado durante escrituras, varios
días de uso y otros modelos de NAS.
