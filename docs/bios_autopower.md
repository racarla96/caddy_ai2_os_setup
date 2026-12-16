# Encendido automático al dar corriente (LattePanda Alpha)

La BIOS de serie de la LattePanda Alpha **no** trae la opción de encender al recibir alimentación
(*Restore AC Power Loss* / *State After G3*). Para que el equipo arranque solo al dar el contacto del
coche hay que **flashear la BIOS con auto power-on** que publica LattePanda, y **la BIOS depende de la
placa** (procesador y revisión):

<https://github.com/LattePandaTeam/LattePanda-Win10-Software/tree/master/BIOS%20for%20LattePanda%20Alpha%26Delta>

| Carpeta | Placa |
|---|---|
| `Alpha m3-7y30` | Alpha 800 (m3-7Y30) |
| `Alpha m3-8100y` | Alpha 864 (m3-8100Y; ojo a la revisión KR300 / KR310) |
| `Alpha i5-8210y` | Alpha 864s (i5-8210Y) |

Antes de nada, comprobar el procesador (`lscpu`, o la pantalla de la BIOS con **DEL**) y la versión de
BIOS que sale al arrancar (p. ej. `CDJQ-BS-7-S70KR310-...`), y usar **solo** la carpeta de esa placa.
Seguir el README / instrucciones de esa carpeta. A grandes rasgos (forum LattePanda, topic 314266):

1. Pendrive en FAT32 con etiqueta `WINPE` y los ficheros de la BIOS en la raíz.
2. Arrancar, **Esc/DEL** → *Boot Override* → `UEFI: Built-in EFI Shell`.
3. En `Shell>`: `fs1:` (o el que sea el USB), `ls`, y el comando de flasheo que indique la carpeta.
4. **No cortar la alimentación durante el flasheo.** Al terminar, apagar y desenchufar del todo.
5. Comprobar: quitar y dar corriente → debe arrancar sin pulsar el botón.

Después de flashear, la BIOS vuelve a valores por defecto: revisar fecha/hora, Secure Boot
**desactivado** (el kernel RT no está firmado) y el orden de arranque.

Alternativa sin flashear: pulso de ~1 s en los pines del botón de encendido de la placa
(optoacoplador/relé, o una salida del PLC).

## Estado por placa

Hay dos tipos de placa en el proyecto:

| Placa | BIOS de arranque visto | Equipo | BIOS auto power-on |
|---|---|---|---|
| Alpha 864s (i5-8210Y) | | por anotar | **Flasheada** (2026-12-16, carpeta `Alpha i5-8210y`) |
| Alpha 864 (m3-8100Y) | `CDJQ-BS-7-S70KR310-KF65B-310-B` (02/2022) | por anotar | Pendiente (carpeta `Alpha m3-8100y`, revisión KR310) |
