# Validación para la 1.2.0

Pruebas del 31 de diciembre de 2026 en Apple Silicon con macOS 27.3.1. Añade
varios caminos de red por disco, la elección de interfaz, la instalación de
actualizaciones desde la app y la vuelta de un disco que macOS retiró durante un
corte largo. La extensión sigue siendo la 48.

## Con el driver real

Escritura continua con `F_FULLFSYNC`. Cada fichero se vuelve a leer y se compara,
y el volumen se comprueba con `diskutil verifyVolume` donde se indica.

| Prueba | Resultado |
|---|---|
| Dos caminos a un target en memoria, 7 cortes de uno o de los dos en 75 s | Ningún error; ficheros y volumen correctos |
| Uno de los dos caminos deja de responder | La escritura se para entre 5 y 6 s y sigue por el otro |
| Uno de los dos caminos se cierra | La escritura no se para más de 0,1 s |
| Dos caminos al ASUSTOR, uno por un intermediario que se corta | Ningún error; el camino vuelve solo |
| Corte de 17 y de 25 min con el volumen montado, con el daemon 1.1.0 | macOS conserva el disco, que vuelve solo |
| Actualizar con un disco en uso | No cambia nada y lo dice |
| Actualizar de la 1.0.0 a la 1.1.0 publicada, 4 veces | Descarga, comprueba, cambia la app y la abre |
| Lo que hace la versión nueva al abrirse | Conecta los discos que lo estaban, con sus datos |

La actualización se probó con el código de la 1.2.0 dentro de un programa de
prueba, sobre una copia de la app en otra carpeta. En un intento anterior la app
cambió, pero la nueva no se abrió sola, y no se encontró la causa. Desde
entonces se insiste hasta diez veces, y las cuatro pruebas de la tabla son
posteriores a ese fallo; tres de ellas ya con la insistencia.

Las velocidades están en [BENCHMARKS.md](BENCHMARKS.md).

Ensayo de resistencia de 18 minutos con dos caminos por disco y cinco discos a la
vez: ASUSTOR y, en máquinas virtuales, TrueNAS, LIO, tgt y FreeBSD `ctld`.
Escribió 914 ficheros (14 GiB) con 13 cortes de red, 4 apagones de TrueNAS y 3
paradas del daemon: ningún error, y todos los ficheros correctos.

Este ensayo, las velocidades y los cortes con el ASUSTOR se hicieron con una
compilación anterior a los últimos arreglos (un vaciado lento ya no cuenta como
un camino mudo, y el grupo de portales puede cambiar). La prueba de cortes con el
target en memoria se repitió con la versión publicada.

## Sin driver

- Las ocho baterías de `scripts/run-tests.sh`.
- Una escritura que un camino entrega tarde no pisa otra más nueva enviada por
  otro. La prueba falla si se quita la protección.
- Un target que se reinicia mientras entra un camino: se repite lo que no estaba
  guardado. Antes de publicar se encontró aquí una pérdida de datos, corregida.
- Un target que solo admite una sesión: el segundo camino se intenta cada vez
  menos, y el disco sigue por el primero.
- La actualización rechaza una imagen o una app alteradas, otra identidad y una
  versión que no es la ofrecida.

## Sin probar

- La actualización que cambia también la extensión: la 1.1.0 y la 1.2.0 llevan la
  misma.
- La actualización con **Connect at login** activado, en la app instalada.
- La vuelta de un disco retirado por macOS, con el driver real: en los dos cortes
  largos macOS no lo retiró. Sí se prueba con el driver simulado.
- Dos caminos por dos redes distintas: el equipo de pruebas solo tiene una, y los
  dos iban por ella.
- Synology y QNAP, y un corte de corriente de un NAS físico.
- 72 horas seguidas.

## Prueba larga: 23 horas, parada por un fallo del propio montaje

Prevista para 72 horas con cinco discos, todos con dos rutas. Se paró a las 23:
macOS dejó de permitir el acceso a la red local a un proceso auxiliar de la prueba
(el que hacía de segunda ruta hacia el NAS físico) y la prueba agotó los 10 minutos
que espera a que vuelva una ruta. El disco siguió funcionando por la otra.

- 20.495 ficheros y 320 GiB escritos, 0 errores.
- 34 cortes de red, 11 apagones de un NAS virtual y 5 reinicios del daemon.
- Última relectura completa a las 20 horas, sin diferencias. Al final no hubo otra;
  `diskutil verifyVolume` dio por buenos los cinco volúmenes.

La prueba de 72 horas se repetirá con la 1.3.0.
