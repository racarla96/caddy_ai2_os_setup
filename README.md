# caddy_ai2_os_setup

Instalación reproducible del sistema operativo de los equipos x86 del **Caddy AI2**
(hoy dos LattePanda Alpha). Una rama por distribución de ROS 2: esta es **`jazzy`**
(Ubuntu Server 24.04). Para Lyrical se abrirá otra rama.

```
install.sh            aprovisionamiento por etapas (idempotente)
common.env            valores comunes (kernel RT, ROS, workspace)
hosts/<equipo>.env    lo propio de cada equipo (hostname, IP, serie de los USB-CAN)
secrets.env.example   WiFi -> copiar a secrets.env (no se sube)
kernel/SHA256SUMS     sumas de los .deb del kernel RT
pxe/                  instalar Ubuntu por red desde un portátil (sin USB)
docs/                 notas de hardware (BIOS con encendido automático)
```

## 1. Instalar Ubuntu Server 24.04

Con USB: grabar la ISO (`ubuntu-24.04.x-live-server-amd64.iso`) y arrancar con **F7** → `UEFI: <USB>`.

Sin USB, por red desde un portátil Ubuntu con cable directo al equipo:

```bash
bash pxe/serve.sh ~/ruta/ubuntu-24.04.5-live-server-amd64.iso eno1
```

En el equipo: BIOS (**DEL**) → *Network Stack* + *IPv4 PXE Support* (y poner la fecha: la pila de la
BIOS está gastada), luego **F7** → `UEFI: PXE IPv4`. El instalador descarga la ISO a RAM
(~2 min) y sale el asistente. Usuario `caddy_ai2`, marcar **OpenSSH server**, disco entero.
`Ctrl+C` en el portátil al terminar.

> Nota: el `grub.cfg` lleva `root=/dev/ram0`. Sin eso, con 8 GB de RAM la ISO no cabe
> (`wget: short write: No space left on device`).

### BIOS (una vez por placa)

- Fecha/hora correctas (la pila puede estar gastada) y **Secure Boot desactivado**.
- **Encendido automático al dar corriente:** la BIOS de serie no lo trae; hay que flashear la BIOS
  de LattePanda **específica de cada placa** (m3-7Y30, m3-8100Y, i5-8210Y). Ver
  [docs/bios_autopower.md](docs/bios_autopower.md).

## 2. Aprovisionar

En el equipo recién instalado (con internet, p. ej. por el mismo cable del portátil):

```bash
git clone -b jazzy https://github.com/racarla96/caddy_ai2_os_setup.git
cd caddy_ai2_os_setup
cp secrets.env.example secrets.env && nano secrets.env      # WiFi (opcional)
bash install.sh -H hosts/lattepanda-1.env base rt rtlimits ros
sudo reboot
```

| Etapa | Qué hace |
|---|---|
| `base` | `full-upgrade`, herramientas (git, can-utils, rt-tests…), zona horaria + NTP, hostname, sin suspensión |
| `red` | netplan `/etc/netplan/60-caddy-ai2.yaml`: cable con IP fija + WiFi opcional. Aplicar desde consola con `sudo netplan try` |
| `rt` | kernel **6.12.43-rt12** de [caddy_ai2_linux_rt_kernel](https://github.com/racarla96/caddy_ai2_linux_rt_kernel) (comprueba SHA256) |
| `rtfix` | (manual) dejar el kernel RT como predeterminado una vez comprobado y quitar el menú de GRUB (arranque directo; Esc lo muestra) |
| `rtlimits` | grupo `realtime`: rtprio 99 y memlock ilimitado |
| `ros` | ROS 2 Jazzy (ros-base, ros2_control, ros2_controllers, rosdep) |
| `ixxat` | driver SocketCAN de HMS para los IXXAT USB-to-CAN V2 (`ix_usb_can`, DKMS). No viene en ningún kernel |
| `can` | reglas udev `can_steer_drv` (1 Mbit) y `can_trac_drv` (125 kbit) por número de serie |
| `joy` | (manual, con `ssh -A`) mando Bluetooth: bluez, `hid_nintendo` al arrancar, grupo `input` (SDL lee `/dev/input/event*`) y clona/compila `caddy_ai2_ros2_teleop_joy` (privado). El emparejamiento es a mano una vez |
| `autostart` | (manual) servicio systemd `caddy-ai2`: espera a `can_steer_drv`/`can_trac_drv`, lanza `car.launch.py` con prioridad RT, se reinicia si cae. Con `AUTOSTART_JOY=yes` añade `caddy-ai2-joy` (mando), que arranca y para con el principal. Desactivado salvo `AUTOSTART_ENABLE=yes`. Logs: `journalctl -u caddy-ai2 -u caddy-ai2-joy` |
| `sbg` | SDK `sbgCom` de la IMU/GPS SBG IG-500N en `/usr/local` (con `-fPIC`, lo enlaza el plugin ros2_control), regla udev `/dev/sbg` (CP210x `10c4:ea60`, opcional por `SBG_SERIAL`), grupo `dialout` y recompila el paquete del sensor si el workspace ya existe |
| `ws` | clona el workspace con submódulos (HTTPS; remotos en `git@` para push con `ssh -A`), rosdep y `colcon build` |

### Kernel RT sin riesgo

El `.deb` no está firmado: **Secure Boot desactivado**. La etapa `rt` deja el kernel genérico de
Ubuntu como predeterminado y arranca el RT **solo una vez** (`grub-reboot`); si se cuelga, apagar
y encender vuelve al genérico. GRUB queda visible 5 s y sin `quiet splash` para ver dónde se para.
Si arranca bien:

```bash
uname -v                     # ... PREEMPT_RT ...
cat /sys/kernel/realtime     # 1
bash install.sh -H hosts/lattepanda-1.env rtfix
```

### Después del reinicio

```bash
bash install.sh -H hosts/lattepanda-1.env can     # muestra el serial de cada adaptador
nano hosts/lattepanda-1.env                       # CAN_STEER_SERIAL / CAN_TRAC_SERIAL
bash install.sh -H hosts/lattepanda-1.env can ws
```

Los logs quedan en `logs/`.

### IMU/GPS SBG IG-500N

En una instalación nueva va sola (la etapa `sbg` está antes de `ws`). En un equipo que ya
tiene el workspace, primero se actualiza y luego se instala el SDK (recompila el paquete):

```bash
bash install.sh -H hosts/lattepanda-1.env ws sbg
ls -l /dev/sbg                          # enlace al ttyUSB del CP210x de la SBG
```

`car.launch.py` la lanza en su propio controller_manager (`/sbg`); sin la SBG conectada
reintenta cada 2 s sin afectar a dirección ni tracción. Topics:
`/sbg/imu_sensor_broadcaster/imu` y `/sbg/gps_sensor_broadcaster/gps/fix`.

## Equipos

| Fichero | Equipo | IP coche |
|---|---|---|
| `hosts/lattepanda-1.env` | LattePanda Alpha nº1 (bajo nivel: dirección, tracción, PLC) | 10.10.10.3 |
| `hosts/lattepanda-2.env` | LattePanda Alpha nº2 | por definir |

Red del coche: PLC 10.10.10.2, PC host 10.10.10.149.
