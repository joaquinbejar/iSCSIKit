# Plan: ciclo de vida de las tareas

Aprobado el 2026-12-27. Hechos los commits 1 a 3; el driver no cambia hasta el 5.
Pruebas: `scripts/run-tests.sh`.
Los números 5.x remiten a `docs/STATUS-2026-12-27.md`.

## Reglas que debe cumplir el diseño

1. Cada tarea aceptada se finaliza **exactamente una vez**, y solo el dext lo decide.
2. Un slot no se reutiliza hasta que `ParallelTaskCompletion` ha retornado.
3. Una respuesta solo vale si coinciden `clientEpoch`, `targetID`, `taskID` y `seq`.
4. Toda tarea tiene plazo. Al vencer, termina en error aunque el daemon no responda.
5. Una escritura caducada no puede llegar después al disco: antes de dar el error se invalida la sesión que la llevaba.
6. En la ruta de E/S no hay `SetProperties`, `fsync`, `print` ni reconexiones síncronas.

Estados: `free -> admitting -> pending -> dequeuing -> inFlight -> completing -> free`.
`dequeuing` cubre la copia de los datos fuera del cerrojo: hoy una desconexión puede liberarlos a mitad de copia. Si una tarea debe terminar en `admitting` o `dequeuing`, el motivo se anota y se aplica al salir de ese estado.
Desde `pending` o `inFlight`, el plazo, la desconexión del daemon y el aborto llevan a `completing`. El primero que hace la transición gana; los demás no hacen nada.

## Commits

| # | Cambio | Depende de | Corrige |
|---|---|---|---|
| 1 | `check-trace.py` estricto: cadena incompleta implica código de salida distinto de cero; trazas de ejemplo como prueba | | 5.11 |
| 2 | `makeResult` copia `datain` solo si el estado es GOOD; prueba unitaria | | 5.16 |
| 3 | `TaskTable`: máquina de estados en C++ sin DriverKit, con reloj inyectado, y sus pruebas. Nadie la usa todavía | | |
| 4 | Protocolo v2: `seq` y `clientEpoch` en la respuesta, y comprobación de versión al conectar | | 5.13 |
| 5 | El dext usa `TaskTable`; se eliminan `publishWriteProbe` y los `SetProperties` de la ruta de E/S. Las estadísticas se leen por el user client | 3, 4 | 5.1, 5.4, 5.8, 5.12 |
| 6 | Cliente y callback retenidos; aviso diferido hasta después de retornar | 5 | 5.7 |
| 7 | Daemon: sin reconexión automática de libiscsi. Se cancela todo, se cierra y se abre sesión nueva con el **mismo ISID**, fuera del callback y en una cola por sesión | 4 | 5.6, 5.14, 5.15 |
| 8 | Daemon: un fallo de `completeTask` se registra y se trata; no se descarta | 4, 7 | 5.17 |
| 9 | Plazo por tarea en el dext con `fTimeoutInMilliSec`; si es cero, un valor por defecto. Aviso al daemon para invalidar la sesión. Por decidir: cuánto se espera esa confirmación en una escritura si el daemon está vivo pero no responde (reglas 4 y 5) | 5, 7 | 5.2 |
| 10 | Abortos y resets devuelven `FUNCTION_REJECTED`; la cancelación real queda para después | 5 | 5.3 |
| 11 | Traza en cola propia, limitada y con descarte contado; sin `print` por tarea | 1 | 5.5 |
| 12 | Controlador por software y `UserCopyDataBuffer` en macOS 27.3 o posterior; ruta actual en versiones anteriores | 5 | posible origen del panic A |
| 13 | Documentación desfasada y borradores para Apple | | |

Los commits 4 a 6 cambian protocolo y dext: se publican juntos en una build. El 9 no debe activarse sin el 7, por la regla 5.

**Sobre el ISID.** libiscsi genera uno aleatorio en cada contexto, también al reconectar. El NAS ve entonces una sesión distinta y puede terminar de ejecutar las órdenes de la anterior. Repetir el ISID provoca el restablecimiento de sesión de iSCSI, que las anula. Hay que comprobar que el ASUSTOR lo respeta.

**Fuera de este plan:** retirar el disco cuando muere el daemon (5.9) y los anillos de memoria compartida. Lo segundo es rendimiento, no corrección.

## Pruebas deterministas

Se ejecutan en el Mac de desarrollo: sin cargar el driver, sin red y sin LUN. No hay esperas reales; el reloj y el orden de los eventos los fija la prueba.

**`TaskTable`** (C++, con AddressSanitizer y UBSan). El finalizador es un doble que cuenta llamadas.

| Caso | Resultado exigido |
|---|---|
| Respuesta normal | Una finalización; slot libre después |
| Respuesta duplicada | La segunda devuelve `NotFound` |
| Respuesta antes de que retorne la admisión | Se finaliza una vez, después de admitir |
| Mismo `taskID` reutilizado y respuesta atrasada | Rechazada por `seq`; la tarea nueva no se toca |
| `targetID` o `clientEpoch` distintos | Rechazada |
| Plazo y respuesta en ambos órdenes | Una finalización; gana el primero |
| Aviso perdido | El plazo la cierra con error |
| Daemon desconectado con tareas en cada estado | Todas cerradas una vez; `activeTaskIDs` a cero |
| Finalizador detenido en `completing` | El slot sigue visible y no se reutiliza |
| 64 slots ocupados y una tarea más | Rechazo inmediato; ninguna pérdida |

**Exploración exhaustiva.** Dos tareas y todos los órdenes posibles de admitir, avisar, desencolar, responder, duplicar, vencer, abortar y desconectar. Tras cada paso se comprueban las reglas 1 a 4.

**Daemon** (Swift, transporte simulado detrás de un protocolo):
- Error dentro del callback: la reconexión empieza cuando el callback ya ha retornado.
- Reconexión con comandos pendientes: cada uno se cierra una vez y **ninguno se reenvía**.
- `completeTask` falla: queda registrado y se trata.
- Una sesión bloqueada no detiene a otra.
- `CHECK CONDITION` en lectura: cero bytes de datos y sense correcto.

**`check-trace.py`:** trazas fijas correcta, con paso ausente, con finalización doble, con `STUCK` y con eventos perdidos. Solo la primera sale con cero. `--allow-failures` acepta además fallos registrados y bien cerrados, para la inyección de fallos.

**Lo que estas pruebas no cubren:** el puente de DriverKit, el comportamiento real de libiscsi con el NAS y APFS. Eso exige el StudioM4, con autorización expresa y en el orden de la sección 6 del informe.
