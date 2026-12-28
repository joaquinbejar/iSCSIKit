# Validación para la 0.3.0

Pruebas del 28 de diciembre de 2026 en Apple Silicon con macOS 27.3.1, la
extensión 47 y una LUN exclusiva de 16 GiB en un NAS ASUSTOR. El daemon era el
de la rama, firmado y sin instalar. Un programa firmado como la app ejecutó su
mismo código de lista de targets y Llavero, sobre archivos propios.

| Prueba | Resultado |
|---|---|
| Mover al Llavero una contraseña guardada por la 0.2.2 | No queda en los archivos ni en el log; la LUN sigue admitiendo escrituras |
| CHAP: login sin contraseña y con una equivocada | El NAS los rechaza |
| CHAP: login con la contraseña del Llavero | Correcto; 8 MiB escritos y verificados |
| CHAP: nuevo login tras un corte de red simulado de 14 s | Correcto, sin intervención |
| Otra identidad registrada para esa LUN | Escritura rechazada con `EIO`; nada llegó a la LUN |
| Aceptar el disco | Vuelve a admitir escrituras |
| Escritura desactivada en la LUN y activada en el archivo | Rechazada con `EIO` |
| Quitar el target | Su contraseña desaparece del Llavero |

El CHAP mutuo solo se probó contra el target de pruebas local, igual que el
rechazo de un target que no demuestra conocer su contraseña.

## Sin probar

Los botones de la ventana en la app instalada, el agente de inicio de sesión
leyendo el Llavero, una LUN sustituida o ampliada de verdad en el NAS, CHAP
mutuo con un NAS y otros modelos de NAS.
