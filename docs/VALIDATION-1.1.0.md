# Validación para la 1.1.0

Pruebas del 31 de diciembre de 2026 en Apple Silicon con macOS 27.3.1. Cambia la
ventana de la app. La extensión sigue siendo la 48. En el daemon solo cambia una
cosa: `disks.json` guarda también el tamaño de cada disco.

## Con el driver real

La ventana de la app, con un target en memoria de este mismo equipo y el daemon
firmado que se publica:

| Prueba | Resultado |
|---|---|
| Buscar, añadir, conectar, escribir 20 MB y desconectar | Correcto |
| Pulsar Intro o Escape en los tres diálogos de confirmación, en inglés y español | Cancela y no cambia nada |
| Permitir la escritura con su botón y conectar | Se puede escribir |
| Otro disco más grande en la misma dirección | Se conecta en solo lectura y pide atención |
| Desconectarlo y abrir sus detalles | Muestra el tamaño de antes y el de ahora |
| Aceptarlo con su botón y conectar | Se puede escribir otra vez |
| Un target que no responde | Lo dice, lo sigue intentando y se puede parar |

## Sin driver

- Las ocho baterías de `scripts/run-tests.sh`. La de las ventanas dibuja ahora 26
  estados en inglés y español, y comprueba los textos principales.
- El panel de detalles, en claro y oscuro, tal como lo compone la pantalla.
- Un `disks.json` de la 1.0.0 se lee igual; los tamaños se añaden al conectar.

## Sin probar

- La ventana en un macOS anterior al 27.3.1.
- El uso con VoiceOver de principio a fin: solo se han comprobado los nombres de
  los controles.
- Lo que ya quedaba sin probar en la [1.0.0](VALIDATION-1.0.0.md). La prueba de
  resistencia de 15 horas se hizo con el daemon 1.0.0 y no se ha repetido.
