# Validación para la 0.5.0

Pruebas del 29 de diciembre de 2026 en Apple Silicon con macOS 27.3.1, la app
0.5.0 instalada y notarizada y la extensión 48, que no cambia.

| Prueba | Resultado |
|---|---|
| Buscar los targets de un NAS ASUSTOR con el daemon instalado | Los encuentra todos |
| Listar los LUN de un target del NAS | Modelo y tamaño correctos |
| Una dirección que nadie tiene | Aviso a los 5 s |
| Añadir un disco en memoria con el asistente y conectarlo y desconectarlo con sus botones, 3 veces | El volumen aparece y se retira; el daemon termina solo |
| Conectar todos y Desconectar todos | Correcto |
| NAS, un disco: daemon muerto a mitad de escrituras, reinicio y solo lectura | Archivos sincronizados y volumen íntegros |
| NAS y un disco en memoria a la vez: desconectar uno mientras el otro escribe | Correcto; pausa máxima de 2,6 s |
| NAS: 11 cortes de red de 1 a 17 s durante escrituras | Se reanudan solas; 74 archivos sincronizados y el volumen, íntegros |

En dos de los cortes, de 14 y 15 segundos, cinco archivos que se estaban
escribiendo recibieron un error de escritura. Ninguno de los que ya estaban
sincronizados se perdió.

Los botones se pulsaron desde un programa de prueba con las mismas ventanas y
el daemon y el driver instalados, no en la propia app.

`Tests/Window` usa el asistente en español y en inglés contra targets falsos:
contraseña incorrecta y correcta, LUN repetido, dirección `iscsi://` completa y
NAS apagado. `Tests/Translations` comprueba que no falta ninguna traducción.

Fallos encontrados y corregidos en estas pruebas:

- El NAS responde a la primera orden de cada sesión con UNIT ATTENTION, y sus
  LUN no aparecían.
- Con todo desconectado y sin otros discos SCSI en el Mac, el daemon no podía
  detenerse. Afectaba también a la 0.4.0.
- Desconectar un disco podía rechazarse si otro aparecía o desaparecía en ese
  instante. Ahora se vuelve a mirar durante 3 segundos.
- El daemon se caía si el NAS volvía de un corte justo cuando vencía el plazo de
  5 segundos del login: libiscsi liberaba la respuesta que estaba procesando.
  Lo descubrió el corte de 15 segundos y se reprodujo con AddressSanitizer.
  Ya no se usan los plazos de libiscsi, sino los propios. Afectaba también a las
  versiones anteriores.
- Si en la dirección escrita respondía algo que no es iSCSI, el proceso que
  busca los targets se caía. Las funciones síncronas de libiscsi dejan una
  referencia a memoria ya liberada cuando se corta la conexión, y el daemon las
  usaba también después de cada login. Ya no se usa ninguna. No se ha visto
  fallar al daemon por esto. Una prueba corta la conexión en cada punto del
  login y otra usa servidores que no son iSCSI.

## Sin probar

«Conectar al iniciar sesión» activado desde la app instalada, CHAP mutuo con
un NAS real y otros modelos de NAS.

Queda un caso raro en libiscsi: si la conexión se rompe justo cuando envía una
orden desde dentro de una respuesta, puede liberar memoria que aún usa. No se ha
visto fallar. Se corregirá con una copia propia de la biblioteca.
