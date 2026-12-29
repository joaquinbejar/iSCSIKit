# Validación para la 0.8.0

> Esta versión puede dar por guardados datos que el NAS perdió al quedarse sin
> corriente. El límite de 25 segundos descrito abajo no bastaba. Corregido en la
> [0.9.0](VALIDATION-0.9.0.md).

Pruebas del 29 de diciembre de 2026 en Apple Silicon con macOS 27.3.1, la
extensión 48, que no cambia, y el daemon 0.8.0 firmado.

Hasta la 0.7.0, las órdenes en curso al perder la conexión se devolvían como
fallidas y macOS no siempre las reintentaba: algún archivo que se estaba
escribiendo recibía un error. Ahora se envían otra vez al reconectar.

| Prueba | 0.7.0 y anteriores | 0.8.0 |
|---|---|---|
| NAS, 11 cortes de red de 1 a 17 s durante escrituras | De 2 a 5 archivos con error por pasada | Ninguno |
| Reiniciar el target durante escrituras: LIO, LIO con CHAP mutuo, tgt y `ctld` | LIO: de 2 a 3 archivos en 3 de 4 pasadas | Ninguno |
| Matar el daemon durante escrituras | De 0 a 2 archivos con error | De 2 a 3: no mejora |

En todas, los archivos ya sincronizados y los volúmenes quedaron íntegros.

## Qué se repite

- Una sola vez, y antes que cualquier orden más nueva. El inicio de sesión ya
  ha terminado lo que el target tuviera pendiente de la sesión anterior.
- Lecturas, escrituras y `UNMAP`: ejecutarlas dos veces seguidas deja lo mismo.
- `SYNCHRONIZE CACHE`, solo si el target respondió hace menos de 25 segundos. Si
  ha podido reiniciarse, puede haber perdido lo que no había escrito, y la
  aplicación debe saberlo: recibe el error.
- Nada que haya agotado el plazo que da macOS.

## Sin probar

Synology, QNAP y TrueNAS como producto, macOS 15 y 26, activar "Conectar al
iniciar sesión" desde la app instalada, el NAS reiniciado durante escrituras y
varios días de uso.
