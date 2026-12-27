# Plan: ciclo de vida de las tareas

Aprobado el 2026-12-27. Los cambios 1 a 12 están implementados. La build 44
mantiene el protocolo 3 y admite hasta 1 MiB por tarea con E/S por software.
Las [pruebas con el driver](VALIDATION-44.md) se documentan aparte.
Para las pruebas locales sin red, ejecutar `scripts/run-tests.sh`.
Los números 5.x remiten a `docs/STATUS-2026-12-27.md`.

## Reglas que debe cumplir el diseño

1. Cada tarea aceptada se finaliza **exactamente una vez**, y solo el dext lo decide.
2. Un slot no se reutiliza hasta que `ParallelTaskCompletion` ha retornado.
3. Una respuesta solo vale si coinciden `clientEpoch`, `targetID`, `taskID` y `seq`.
4. Toda tarea tiene plazo. Al vencer se **decide** su final, aunque el daemon no responda. Se **ejecuta** en ese momento si está en `pending` o `inFlight`; si una llamada nuestra al kernel la tiene ocupada (`admitting`, `dequeuing`), cuando esa llamada retorna.
5. Una escritura dada por fallida puede ejecutarse todavía en el NAS, pero **nunca después de una orden posterior**. Ver «Escrituras de resultado incierto».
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

## Escrituras de resultado incierto

Finalizar una tarea exactamente una vez en el Mac no dice cuántas veces la ejecuta el NAS: puede ser cero o una, y puede ocurrir después de haber dado el error. Eso no se puede evitar desde el iniciador si el NAS no responde. Lo que se garantiza es el orden:

1. Una orden enviada no se reenvía nunca.
2. Perdida una orden, no sale ninguna más hacia ese target hasta completar un login nuevo.
3. La conexión anterior se corta con RST (`SO_LINGER` a cero y `disconnectx`): lo que quedaba en el buffer de envío se descarta, también si el proceso muere.
4. El login repite el ISID, así que un target conforme elimina la sesión anterior.
5. Con `allowWrites`, tras cada login se envía LOGICAL UNIT RESET y se exige su confirmación antes de servir nada. Si el target no la da, el login falla y no se escribe.
6. Si vence una escritura ya entregada al daemon, el dext lo desconecta y falla sus tareas. Solo admite otro daemon cuando el proceso anterior desaparece. El nuevo empieza por los pasos 4 y 5. Una tarea que vence antes de ser entregada se cierra sin desconectar al daemon.

El reset termina las órdenes de **todos** los iniciadores: la LUN no puede ser compartida.
El paso 5 depende de que el NAS cumpla lo que confirma. En el ASUSTOR está sin comprobar.

No se retiene el error hasta el nuevo login: no añade nada al orden, y un NAS caído haría que el dext desconectara al daemon que sirve a todos los demás.

## Muerte del daemon

Las tareas que el daemon no llegó a recoger esperan al siguiente hasta 40 s, o hasta su plazo. Las que tenía fallan con un estado que el kernel reintenta, y el reintento espera igual. Pasados los 40 s el disco se da por perdido y todo falla en el acto.

## Plazos

- El kernel no vigila por su cuenta las tareas de un controlador de usuario (comprobado en el kernelcache de 27.3), así que no hay un plazo suyo que venza antes que el nuestro. El evento `SlotReserved` registra el que pide.
- El daemon responde en el plazo del kernel. El dext interviene 10 s después, porque hacerlo en una escritura supone desconectar al daemon, y este revisa sus plazos una vez por segundo.
- El plazo viaja como instante absoluto de `CLOCK_UPTIME_RAW`.
- `WakeAtTime` habilita el temporizador. Si lo rechaza, la propia cola espera un segundo y revisa; queda contado y registrado.

## Retirada de un target

`free -> claimed -> published -> removing -> free`, o `stuck` si el vaciado no acaba en 30 s o la retirada falla. Un id en `stuck` no admite tareas ni se reutiliza, tampoco para la misma LUN; solo otra retirada con éxito lo libera.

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

**`TargetTable` y `DeadlineTicker`** (C++): retirada fallida, reutilización del id, creación fallida y temporizador rechazado.

**`check-trace.py`:** exige cada paso una sola vez, en un orden posible, y las marcas de inicio y fin de captura (`--no-end` para un daemon vivo o matado). Trazas fijas correcta, con paso ausente, con finalización doble, con `STUCK` y con eventos perdidos. Solo la primera sale con cero. `--allow-failures` acepta además fallos registrados y bien cerrados, para la inyección de fallos.

**Pruebas de integración.** Las pruebas locales no cargan DriverKit ni abren conexiones. Las sesiones con libiscsi y las pruebas de volumen se ejecutan en el equipo de pruebas. Hay que validar por separado el comportamiento del almacenamiento físico.
