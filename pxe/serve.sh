#!/usr/bin/env bash
# Servidor PXE de un solo uso en un portátil Ubuntu (NetworkManager), por cable directo al equipo a instalar.
# El portátil comparte su WiFi por el cable (10.42.0.1, DHCP) y sirve shim + GRUB por TFTP y la ISO por HTTP.
#
# Uso:  bash pxe/serve.sh <ruta/ubuntu-24.04.x-live-server-amd64.iso> <interfaz cableada, p. ej. eno1>
# En el equipo destino: BIOS (DEL) -> Network Stack + IPv4 PXE Support; arrancar con F7 -> "UEFI: PXE IPv4".
# Ctrl+C para parar: deshace la conexión compartida y quita la config PXE.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISO="${1:?Falta la ruta de la ISO}"
IFACE="${2:?Falta la interfaz cableada (nmcli device)}"
CON="pxe-compartir"
TFTP=/srv/tftp
WEB="$(mktemp -d)"

ISO="$(readlink -f "$ISO")"
[[ -f "$ISO" ]] || { echo "No existe $ISO"; exit 1; }

sudo apt-get install -y shim-signed grub-efi-amd64-signed

echo "▶ Preparando $TFTP"
sudo mkdir -p "$TFTP/grub"
MNT="$(mktemp -d)"
sudo mount -o loop,ro "$ISO" "$MNT"
sudo cp "$MNT/casper/vmlinuz" "$MNT/casper/initrd" "$TFTP/"
sudo umount "$MNT"; rmdir "$MNT"
SHIM="$(ls /usr/lib/shim/shimx64.efi.signed.latest /usr/lib/shim/shimx64.efi.signed 2>/dev/null | head -n1)"
sudo cp "$SHIM" "$TFTP/bootx64.efi"
sudo cp /usr/lib/grub/x86_64-efi-signed/grubnetx64.efi.signed "$TFTP/grubx64.efi"
sudo cp "$HERE/grub.cfg" "$TFTP/grub/grub.cfg"

echo "▶ DHCP + TFTP (NetworkManager compartido) en $IFACE"
sudo mkdir -p /etc/NetworkManager/dnsmasq-shared.d
sudo cp "$HERE/pxe.conf" /etc/NetworkManager/dnsmasq-shared.d/pxe.conf
nmcli -t -f NAME connection show | grep -qx "$CON" || \
  sudo nmcli connection add type ethernet ifname "$IFACE" con-name "$CON" ipv4.method shared ipv6.method ignore
sudo nmcli connection up "$CON"

cleanup() {
  echo -e "\n▶ Limpiando"
  sudo nmcli connection down "$CON" || true
  sudo rm -f /etc/NetworkManager/dnsmasq-shared.d/pxe.conf
  rm -rf "$WEB"
  echo "Vuelve a levantar tu conexión normal del cable (nmcli connection up <nombre>)."
}
trap cleanup EXIT

command -v ufw >/dev/null && sudo ufw status | grep -q active && \
  echo "AVISO: ufw activo; abre 67/udp, 69/udp y 8000/tcp en $IFACE o desactívalo un rato."

ln -s "$ISO" "$WEB/ubuntu.iso"
echo "▶ Sirviendo la ISO en http://10.42.0.1:8000/ubuntu.iso  (Ctrl+C para terminar)"
cd "$WEB" && python3 -m http.server 8000
