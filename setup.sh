#!/usr/bin/env bash
#
# linux-setup - provisioning base per Debian, Ubuntu e Linux Mint
# Uso:
#   curl -fsSL https://raw.githubusercontent.com/UTENTE/REPO/main/setup.sh | sudo bash
#   sudo bash setup.sh
#   sudo bash setup.sh --yes
#
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

VERSION="1.0.0"
TIMEZONE="Europe/Rome"
LOCALE="it_IT.UTF-8"
KEYMAP="it"

ASSUME_YES=0
SKIP_NETWORK=0
LOG_FILE="/var/log/linux-setup.log"
BACKUP_DIR="/var/backups/linux-setup/$(date +%Y%m%d-%H%M%S)"

info() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[ERR ]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

trap 'rc=$?; err "Errore alla riga ${LINENO:-?} (exit $rc). Log: '"$LOG_FILE"'"; exit "$rc"' ERR

usage() {
  cat <<'EOF'
Uso: setup.sh [opzioni]

  --yes, -y          Modalità non interattiva; non modifica la rete
  --skip-network     Salta completamente la configurazione di rete
  --help, -h         Mostra questo aiuto

Senza --yes lo script chiede se configurare la rete.
EOF
}

for arg in "$@"; do
  case "$arg" in
    --yes|-y) ASSUME_YES=1 ;;
    --skip-network) SKIP_NETWORK=1 ;;
    --help|-h) usage; exit 0 ;;
    *) die "Opzione non riconosciuta: $arg" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Esegui come root: sudo bash setup.sh"
mkdir -p "$(dirname "$LOG_FILE")" "$BACKUP_DIR"
touch "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

[[ -r /etc/os-release ]] || die "Impossibile identificare la distribuzione."
. /etc/os-release
case "${ID:-}" in
  debian|ubuntu|linuxmint) ;;
  *) die "Distribuzione non supportata: ${PRETTY_NAME:-${ID:-sconosciuta}}. Supportate: Debian, Ubuntu, Linux Mint." ;;
esac

info "Linux setup v$VERSION su ${PRETTY_NAME:-$ID}"
info "Backup in: $BACKUP_DIR"

confirm() {
  local prompt="$1" answer
  if (( ASSUME_YES )); then
    return 1
  fi
  read -r -p "$prompt [s/N] " answer
  [[ "$answer" =~ ^([sS]|[sS][iI])$ ]]
}

backup_file() {
  local file="$1"
  if [[ -e "$file" ]]; then
    mkdir -p "$BACKUP_DIR$(dirname "$file")"
    cp -a "$file" "$BACKUP_DIR$file"
  fi
}

# 1. Fuso orario
setup_timezone() {
  info "Configuro il fuso orario: $TIMEZONE"
  command -v timedatectl >/dev/null || die "timedatectl non disponibile."
  timedatectl set-timezone "$TIMEZONE"
  ok "Fuso orario: $(timedatectl show -p Timezone --value)"
}

# 2. Locale
setup_locale() {
  info "Configuro il locale: $LOCALE"
  command -v locale-gen >/dev/null || {
    info "Installo il pacchetto locales."
    apt-get update
    apt-get install -y locales
  }

  backup_file /etc/locale.gen
  backup_file /etc/default/locale

  if ! grep -Eq '^[[:space:]]*it_IT\.UTF-8[[:space:]]+UTF-8' /etc/locale.gen; then
    printf '%s\n' 'it_IT.UTF-8 UTF-8' >> /etc/locale.gen
  fi
  locale-gen it_IT.UTF-8
  update-locale LANG="$LOCALE" LC_TIME="$LOCALE" LC_NUMERIC="$LOCALE" LC_MONETARY="$LOCALE" LC_PAPER="$LOCALE" LC_MEASUREMENT="$LOCALE"
  ok "Locale generato e impostato. Potrebbe essere necessario effettuare un nuovo login."
}

# 3. Tastiera
setup_keyboard() {
  info "Configuro la tastiera italiana."
  if command -v localectl >/dev/null; then
    localectl set-keymap "$KEYMAP" || warn "Impossibile impostare la keymap console con localectl."
    localectl set-x11-keymap "$KEYMAP" || warn "Impossibile impostare la keymap X11 con localectl."
  elif command -v dpkg-reconfigure >/dev/null; then
    backup_file /etc/default/keyboard
    cat > /etc/default/keyboard <<EOF
XKBMODEL="pc105"
XKBLAYOUT="$KEYMAP"
XKBVARIANT=""
XKBOPTIONS=""
BACKSPACE="guess"
EOF
    dpkg-reconfigure -f noninteractive keyboard-configuration || true
  else
    warn "Nessuno strumento disponibile per configurare la tastiera."
  fi
  ok "Configurazione tastiera italiana applicata (nuovo login/sessione necessario in alcuni ambienti)."
}

# Converte una netmask IPv4 dotted-decimal in prefisso CIDR.
mask_to_prefix() {
  local mask="$1" IFS=.
  read -r -a octets <<< "$mask"
  [[ ${#octets[@]} -eq 4 ]] || return 1
  local prefix=0 seen_zero=0 oct bit
  for oct in "${octets[@]}"; do
    [[ "$oct" =~ ^[0-9]{1,3}$ ]] && (( 10#$oct <= 255 )) || return 1
    for bit in 128 64 32 16 8 4 2 1; do
      if (( (oct & bit) != 0 )); then
        (( seen_zero == 0 )) || return 1
        ((prefix+=1))
      else
        seen_zero=1
      fi
    done
  done
  printf '%s' "$prefix"
}

valid_ipv4() {
  local ip="$1" IFS=.
  local -a octets
  read -r -a octets <<< "$ip"
  [[ ${#octets[@]} -eq 4 ]] || return 1
  local oct
  for oct in "${octets[@]}"; do
    [[ "$oct" =~ ^[0-9]{1,3}$ ]] && (( 10#$oct <= 255 )) || return 1
  done
}

get_interface() {
  local iface
  iface="$(ip -o route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  if [[ -z "$iface" ]]; then
    iface="$(ip -o link show | awk -F': ' '$2 !~ /^(lo|docker|br-|veth)/ {sub(/@.*/, "", $2); print $2; exit}')"
  fi
  printf '%s' "$iface"
}

networkmanager_active() {
  command -v nmcli >/dev/null && systemctl is-active --quiet NetworkManager
}

setup_network_nm() {
  local iface="$1" mode="$2" con
  con="$(nmcli -t -f NAME,DEVICE connection show --active | awk -F: -v d="$iface" '$2==d {print $1; exit}')"
  [[ -n "$con" ]] || die "Nessuna connessione NetworkManager attiva trovata per $iface."
  info "NetworkManager: profilo '$con' su $iface"
  printf '%s\n' "Profilo attivo prima della modifica:" "$(nmcli -f GENERAL.NAME,GENERAL.DEVICE,IP4.ADDRESS,IP4.GATEWAY,IP4.DNS device show "$iface")" > "$BACKUP_DIR/network-before.txt"

  if [[ "$mode" == "dhcp" ]]; then
    nmcli connection modify "$con" ipv4.method auto ipv4.addresses "" ipv4.gateway "" ipv4.dns ""
  else
    local cidr="$3" gateway="$4" dns="$5"
    nmcli connection modify "$con" ipv4.method manual ipv4.addresses "$cidr" ipv4.gateway "$gateway" ipv4.dns "$dns"
  fi
  info "Riattivo il profilo di rete. La connessione potrebbe interrompersi brevemente."
  nmcli connection up "$con" ifname "$iface"
  ok "Rete aggiornata tramite NetworkManager."
}

setup_network_netplan() {
  local iface="$1" mode="$2" renderer="networkd" file="/etc/netplan/99-linux-setup.yaml"
  if grep -Rqs 'renderer:[[:space:]]*NetworkManager' /etc/netplan 2>/dev/null; then
    renderer="NetworkManager"
  fi
  mkdir -p "$BACKUP_DIR/etc/netplan"
  cp -a /etc/netplan/. "$BACKUP_DIR/etc/netplan/" 2>/dev/null || true
  backup_file "$file"

  {
    printf 'network:\n  version: 2\n  renderer: %s\n  ethernets:\n    %s:\n' "$renderer" "$iface"
    if [[ "$mode" == "dhcp" ]]; then
      printf '      dhcp4: true\n'
    else
      local cidr="$3" gateway="$4" dns="$5" dns_yaml=""
      local server
      for server in $dns; do dns_yaml+="        - $server"$'\n'; done
      printf '      dhcp4: false\n      addresses:\n        - %s\n      routes:\n        - to: default\n          via: %s\n      nameservers:\n        addresses:\n' "$cidr" "$gateway"
      printf '%s' "$dns_yaml"
    fi
  } > "$file"
  chmod 600 "$file"
  netplan generate
  info "Applico Netplan in modalità try (rollback automatico se non confermi)."
  netplan try --timeout 120
  ok "Configurazione Netplan applicata e confermata."
}

setup_network() {
  (( SKIP_NETWORK )) && { info "Rete saltata (--skip-network)."; return; }
  if (( ASSUME_YES )); then
    info "Modalità --yes: rete lasciata invariata."
    return
  fi

  echo
  info "Configurazione rete"
  local iface
  iface="$(get_interface)"
  [[ -n "$iface" ]] || { warn "Nessuna interfaccia di rete individuata."; return; }
  info "Interfaccia individuata: $iface"
  confirm "Vuoi modificare la configurazione di rete?" || { info "Rete lasciata invariata."; return; }

  local mode
  read -r -p "Modalità [d]hcp / [s]tatica (default DHCP): " mode
  case "${mode,,}" in
    s|statica|static) mode="static" ;;
    *) mode="dhcp" ;;
  esac

  local cidr="" gateway="" dns=""
  if [[ "$mode" == "static" ]]; then
    local ip mask prefix
    read -r -p "Indirizzo IPv4 (es. 192.168.1.50): " ip
    valid_ipv4 "$ip" || die "Indirizzo IPv4 non valido."
    read -r -p "Netmask (es. 255.255.255.0 oppure prefisso 24): " mask
    if [[ "$mask" =~ ^[0-9]{1,2}$ ]] && (( mask <= 32 )); then
      prefix="$mask"
    else
      prefix="$(mask_to_prefix "$mask")" || die "Netmask non valida."
    fi
    cidr="$ip/$prefix"
    read -r -p "Gateway IPv4: " gateway
    valid_ipv4 "$gateway" || die "Gateway IPv4 non valido."
    read -r -p "DNS (separati da spazio, es. 1.1.1.1 8.8.8.8): " dns
    [[ -n "$dns" ]] || die "Inserisci almeno un DNS."
    local server
    for server in $dns; do valid_ipv4 "$server" || die "DNS non valido: $server"; done
  fi

  confirm "Confermi la modifica della rete su $iface? La connessione può interrompersi." || {
    info "Modifica rete annullata."
    return
  }

  if networkmanager_active; then
    setup_network_nm "$iface" "$mode" "$cidr" "$gateway" "$dns"
  elif command -v netplan >/dev/null && [[ -d /etc/netplan ]]; then
    setup_network_netplan "$iface" "$mode" "$cidr" "$gateway" "$dns"
  else
    warn "Gestore rete non supportato automaticamente. Nessuna modifica effettuata."
    warn "Sono supportati NetworkManager e Netplan; systemd-networkd puro richiede una configurazione dedicata."
  fi
}

echo
info "Avvio configurazione sistema"
setup_timezone
setup_locale
setup_keyboard
setup_network

echo
ok "Setup completato."
info "Fuso: $TIMEZONE | Locale: $LOCALE | Tastiera: $KEYMAP"
info "Log: $LOG_FILE"
info "Backup: $BACKUP_DIR"
info "Per verificare: timedatectl; locale; localectl status; ip address; ip route"
