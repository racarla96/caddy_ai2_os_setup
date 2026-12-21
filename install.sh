#!/usr/bin/env bash
# caddy_ai2_os_setup (rama jazzy): aprovisionamiento reproducible de los equipos x86 del Caddy AI2
# Ubuntu Server 24.04 + kernel PREEMPT_RT propio + ROS 2 Jazzy + CAN + workspace.
#
# Uso (como usuario normal, NO root; pide sudo cuando hace falta):
#   bash install.sh -H hosts/lattepanda-1.env              # todas las etapas
#   bash install.sh -H hosts/lattepanda-1.env ros can      # solo esas etapas
# Configuración que se carga, en este orden:
#   common.env  ->  hosts/<equipo>.env  ->  secrets.env (opcional, NO se sube: WiFi)
# Etapas: base red rt rtlimits ros ixxat can sbg ws   (+ manuales: rtfix tras comprobar el kernel RT,
#         joy con ssh -A para el mando, autostart tras comprobar el launch a mano)
# Es idempotente: se puede relanzar entera o por etapas.

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() { sed -n '2,12p' "$0"; exit "${1:-0}"; }
HOST_FILE=""
while getopts "H:h" opt; do
  case $opt in
    H) HOST_FILE="$OPTARG" ;;
    h) usage 0 ;;
    *) usage 1 ;;
  esac
done
shift $((OPTIND - 1))
[[ -z "$HOST_FILE" ]] && { echo "Falta -H hosts/<equipo>.env. Equipos:"; ls "$HERE/hosts"; exit 1; }
[[ -f "$HOST_FILE" ]] || HOST_FILE="$HERE/$HOST_FILE"
[[ -f "$HOST_FILE" ]] || { echo "No existe $HOST_FILE"; exit 1; }
[[ $EUID -eq 0 ]] && { echo "No lo lances como root."; exit 1; }

# shellcheck disable=SC1091
source "$HERE/common.env"
# shellcheck disable=SC1090
source "$HOST_FILE"
# shellcheck disable=SC1091
[[ -f "$HERE/secrets.env" ]] && source "$HERE/secrets.env"

mkdir -p "$HERE/logs"
LOG="$HERE/logs/install_$(basename "$HOST_FILE" .env)_$(date +%Y%m%d_%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1
echo "Equipo: $HOST_FILE  |  ROS $ROS_DISTRO  |  kernel RT: $RT_KERNEL $RT_VERSION"

step() { echo -e "\n\033[1;34m▶ $*\033[0m"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
APT="sudo DEBIAN_FRONTEND=noninteractive apt-get -y"

sudo -v

# ----------------------------------------------------------------------------
stage_base() {
  step "base: actualización, herramientas, hora y hostname"
  sudo timedatectl set-timezone "$TIMEZONE"
  sudo timedatectl set-ntp true          # la pila de la BIOS está gastada: la hora viene de NTP
  $APT update
  $APT full-upgrade
  $APT install mokutil git curl wget ca-certificates software-properties-common \
       build-essential cmake htop tmux nano net-tools iproute2 can-utils \
       rt-tests linux-tools-common
  sudo add-apt-repository -y universe
  if [[ -n "${HOSTNAME_NEW:-}" && "$(hostname)" != "$HOSTNAME_NEW" ]]; then
    sudo hostnamectl set-hostname "$HOSTNAME_NEW"
  fi
  # Equipo embarcado: nunca suspender
  sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
}

# ----------------------------------------------------------------------------
stage_red() {
  step "red: netplan (cable al coche + WiFi, la WiFi manda en las rutas)"
  local eth="${ETH_IFACE:-}"
  if [[ -z "$eth" ]]; then
    eth="$(ls /sys/class/net | grep -E '^(en|eth)' | head -n1 || true)"
  fi
  [[ -z "$eth" ]] && { warn "No encuentro interfaz cableada; salto la etapa."; return; }
  local wl; wl="$(ls /sys/class/net | grep -E '^wl' | head -n1 || true)"
  local f=/etc/netplan/60-caddy-ai2.yaml
  # Netplan fusiona los YAML por orden alfabético: este (60-) se superpone al del instalador (50-cloud-init)
  # sin tocarlo, así que no se pierden las credenciales WiFi que ya existan.
  # Cable: DHCP + IP fija del coche, pero con métrica ALTA (menos prioridad) -> la ruta por defecto la lleva la WiFi.
  # WiFi: métrica BAJA (más prioridad).
  {
    echo "network:"
    echo "  version: 2"
    echo "  ethernets:"
    echo "    $eth:"
    echo "      dhcp4: true"
    echo "      dhcp4-overrides:"
    echo "        route-metric: ${ETH_METRIC}"
    echo "      addresses: [$ETH_ADDR]"
    if [[ -n "$wl" ]]; then
      echo "  wifis:"
      echo "    $wl:"
      echo "      dhcp4: true"
      echo "      dhcp4-overrides:"
      echo "        route-metric: ${WIFI_METRIC}"
      if [[ -n "${WIFI_SSID:-}" ]]; then
        $APT install wpasupplicant
        echo "      access-points:"
        echo "        \"$WIFI_SSID\":"
        echo "          password: \"$WIFI_PASS\""
      fi
    elif [[ -n "${WIFI_SSID:-}" ]]; then
      warn "Hay WIFI_SSID pero no encuentro interfaz wl*."
    fi
  } | sudo tee "$f" >/dev/null
  sudo chmod 600 "$f"
  sudo netplan generate
  echo "Escrito $f ($eth metric ${ETH_METRIC}, WiFi metric ${WIFI_METRIC}). Aplícalo DESDE LA CONSOLA con: sudo netplan try"
  echo "Comprueba después: ip -4 -br a  y  ip route (la 'default' preferida debe ser la de la WiFi)"
}

# ----------------------------------------------------------------------------
stage_rt() {
  step "rt: kernel PREEMPT_RT propio ($RT_KERNEL)"
  [[ "$RT_KERNEL" == "none" ]] && { echo "RT_KERNEL=none, no toco el kernel."; return; }
  local base="https://github.com/racarla96/caddy_ai2_linux_rt_kernel/releases/download/v${RT_VERSION}"
  local img="linux-image-${RT_VERSION}_${RT_PKGVER}_amd64.deb"
  local hdr="linux-headers-${RT_VERSION}_${RT_PKGVER}_amd64.deb"
  local dir; dir="$(mktemp -d)"
  if ! dpkg -s "linux-image-${RT_VERSION}" >/dev/null 2>&1; then
    curl -fL -o "$dir/$img" "$base/$img"
    curl -fL -o "$dir/$hdr" "$base/$hdr"
    curl -fL -o "$dir/SHA256SUMS" "$base/SHA256SUMS" 2>/dev/null || cp "$HERE/kernel/SHA256SUMS" "$dir/"
    ( cd "$dir" && grep -E "$img|$hdr" SHA256SUMS | sha256sum -c - )
    $APT install "$dir/$img" "$dir/$hdr"
  fi
  # El .deb no está firmado: con Secure Boot activo no arrancará.
  if command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    warn "Secure Boot ACTIVADO: desactívalo en la BIOS (DEL) o el kernel RT no arrancará."
  fi
  # GRUB: menú visible, sin quiet/splash (para ver dónde se para si se cuelga)
  # y el kernel genérico como predeterminado hasta comprobar que el RT arranca.
  sudo sed -i -E \
    -e 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' \
    -e 's/^GRUB_TIMEOUT_STYLE=.*/GRUB_TIMEOUT_STYLE=menu/' \
    -e 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=5/' \
    -e 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT=""/' /etc/default/grub
  sudo update-grub
  local gen; gen="$(ls /boot/vmlinuz-*-generic | sort -V | tail -n1 | sed 's|/boot/vmlinuz-||')"
  sudo grub-set-default "Advanced options for Ubuntu>Ubuntu, with Linux $gen"
  sudo grub-reboot "Advanced options for Ubuntu>Ubuntu, with Linux ${RT_VERSION}"
  echo "Próximo arranque (solo UNA vez): ${RT_VERSION}. Si se cuelga, apaga y enciende: vuelve al genérico ($gen)."
  echo "Si arranca bien, déjalo fijo con: bash install.sh -H $HOST_FILE rtfix"
}

stage_rtfix() {
  step "rtfix: dejar ${RT_VERSION} como kernel por defecto"
  [[ "$(uname -r)" == "${RT_VERSION}" ]] || { warn "Ahora corre $(uname -r), no ${RT_VERSION}. No cambio nada."; return; }
  sudo grub-set-default "Advanced options for Ubuntu>Ubuntu, with Linux ${RT_VERSION}"
  # Kernel comprobado: arranque directo sin menú. Esc/Shift al arrancar sigue mostrando GRUB,
  # y tras un arranque fallido (recordfail) el menú sale GRUB_RECORDFAIL_TIMEOUT segundos.
  sudo sed -i -E \
    -e "s/^GRUB_TIMEOUT_STYLE=.*/GRUB_TIMEOUT_STYLE=hidden/" \
    -e "s/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=${GRUB_TIMEOUT_FINAL}/" /etc/default/grub
  if grep -q '^GRUB_RECORDFAIL_TIMEOUT=' /etc/default/grub; then
    sudo sed -i -E "s/^GRUB_RECORDFAIL_TIMEOUT=.*/GRUB_RECORDFAIL_TIMEOUT=${GRUB_RECORDFAIL_TIMEOUT}/" /etc/default/grub
  else
    echo "GRUB_RECORDFAIL_TIMEOUT=${GRUB_RECORDFAIL_TIMEOUT}" | sudo tee -a /etc/default/grub >/dev/null
  fi
  sudo update-grub
  echo "Hecho. realtime=$(cat /sys/kernel/realtime 2>/dev/null || echo '?')  $(uname -v)"
}

# ----------------------------------------------------------------------------
stage_rtlimits() {
  step "rtlimits: prioridad RT y memlock para ros2_control"
  getent group realtime >/dev/null || sudo groupadd realtime
  sudo usermod -aG realtime "$USER"
  sudo tee /etc/security/limits.d/90-realtime.conf >/dev/null <<'LIM'
@realtime soft rtprio 99
@realtime hard rtprio 99
@realtime soft priority 99
@realtime hard priority 99
@realtime soft memlock unlimited
@realtime hard memlock unlimited
LIM
  echo "Cierra sesión y vuelve a entrar para que se aplique el grupo realtime."
}

# ----------------------------------------------------------------------------
stage_ros() {
  step "ros: ROS 2 $ROS_DISTRO"
  if ! dpkg -s ros2-apt-source >/dev/null 2>&1; then
    local ver codename
    ver="$(curl -fsSL https://api.github.com/repos/ros-infrastructure/ros-apt-source/releases/latest \
           | grep -F '"tag_name"' | awk -F'"' '{print $4}')"
    codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"
    curl -fsSL -o /tmp/ros2-apt-source.deb \
      "https://github.com/ros-infrastructure/ros-apt-source/releases/download/${ver}/ros2-apt-source_${ver}.${codename}_all.deb"
    sudo dpkg -i /tmp/ros2-apt-source.deb
  fi
  $APT update
  $APT install "ros-$ROS_DISTRO-ros-base" ros-dev-tools \
       "ros-$ROS_DISTRO-ros2-control" "ros-$ROS_DISTRO-ros2-controllers" \
       "ros-$ROS_DISTRO-xacro" "ros-$ROS_DISTRO-robot-state-publisher" \
       python3-jinja2 libmodbus-dev
  [[ -f /etc/ros/rosdep/sources.list.d/20-default.list ]] || sudo rosdep init
  rosdep update
  grep -q "/opt/ros/$ROS_DISTRO/setup.bash" ~/.bashrc || \
    echo "source /opt/ros/$ROS_DISTRO/setup.bash" >> ~/.bashrc
}

# ----------------------------------------------------------------------------
stage_ixxat() {
  step "ixxat: driver SocketCAN de HMS para IXXAT USB-to-CAN V2 (no está en el kernel)"
  # Ni el kernel vanilla (6.12-rt) ni el genérico de Ubuntu 24.04 traen este driver.
  # Fuente oficial de HMS, fijado a un commit probado; se instala con DKMS para que se
  # recompile solo si cambia el kernel.
  $APT install dkms build-essential "linux-headers-$(uname -r)" 2>/dev/null || \
    $APT install dkms build-essential
  [[ -d "/lib/modules/$(uname -r)/build" ]] || { warn "Faltan las cabeceras de $(uname -r)"; return 1; }
  # El .deb de cabeceras del kernel RT no lleva .config y la instalación DKMS de HMS lo copia:
  # se toma el de /boot (lo instala linux-image).
  local kb; kb="$(readlink -f "/lib/modules/$(uname -r)/build")"
  if [[ ! -f "$kb/.config" && -f "/boot/config-$(uname -r)" ]]; then
    sudo cp "/boot/config-$(uname -r)" "$kb/.config"
  fi
  local dir="$HERE/.cache/ixxat-socketcan-usb"
  if [[ ! -d "$dir/.git" ]]; then
    mkdir -p "$HERE/.cache"
    git clone https://github.com/hms-networks/ixxat-socketcan-usb.git "$dir"
  fi
  git -C "$dir" fetch -q origin
  git -C "$dir" checkout -q "$IXXAT_COMMIT"
  make -C "$dir" all
  sudo make -C "$dir" install
  sudo modprobe ix_usb_can || true
  [[ -d /sys/module/ix_usb_can ]] && echo "Módulo ix_usb_can cargado." || warn "ix_usb_can no se ha cargado (mira dmesg)."
  dkms status ix_usb_can 2>/dev/null || true
  modinfo -n ix_usb_can 2>/dev/null || warn "ix_usb_can no está instalado en /lib/modules: no cargará tras reiniciar."
  ip -br link | grep -i can || warn "Aún no hay interfaces CAN: desenchufa y enchufa los adaptadores."
}

# ----------------------------------------------------------------------------
can_rule() {  # nombre serial bitrate fichero
  local name=$1 serial=$2 bitrate=$3 file=$4
  if [[ -z "$serial" ]]; then
    warn "Sin número de serie para $name; no creo $file."
    return
  fi
  echo "SUBSYSTEM==\"net\", ACTION==\"add\", ATTRS{serial}==\"$serial\", NAME=\"$name\", RUN+=\"/bin/sh -c 'sleep 1 && /sbin/ip link set $name type can bitrate $bitrate && /sbin/ip link set up $name'\"" \
    | sudo tee "$file" >/dev/null
  echo "Regla $file -> $name @ $bitrate"
}
stage_can() {
  step "can: reglas udev can_steer_drv / can_trac_drv"
  echo "Adaptadores CAN vistos ahora (interfaces de red tipo CAN):"
  local found=0
  for i in /sys/class/net/*; do
    [[ "$(cat "$i/type" 2>/dev/null)" == "280" ]] || continue
    found=1
    echo "  $(basename "$i"): $(udevadm info -a "$i" | grep -m1 'ATTRS{serial}' || echo 'sin serial')"
  done
  if [[ $found -eq 0 ]]; then
    warn "No hay ninguna interfaz CAN. Diagnóstico:"
    echo "--- lsusb ---";            lsusb
    echo "--- interfaces ---";       ls /sys/class/net
    echo "--- módulos CAN cargados ---"; lsmod | grep -Ei 'can|gs_usb|peak|slcan|candlelight' || echo "(ninguno)"
    echo "--- dmesg usb/can ---";    sudo dmesg | grep -Ei 'can|gs_usb|peak_usb|slcan|ch341|ftdi' | tail -15
    echo "--- soporte CAN en el kernel ($(uname -r)) ---"
    for m in can can_raw can_dev gs_usb peak_usb slcan; do
      printf '  %-10s ' "$m"; modinfo "$m" >/dev/null 2>&1 && echo "disponible" || echo "NO"
    done
  fi
  can_rule can_steer_drv "${CAN_STEER_SERIAL:-}" 1000000 /etc/udev/rules.d/81-can-usb-steering.rules
  can_rule can_trac_drv  "${CAN_TRAC_SERIAL:-}"  125000  /etc/udev/rules.d/82-can-usb-traction.rules
  sudo udevadm control --reload-rules
  echo "Desenchufa y vuelve a enchufar los adaptadores (o reinicia) para que cojan el nombre."
}

# ----------------------------------------------------------------------------
stage_sbg() {
  step "sbg: SDK sbgCom de la IMU/GPS SBG IG-500N + regla udev /dev/sbg"
  # El SDK va vendorizado en el paquete del sensor (sdk/sbgCom). Se toma del workspace si ya
  # está clonado; si no, del repo del sensor. Se instala en /usr/local (lo busca su CMakeLists).
  local src="$WS_DIR/src/$SBG_PKG/sdk/sbgCom"
  if [[ ! -f "$src/CMakeLists.txt" ]]; then
    local dir="$HERE/.cache/$SBG_PKG"
    if [[ ! -d "$dir/.git" ]]; then
      mkdir -p "$HERE/.cache"
      git clone --depth 1 -b "$SBG_BRANCH" "$SBG_REPO" "$dir"
    else
      git -C "$dir" pull -q --ff-only || true
    fi
    src="$dir/sdk/sbgCom"
  fi
  local bld; bld="$(mktemp -d)"
  # Librería estática enlazada dentro del plugin ros2_control (.so): tiene que ir con -fPIC.
  cmake -S "$src" -B "$bld" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON
  cmake --build "$bld" -j"$(nproc)"
  sudo cmake --install "$bld"
  rm -rf "$bld"
  [[ -f /usr/local/lib/libsbgCom.a && -f /usr/local/include/sbgCom/sbgCom.h ]] \
    && echo "sbgCom instalado en /usr/local." || { warn "sbgCom no se instaló"; return 1; }

  # Puerto serie: la IG-500N va por USB con un CP210x (10c4:ea60). Con SBG_SERIAL se fija
  # por número de serie (por si hay otro CP210x enchufado).
  local match='SUBSYSTEM=="tty", ATTRS{idVendor}=="10c4", ATTRS{idProduct}=="ea60"'
  [[ -n "${SBG_SERIAL:-}" ]] && match+=", ATTRS{serial}==\"$SBG_SERIAL\""
  echo "$match, MODE=\"0660\", GROUP=\"dialout\", SYMLINK+=\"sbg\"" \
    | sudo tee /etc/udev/rules.d/83-sbg.rules >/dev/null
  sudo rm -f /etc/udev/rules.d/sbg.rules   # la del initenv.sh antiguo del paquete
  sudo udevadm control --reload-rules
  sudo udevadm trigger --subsystem-match=tty
  sudo usermod -aG dialout "$USER"
  echo "Regla /etc/udev/rules.d/83-sbg.rules -> /dev/sbg. Adaptadores CP210x vistos ahora:"
  local t
  for t in /sys/class/tty/ttyUSB*; do
    [[ -e "$t" ]] || continue
    udevadm info -a "$t" | grep -qE 'ATTRS\{idVendor\}=="10c4"' || continue
    echo "  /dev/$(basename "$t"): $(udevadm info -a "$t" | grep -m1 'ATTRS{serial}' || echo 'sin serial')"
  done
  ls -l /dev/sbg 2>/dev/null || warn "Aún no existe /dev/sbg: enchufa la SBG (o desenchufa y enchufa)."

  # El paquete cachea "sbgCom no encontrado" en su build: se borra para que lo vuelva a buscar.
  if [[ -d "$WS_DIR/src" ]]; then
    rm -rf "$WS_DIR/build/$SBG_PKG"
    # shellcheck disable=SC1090
    set +u; source "/opt/ros/$ROS_DISTRO/setup.bash"; set -u
    ( cd "$WS_DIR" && colcon build --symlink-install --cmake-args -DCMAKE_BUILD_TYPE=Release \
        --packages-select "$SBG_PKG" "$WS_PKG" )
    [[ -f "$WS_DIR/install/$SBG_PKG/lib/libsbg_hardware_interface.so" ]] \
      && echo "Plugin sbg_hardware_interface compilado." \
      || warn "No se compiló el plugin de la SBG (mira el log de colcon)."
  fi
  echo "Cierra sesión y vuelve a entrar para que se aplique el grupo dialout."
}

# ----------------------------------------------------------------------------
stage_ws() {
  step "ws: workspace lowlevel en $WS_DIR"
  # shellcheck disable=SC1090
  set +u; source "/opt/ros/$ROS_DISTRO/setup.bash"; set -u
  if [[ ! -d "$WS_DIR/.git" ]]; then
    # Repos públicos: clonar por HTTPS sin clave; los remotos quedan en git@ para hacer push con ssh -A.
    git -c url."https://github.com/".insteadOf="git@github.com:" \
        clone --recurse-submodules -b "$WS_BRANCH" "$WS_REPO" "$WS_DIR"
  else
    git -C "$WS_DIR" -c url."https://github.com/".insteadOf="git@github.com:" pull --recurse-submodules || true
    git -C "$WS_DIR" -c url."https://github.com/".insteadOf="git@github.com:" submodule update --init --recursive
  fi
  cd "$WS_DIR"
  # Índices de apt al día: si no, rosdep pide versiones que ya no están en el mirror (404).
  $APT update
  rosdep update
  rosdep install --from-paths src --ignore-src -r -y \
    --skip-keys "libmodbus rviz2 $COLCON_SKIP" || warn "rosdep no resolvió alguna clave (revisa arriba)."
  colcon build --symlink-install --cmake-args -DCMAKE_BUILD_TYPE=Release \
    --packages-ignore $COLCON_SKIP
  grep -q "$WS_DIR/install/setup.bash" ~/.bashrc || \
    echo "[ -f $WS_DIR/install/setup.bash ] && source $WS_DIR/install/setup.bash" >> ~/.bashrc
}

# ----------------------------------------------------------------------------
stage_joy() {
  step "joy: mando por Bluetooth (bluez, hid_nintendo, grupo input) y paquete de teleoperación"
  $APT install bluez "ros-$ROS_DISTRO-joy"
  sudo systemctl enable --now bluetooth
  # Modo Switch del Datafrog S80: hid_nintendo debe estar cargado ANTES de emparejar/conectar,
  # si no el mando entra en HID simple (botones sí, sticks no).
  echo hid_nintendo | sudo tee /etc/modules-load.d/hid_nintendo.conf >/dev/null
  sudo modprobe hid_nintendo || warn "No se pudo cargar hid_nintendo"
  # game_controller_node (SDL) lee /dev/input/event*, que son root:input. Por SSH no hay ACL de logind.
  sudo usermod -aG input "$USER"
  # Paquete del mando (repo privado: se clona por SSH, entrar con ssh -A)
  if [[ ! -d "$WS_DIR/src/$JOY_PKG" ]]; then
    git clone -b "$JOY_BRANCH" "$JOY_REPO" "$WS_DIR/src/$JOY_PKG" || \
      { warn "No se pudo clonar $JOY_REPO (¿entraste con ssh -A?)."; return 1; }
  fi
  # shellcheck disable=SC1090
  set +u; source "/opt/ros/$ROS_DISTRO/setup.bash"; set -u
  ( cd "$WS_DIR" && colcon build --symlink-install --packages-select "$JOY_PKG" )
  if [[ -n "${JOY_MAC:-}" ]]; then
    bluetoothctl trust "$JOY_MAC" || true
    echo "Mando $JOY_MAC marcado como de confianza (debe estar ya emparejado: Paired/Bonded yes)."
  else
    echo "Empareja el mando una vez (HOME+X hasta parpadeo rápido):"
    echo "  bluetoothctl -> power on, agent on, default-agent, scan on, pair <MAC>, trust <MAC>, connect <MAC>"
    echo "  y apunta la MAC en hosts/<equipo>.env (JOY_MAC)."
  fi
  echo "Cierra sesión y vuelve a entrar para que se aplique el grupo input."
}

# ----------------------------------------------------------------------------
stage_autostart() {
  step "autostart: servicio systemd caddy-ai2 ($AUTOSTART_PKG $AUTOSTART_LAUNCH)"
  local unit=/etc/systemd/system/caddy-ai2.service
  local runner=/usr/local/bin/caddy-ai2-launch
  local devs="" d
  for d in $AUTOSTART_CAN_IFACES; do devs+=" sys-subsystem-net-devices-${d}.device"; done

  # Lanzador: entorno ROS + espera a que las interfaces CAN estén UP (las sube la regla udev).
  sudo tee "$runner" >/dev/null <<RUN
#!/usr/bin/env bash
# Generado por caddy_ai2_os_setup (etapa autostart). No editar: cambia hosts/<equipo>.env y relanza la etapa.
set -eo pipefail
for i in \$(seq 1 30); do
  ok=1
  for d in $AUTOSTART_CAN_IFACES; do
    [[ "\$(cat /sys/class/net/\$d/operstate 2>/dev/null)" =~ ^(up|unknown)\$ ]] || ok=0
  done
  [[ \$ok -eq 1 ]] && break
  sleep 1
done
source /opt/ros/$ROS_DISTRO/setup.bash
source $WS_DIR/install/setup.bash
${AUTOSTART_ENV}
exec ros2 launch $AUTOSTART_PKG $AUTOSTART_LAUNCH $AUTOSTART_ARGS
RUN
  sudo chmod 755 "$runner"

  sudo tee "$unit" >/dev/null <<UNIT
# Generado por caddy_ai2_os_setup (etapa autostart).
[Unit]
Description=Caddy AI2 - ROS 2 bajo nivel ($AUTOSTART_PKG $AUTOSTART_LAUNCH)
Wants=network-online.target
After=network-online.target$devs
Requires=$devs
StartLimitIntervalSec=0

[Service]
Type=simple
User=$USER
Group=$(id -gn)
SupplementaryGroups=realtime
ExecStart=$runner
Restart=on-failure
RestartSec=5
KillSignal=SIGINT
TimeoutStopSec=20
LimitRTPRIO=99
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
UNIT
  # Mando: servicio aparte, ligado al principal (arranca y para con él).
  local junit=/etc/systemd/system/caddy-ai2-joy.service jrunner=/usr/local/bin/caddy-ai2-joy
  if [[ "${AUTOSTART_JOY}" == "yes" ]]; then
    sudo tee "$jrunner" >/dev/null <<RUN
#!/usr/bin/env bash
# Generado por caddy_ai2_os_setup (etapa autostart).
set -eo pipefail
source /opt/ros/$ROS_DISTRO/setup.bash
source $WS_DIR/install/setup.bash
${AUTOSTART_ENV}
exec ros2 launch $JOY_PKG joy_teleop.launch.py $AUTOSTART_JOY_ARGS
RUN
    sudo chmod 755 "$jrunner"
    sudo tee "$junit" >/dev/null <<UNIT
# Generado por caddy_ai2_os_setup (etapa autostart).
[Unit]
Description=Caddy AI2 - mando (teleop joy)
After=caddy-ai2.service bluetooth.target
PartOf=caddy-ai2.service

[Service]
Type=simple
User=$USER
Group=$(id -gn)
SupplementaryGroups=input
ExecStart=$jrunner
Restart=always
RestartSec=3
KillSignal=SIGINT
TimeoutStopSec=10

[Install]
WantedBy=caddy-ai2.service
UNIT
  else
    sudo systemctl disable caddy-ai2-joy.service 2>/dev/null || true
    sudo rm -f "$junit" "$jrunner"
  fi
  sudo systemctl daemon-reload
  if [[ "${AUTOSTART_JOY}" == "yes" ]]; then
    sudo systemctl enable caddy-ai2-joy.service   # WantedBy=caddy-ai2: arranca con el principal
  fi
  if [[ "${AUTOSTART_ENABLE}" == "yes" ]]; then
    sudo systemctl enable caddy-ai2.service
    echo "Activado: arrancará en el próximo inicio. Ahora: sudo systemctl start caddy-ai2"
  else
    sudo systemctl disable caddy-ai2.service 2>/dev/null || true
    echo "Instalado pero DESACTIVADO (AUTOSTART_ENABLE=no)."
    echo "Probar a mano:  sudo systemctl start caddy-ai2 ; journalctl -fu caddy-ai2"
    echo "Dejarlo fijo:   AUTOSTART_ENABLE=yes en hosts/<equipo>.env y relanzar la etapa (o sudo systemctl enable caddy-ai2)"
  fi
}

# ----------------------------------------------------------------------------
ALL=(base red rt rtlimits ros ixxat can sbg ws)
EXTRA=(rtfix joy autostart)
STAGES=("$@"); [[ ${#STAGES[@]} -eq 0 ]] && STAGES=("${ALL[@]}")
for s in "${STAGES[@]}"; do
  declare -F "stage_$s" >/dev/null || { echo "Etapa desconocida: $s (válidas: ${ALL[*]} ${EXTRA[*]})"; exit 1; }
  "stage_$s"
done
step "Hecho. Log: $LOG"
echo "Si se instaló el kernel RT o cambiaste grupos: sudo reboot"
