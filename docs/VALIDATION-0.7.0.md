# Validación para la 0.7.0

Pruebas del 29 de diciembre de 2026 en Apple Silicon con macOS 27.3.1, la
extensión 48, que no cambia, y el daemon 0.7.0 firmado. El código del daemon es
el de la 0.6.0: sirven también sus [pruebas](VALIDATION-0.6.0.md) con el NAS.

## Targets

Cada uno en una máquina virtual: buscar, conectar, montar APFS, reiniciar el
target durante escrituras, comprobar 48 archivos o más y el volumen, desconectar,
conectar y volver a comprobar.

| Target | Lo usan | CHAP mutuo | Resultado |
|---|---|---|---|
| Linux LIO, núcleo 7.0 | Muchos NAS con Linux | Con y sin él | Íntegro |
| tgt | Servidores Linux | Sin él | Íntegro |
| FreeBSD 15.1 `ctld` | TrueNAS CORE | Con él | Íntegro |

Los cuatro discos conectados a la vez funcionan. Al reiniciar LIO, dos o tres
archivos que se estaban escribiendo recibieron un error de escritura en tres de
las cuatro pasadas de esta versión; ninguno de los ya sincronizados se perdió.

Probar el mismo motor no es probar el NAS: de fabricante solo se ha usado un
modelo de ASUSTOR.

## App

Las ventanas se prueban con datos inventados: aviso de versión nueva, sin
conexión y ajustes. La consulta de versiones se hizo también contra GitHub, y el
archivo de diagnóstico se prueba con registros de ejemplo.

## Sin probar

Synology, QNAP y TrueNAS como producto, macOS 15 y 26, activar "Conectar al
iniciar sesión" desde la app instalada, el NAS reiniciado durante escrituras y
varios días de uso.
