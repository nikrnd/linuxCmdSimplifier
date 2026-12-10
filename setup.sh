#!/usr/bin/env bash
#
# linux-setup - provisioning base interattivo (TUI) per Debian, Ubuntu, Linux Mint,
# postmarketOS e Alpine.
#
# Uso:
#   curl -fsSL https://easylinux.fn.deltonn.it | sudo bash
#   sudo bash setup.sh [--skip-network]
#
# Su postmarketOS/Alpine serve bash:  apk add bash curl
#
set -Eeuo pipefail
shopt -s extglob
export DEBIAN_FRONTEND=noninteractive

SCRIPT_VERSION="3.0.0"
ADMIN_TMP=""
TIMEZONE="Europe/Rome"
LOCALE="it_IT.UTF-8"
KEYMAP="it"

# Stato moduli (1 = attivo, 0 = disattivo).
# Rete e Wi-Fi sono disattivati finché non li configuri: toccarli può interrompere la connessione.
EN_TIMEZONE=1
EN_LOCALE=1
EN_KEYBOARD=1
EN_NETWORK=0
EN_WIFI=0

# Parametri di rete IPv4
NET_IFACE=""
NET_MODE="dhcp" # dhcp | static
NET_IP=""
NET_PREFIX=""
NET_GATEWAY=""
NET_DNS="1.1.1.1 8.8.8.8"

# Parametri Wi-Fi (la password non viene mai stampata né scritta nel log)
WIFI_IFACE=""
WIFI_SSID=""
WIFI_PSK=""
WIFI_SECURED=1
WIFI_HIDDEN=0

SKIP_NETWORK=0
LOG_FILE="/var/log/linux-setup.log"
BACKUP_ROOT="/var/backups/linux-setup"
BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-$$"

# Colori e sequenze ANSI
C_RESET=$'\033[0m'
C_BOLD=$'\033[1m'
C_DIM=$'\033[2m'
C_BLUE=$'\033[1;34m'
C_GREEN=$'\033[1;32m'
C_YELLOW=$'\033[1;33m'
C_RED=$'\033[1;31m'
C_CYAN=$'\033[1;36m'
C_HEAD=$'\033[1;97;44m'   # barra superiore
C_SEL=$'\033[1;97;44m'    # riga selezionata
C_FIELD=$'\033[97;100m'   # campo di testo
C_BTN=$'\033[1;30;46m'    # pulsante selezionato

TUI_ACTIVE=0
TUI_USED=0
TUI_STTY=""

info() { printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()  { printf '%s[ERR ]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
die()  { if [[ -t 1 ]]; then cleanup_terminal; fi; err "$*"; exit 1; }

cleanup_terminal() {
  if (( TUI_ACTIVE )); then
    TUI_ACTIVE=0
    [[ -n "$TUI_STTY" ]] && stty "$TUI_STTY" 2>/dev/null
    printf '\033[0m\033[?25h\033[?1049l'
  fi
  return 0
}

on_error() {
  local rc=$? line="${BASH_LINENO[0]:-?}"
  if [[ -t 1 ]]; then cleanup_terminal; fi
  err "Errore alla riga ${line} (exit $rc). Log: $LOG_FILE"
  exit "$rc"
}

trap 'rc=$?; cleanup_terminal; if [[ -n "$ADMIN_TMP" ]]; then rm -rf -- "$ADMIN_TMP"; fi; exit $rc' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap on_error ERR

usage() {
  cat <<'EOF'
Uso: setup.sh [opzioni]

  --skip-network     Blocca la configurazione IPv4 e Wi-Fi e nasconde il gestore NIC
  --help, -h         Mostra questo aiuto

La configurazione richiede la conferma esplicita nella TUI.
EOF
}

for arg in "$@"; do
  case "$arg" in
    --yes|-y) die "--yes non è più supportato. Conferma la configurazione dal menu System setup." ;;
    --skip-network) SKIP_NETWORK=1; EN_NETWORK=0; EN_WIFI=0 ;;
    --help|-h) usage; exit 0 ;;
    *) die "Opzione non riconosciuta: $arg" ;;
  esac
done

# --- Distribuzione ---

[[ -r /etc/os-release ]] || die "Impossibile identificare la distribuzione."
. /etc/os-release
DISTRO_FAMILY=""
case " ${ID:-} ${ID_LIKE:-} " in
  *" postmarketos "*|*" alpine "*) DISTRO_FAMILY="alpine" ;;
  *" debian "*|*" ubuntu "*|*" linuxmint "*) DISTRO_FAMILY="debian" ;;
esac
[[ -n "$DISTRO_FAMILY" ]] || die "Distribuzione non supportata: ${PRETTY_NAME:-${ID:-sconosciuta}}. Supportate: Debian, Ubuntu, Linux Mint, postmarketOS, Alpine."

IS_WSL=0
grep -qi microsoft /proc/version 2>/dev/null && IS_WSL=1

has_systemd() { [[ -d /run/systemd/system ]]; }

APT_UPDATED=0
pkg_install() {
  if [[ "$DISTRO_FAMILY" == "debian" ]]; then
    if (( ! APT_UPDATED )); then
      apt-get update -qq || return 1
      APT_UPDATED=1
    fi
    apt-get install -y -qq "$@"
  else
    apk add -q "$@"
  fi
}

backup_file() {
  local file="$1"
  if [[ -e "$file" || -L "$file" ]]; then
    mkdir -p "$BACKUP_DIR$(dirname "$file")" || return 1
    cp -a "$file" "$BACKUP_DIR$file" || return 1
  fi
  return 0
}

# --- Validazione ---

# Converte una netmask IPv4 dotted-decimal in prefisso CIDR.
mask_to_prefix() {
  local mask="$1" IFS=.
  local -a octets
  [[ "$mask" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  read -r -a octets <<< "$mask"
  [[ ${#octets[@]} -eq 4 ]] || return 1
  local prefix=0 seen_zero=0 oct bit
  for oct in "${octets[@]}"; do
    [[ "$oct" =~ ^[0-9]{1,3}$ ]] && (( 10#$oct <= 255 )) || return 1
    for bit in 128 64 32 16 8 4 2 1; do
      if (( (10#$oct & bit) != 0 )); then
        (( seen_zero == 0 )) || return 1
        prefix=$(( prefix + 1 ))
      else
        seen_zero=1
      fi
    done
  done
  printf '%s' "$prefix"
}

parse_mask_or_prefix() {
  local mask="$1"
  if [[ "$mask" =~ ^[0-9]{1,2}$ ]] && (( 10#$mask >= 1 && 10#$mask <= 32 )); then
    printf '%s' "$((10#$mask))"
  else
    mask_to_prefix "$mask"
  fi
}

valid_prefix() { parse_mask_or_prefix "$1" >/dev/null; }

valid_ipv4() {
  local ip="$1" IFS=.
  local -a octets
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  read -r -a octets <<< "$ip"
  [[ ${#octets[@]} -eq 4 ]] || return 1
  local oct
  for oct in "${octets[@]}"; do
    [[ "$oct" =~ ^[0-9]{1,3}$ ]] && (( 10#$oct <= 255 )) || return 1
  done
}

valid_dns_list() {
  local dns="$1" server
  local -a list
  read -r -a list <<< "$dns"
  (( ${#list[@]} > 0 )) || return 1
  for server in "${list[@]}"; do
    valid_ipv4 "$server" || return 1
  done
}

valid_timezone() {
  local tz="$1"
  [[ "$tz" =~ ^[A-Za-z0-9_+-][A-Za-z0-9._+-]*(/[A-Za-z0-9_+-][A-Za-z0-9._+-]*)*$ ]] || return 1
  if [[ -d /usr/share/zoneinfo ]]; then
    [[ -f "/usr/share/zoneinfo/$tz" ]]
  fi
}

valid_locale() { [[ "$1" =~ ^[a-z]{2,3}(_[A-Z]{2})?(\.[A-Za-z0-9-]+)?(@[A-Za-z0-9._-]+)?$ ]]; }
valid_keymap() { [[ "$1" =~ ^[a-zA-Z0-9_-]+(\+[a-zA-Z0-9_-]+)*$ ]]; }
valid_iface()  { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_.:@-]{0,14}$ ]]; }
valid_ssid()   { local s="$1"; (( ${#s} >= 1 && ${#s} <= 32 )); }
valid_psk()    { local p="$1"; (( ${#p} >= 8 && ${#p} <= 63 )) || [[ "$p" =~ ^[0-9A-Fa-f]{64}$ ]]; }

# --- Informazioni di sistema ---

get_interface() {
  local iface
  iface="$(ip -4 route show default 2>/dev/null | awk '$1=="default" && !f {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); f=1}}' || true)"
  if [[ -z "$iface" ]]; then
    iface="$(list_interfaces | grep -Ev '^(docker|br-|veth|wlan|wl)' | head -n1)" || iface=""
  fi
  printf '%s' "$iface"
}

list_interfaces() {
  local d
  for d in /sys/class/net/*; do
    d="${d##*/}"
    case "$d" in lo|"*"|veth*|br-*|docker*|virbr*) continue ;; esac
    printf '%s\n' "$d"
  done
}

iface_addr() {
  ip -4 addr show dev "$1" 2>/dev/null | awk '/inet / && !f {print $2; f=1}' || true
}

networkmanager_active() {
  command -v nmcli >/dev/null 2>&1 && nmcli -t -f RUNNING general 2>/dev/null | grep -q running
}

wifi_device() {
  networkmanager_active || return 0
  nmcli -t -f DEVICE,TYPE device 2>/dev/null | awk -F: '$2=="wifi" && !f {print $1; f=1}' || true
}

SYS_TZ="?" SYS_LANG="?" SYS_KEYMAP="?"
read_system_info() {
  if [[ -L /etc/localtime ]]; then
    SYS_TZ="$(readlink /etc/localtime)"; SYS_TZ="${SYS_TZ#*zoneinfo/}"
  elif [[ -r /etc/timezone ]]; then
    SYS_TZ="$(head -n1 /etc/timezone)"
  fi
  SYS_LANG="${LANG:-?}"
  if [[ -r /etc/default/locale ]]; then
    SYS_LANG="$(sed -n 's/^LANG=//p' /etc/default/locale | tr -d '"' | head -n1)"
  elif [[ -r /etc/locale.conf ]]; then
    SYS_LANG="$(sed -n 's/^LANG=//p' /etc/locale.conf | tr -d '"' | head -n1)"
  fi
  [[ -n "$SYS_LANG" ]] || SYS_LANG="?"
  if [[ -r /etc/default/keyboard ]]; then
    SYS_KEYMAP="$(sed -n 's/^XKBLAYOUT=//p' /etc/default/keyboard | tr -d '"' | head -n1)"
  elif [[ -r /etc/vconsole.conf ]]; then
    SYS_KEYMAP="$(sed -n 's/^KEYMAP=//p' /etc/vconsole.conf | tr -d '"' | head -n1)"
  elif [[ -r /etc/conf.d/loadkmap ]]; then
    SYS_KEYMAP="$(sed -n 's/^KEYMAP=//p' /etc/conf.d/loadkmap | tr -d '"' | head -n1)"
    SYS_KEYMAP="${SYS_KEYMAP##*/}"; SYS_KEYMAP="${SYS_KEYMAP%%.*}"
  fi
  [[ -n "$SYS_KEYMAP" ]] || SYS_KEYMAP="?"
  return 0
}

# Configurazione di rete attuale, letta all'avvio: fa da valore iniziale nelle procedure guidate.
NET_MODE_KNOWN=0
WIFI_CUR_SSID=""
WIFI_PROFILE=""
declare -A WIFI_SAVED=()

nm_unescape() { local s="$1"; s="${s//\\:/:}"; printf '%s' "${s//\\\\/\\}"; }

read_network_state() {
  local iface con method addr="" gw="" dns="" d dns4="" line name type dev s
  iface="$(get_interface)"
  [[ -n "$iface" ]] && NET_IFACE="$iface"

  if networkmanager_active; then
    # Connessioni attive: profilo dell'interfaccia principale e Wi-Fi connesso
    while IFS= read -r line; do
      dev="${line##*:}"; line="${line%:*}"
      type="${line##*:}"; name="$(nm_unescape "${line%:*}")"
      if [[ -n "$iface" && "$dev" == "$iface" && -z "${con:-}" ]]; then con="$name"; fi
      if [[ "$type" == "802-11-wireless" && -z "$WIFI_CUR_SSID" ]]; then
        WIFI_CUR_SSID="$(nmcli -g 802-11-wireless.ssid connection show "$name" 2>/dev/null)" || WIFI_CUR_SSID=""
        WIFI_IFACE="$dev"
      fi
    done < <(nmcli -t -f NAME,TYPE,DEVICE connection show --active 2>/dev/null || true)

    if [[ -n "${con:-}" ]]; then
      method="$(nmcli -g ipv4.method connection show "$con" 2>/dev/null)" || method=""
      case "$method" in
        manual) NET_MODE="static"; NET_MODE_KNOWN=1 ;;
        auto)   NET_MODE="dhcp";   NET_MODE_KNOWN=1 ;;
      esac
    fi
    if [[ -n "$iface" ]]; then
      addr="$(nmcli -g IP4.ADDRESS device show "$iface" 2>/dev/null | head -n1 || true)"
      gw="$(nmcli -g IP4.GATEWAY device show "$iface" 2>/dev/null | head -n1 || true)"
      dns="$(nmcli -g IP4.DNS device show "$iface" 2>/dev/null | head -n1 || true)"
      addr="${addr%% |*}"; dns="${dns//|/ }"
    fi

    # Reti Wi-Fi già salvate in NetworkManager (SSID -> nome profilo)
    while IFS= read -r line; do
      type="${line##*:}"; name="$(nm_unescape "${line%:*}")"
      [[ "$type" == "802-11-wireless" ]] || continue
      s="$(nmcli -g 802-11-wireless.ssid connection show "$name" 2>/dev/null)" || s=""
      if [[ -n "$s" && -z "${WIFI_SAVED[$s]:-}" ]]; then WIFI_SAVED["$s"]="$name"; fi
    done < <(nmcli -t -f NAME,TYPE connection show 2>/dev/null || true)
  elif [[ -n "$iface" ]]; then
    addr="$(iface_addr "$iface")"
    gw="$(ip -4 route show default 2>/dev/null | awk '$1=="default" && !f {for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); f=1}}' || true)"
    dns="$(awk '$1=="nameserver"{printf "%s ", $2}' /etc/resolv.conf 2>/dev/null)" || dns=""
  fi

  if [[ "$addr" == */* ]] && valid_ipv4 "${addr%/*}"; then
    NET_IP="${addr%/*}"; NET_PREFIX="${addr#*/}"
  fi
  if valid_ipv4 "$gw"; then NET_GATEWAY="$gw"; fi
  for d in $dns; do
    if valid_ipv4 "$d"; then dns4+="${dns4:+ }$d"; fi
  done
  if [[ -n "$dns4" ]]; then NET_DNS="$dns4"; fi
  return 0
}

net_summary_string() {
  local mode="DHCP"
  [[ "$NET_MODE" == "static" ]] && mode="statico"
  if (( SKIP_NETWORK )); then
    printf 'bloccata (--skip-network)'
  elif (( ! EN_NETWORK )); then
    printf 'ora: %s' "${NET_IFACE:-?}"
    (( NET_MODE_KNOWN )) && printf ' · %s' "$mode"
    [[ -n "$NET_IP" ]] && printf ' · %s/%s' "$NET_IP" "$NET_PREFIX"
  elif [[ "$NET_MODE" == "dhcp" ]]; then
    printf '%s · DHCP' "${NET_IFACE:-auto}"
  else
    printf '%s · statico · %s/%s gw %s' "${NET_IFACE:-auto}" "${NET_IP:-?}" "${NET_PREFIX:-?}" "${NET_GATEWAY:-?}"
  fi
  return 0
}

wifi_summary_string() {
  if (( SKIP_NETWORK )); then
    printf 'bloccato (--skip-network)'
  elif (( ! EN_WIFI )); then
    if [[ -n "$WIFI_CUR_SSID" ]]; then printf 'ora: connesso a %s' "$WIFI_CUR_SSID"
    else printf 'ora: non connesso'; fi
  elif [[ -n "$WIFI_PROFILE" ]]; then
    printf '%s · rete salvata' "$WIFI_SSID"
  else
    printf '%s%s' "$WIFI_SSID" "$( (( WIFI_SECURED )) && printf ' · protetta' || printf ' · aperta')"
  fi
  return 0
}

# =====================================================================
# Interfaccia testuale (TUI)
# =====================================================================

UI_LINES=24 UI_COLS=80 UI_W=76 UI_IN=72 UI_ML=2 UI_ROWS=10
UI_RESULT="" UI_INDEX=-1 KEY="" KEY_CHAR="" UI_REP="" UI_T=""
UI_MANUAL="✎ Inserisci a mano…"
declare -a UI_WRAPPED=()

tui_init() {
  [[ -t 0 && -t 1 ]] || return 1
  # Serve un locale UTF-8 funzionante per contare i caratteri dei bordi:
  # se quello attuale non lo è (o non è generato), si usa C.UTF-8.
  local probe="✓"
  if (( ${#probe} != 1 )); then LC_ALL=C.UTF-8; fi
  TUI_STTY="$(stty -g 2>/dev/null)" || TUI_STTY=""
  stty -echo 2>/dev/null || true
  printf '\033[?1049h\033[?25l'
  TUI_ACTIVE=1
  TUI_USED=1
}

ui_size() {
  local sz=""
  sz="$(stty size 2>/dev/null)" || sz=""
  UI_LINES="${sz% *}"; UI_COLS="${sz#* }"
  [[ "$UI_LINES" =~ ^[0-9]+$ && "$UI_LINES" -gt 0 ]] || UI_LINES=24
  [[ "$UI_COLS" =~ ^[0-9]+$ && "$UI_COLS" -gt 0 ]] || UI_COLS=80
  UI_W=$(( UI_COLS - 4 ))
  if (( UI_W > 78 )); then UI_W=78; fi
  if (( UI_W < 40 )); then UI_W=40; fi
  UI_IN=$(( UI_W - 4 ))
  UI_ML=$(( (UI_COLS - UI_W) / 2 ))
  if (( UI_ML < 0 )); then UI_ML=0; fi
  UI_ROWS=$(( UI_LINES - 13 ))
  if (( UI_ROWS < 3 )); then UI_ROWS=3; fi
  return 0
}

# Ripete un carattere n volte -> UI_REP
ui_rep() {
  local ch="$1" n="$2"
  if (( n < 0 )); then n=0; fi
  printf -v UI_REP '%*s' "$n" ''
  UI_REP="${UI_REP// /$ch}"
}

# Tronca un testo semplice -> UI_T
ui_trunc() {
  local s="${1//[[:cntrl:]]/ }" n="$2"
  if (( ${#s} > n )); then
    if (( n > 1 )); then UI_T="${s:0:n-1}…"; else UI_T="${s:0:n}"; fi
  else
    UI_T="$s"
  fi
}

# Riempie con spazi fino a n caratteri visibili -> UI_T
ui_padr() {
  local s="$1" n="$2"
  ui_trunc "$s" "$n"
  ui_rep ' ' $(( n - ${#UI_T} ))
  UI_T+="$UI_REP"
}

# A capo automatico -> UI_WRAPPED
ui_wrap() {
  local text="$1" width="$2" line="" word
  local -a words
  UI_WRAPPED=()
  read -r -a words <<< "$text" || true
  for word in "${words[@]}"; do
    if [[ -z "$line" ]]; then
      line="$word"
    elif (( ${#line} + 1 + ${#word} <= width )); then
      line+=" $word"
    else
      UI_WRAPPED+=("$line"); line="$word"
    fi
  done
  [[ -n "$line" ]] && UI_WRAPPED+=("$line")
  return 0
}

# ui_draw TITOLO PERCORSO DESCRIZIONE AIUTO righe...
ui_draw() {
  local title="$1" crumb="$2" desc="$3" help="$4"; shift 4
  local out=$'\033[H' m left right plain pad line gap i nl=$'\n' clr=$'\033[K'
  printf -v m '%*s' "$UI_ML" ''

  _bl() { # riga dentro al riquadro (può contenere sequenze ANSI)
    plain="${1//$'\033'\[*([0-9;])m/}"
    pad=$(( UI_IN - ${#plain} ))
    if (( pad < 0 )); then pad=0; fi
    printf -v gap '%*s' "$pad" ''
    out+="${m}${C_DIM}│${C_RESET} $1${gap} ${C_DIM}│${C_RESET}${clr}${nl}"
  }

  left=" ◆ linux-setup ${SCRIPT_VERSION}"
  right="${PRETTY_NAME:-$ID} "
  if (( IS_WSL )); then right="${PRETTY_NAME:-$ID} (WSL) "; fi
  if (( ${#left} + ${#right} >= UI_COLS )); then right=""; fi
  ui_rep ' ' $(( UI_COLS - ${#left} - ${#right} ))
  out+="${C_HEAD}${left}${UI_REP}${right}${C_RESET}${clr}${nl}${clr}${nl}"

  ui_trunc "$title" $(( UI_W - 8 ))
  title="$UI_T"
  ui_rep '─' $(( UI_W - 5 - ${#title} ))
  out+="${m}${C_DIM}╭─${C_RESET} ${C_BOLD}${C_CYAN}${title}${C_RESET} ${C_DIM}${UI_REP}╮${C_RESET}${clr}${nl}"
  ui_trunc "$crumb" "$UI_IN"
  _bl "${C_DIM}${UI_T}${C_RESET}"
  _bl ""
  for line in "$@"; do _bl "$line"; done
  _bl ""
  if [[ -n "$desc" ]]; then
    ui_rep '─' $(( UI_W - 2 ))
    out+="${m}${C_DIM}├${UI_REP}┤${C_RESET}${clr}${nl}"
    ui_wrap "$desc" "$UI_IN"
    i=0
    for line in "${UI_WRAPPED[@]}"; do
      (( i < 3 )) || break
      _bl "${C_DIM}${line}${C_RESET}"
      i=$(( i + 1 ))
    done
  fi
  ui_rep '─' $(( UI_W - 2 ))
  out+="${m}${C_DIM}╰${UI_REP}╯${C_RESET}${clr}${nl}"
  ui_trunc "$help" "$UI_COLS"
  ui_rep ' ' $(( (UI_COLS - ${#UI_T}) / 2 ))
  out+="${UI_REP}${C_DIM}${UI_T}${C_RESET}${clr}"
  out+=$'\033[J'
  printf '%s' "$out"
}

# Legge un tasto -> KEY (UP DOWN LEFT RIGHT HOME END PGUP PGDN ENTER ESC BACKSPACE TAB SPACE CHAR) e KEY_CHAR
read_key() {
  local k="" c="" s=""
  KEY="" KEY_CHAR=""
  if ! IFS= read -rsn1 k; then
    KEY="EOF"; return 0
  fi
  case "$k" in
    $'\033')
      if IFS= read -rsn1 -t 0.05 c; then
        if [[ "$c" == "[" || "$c" == "O" ]]; then
          while IFS= read -rsn1 -t 0.05 c; do
            s+="$c"
            [[ "$c" == [A-Za-z~] ]] && break
          done
          case "$s" in
            A) KEY=UP ;; B) KEY=DOWN ;; C) KEY=RIGHT ;; D) KEY=LEFT ;;
            H|1~|7~) KEY=HOME ;; F|4~|8~) KEY=END ;;
            5~) KEY=PGUP ;; 6~) KEY=PGDN ;; Z) KEY=BTAB ;;
            *) KEY=NONE ;;
          esac
        else
          KEY=ESC
        fi
      else
        KEY=ESC
      fi
      ;;
    "") KEY=ENTER ;;
    $'\r'|$'\n') KEY=ENTER ;;
    $'\177'|$'\b') KEY=BACKSPACE ;;
    $'\t') KEY=TAB ;;
    " ") KEY=SPACE ;;
    $'\025') KEY=CLEAR ;; # Ctrl+U
    [[:cntrl:]]) KEY=NONE ;;
    *) KEY=CHAR; KEY_CHAR="$k" ;;
  esac
  return 0
}

# Lista con selezione, scorrimento e filtro.
# ui_list TITOLO PERCORSO DESCRIZIONE CORRENTE FILTRABILE N_FISSI opzioni...
# Le ultime N_FISSI opzioni restano sempre visibili (es. "Inserisci a mano").
# Esito: 0 = scelta (UI_RESULT, UI_INDEX), 1 = indietro.
ui_list() {
  local title="$1" crumb="$2" desc="$3" current="$4" filterable="$5" fixed="$6"; shift 6
  local -a all=("$@") view body
  local total=${#all[@]} filter="" idx=0 top=0 n i j maxv label mark row help
  local nfree=$(( total - fixed ))

  for (( i=0; i<total; i++ )); do
    if [[ "${all[$i]}" == "$current" ]]; then idx=$i; break; fi
  done
  local want=$idx

  while true; do
    view=()
    for (( i=0; i<nfree; i++ )); do
      if [[ -z "$filter" || "${all[$i],,}" == *"${filter,,}"* ]]; then view+=("$i"); fi
    done
    for (( i=nfree; i<total; i++ )); do view+=("$i"); done
    n=${#view[@]}

    if (( want >= 0 )); then
      idx=0
      for (( j=0; j<n; j++ )); do
        if (( view[j] == want )); then idx=$j; break; fi
      done
      want=-1
    fi
    if (( idx >= n )); then idx=$(( n - 1 )); fi
    if (( idx < 0 )); then idx=0; fi

    ui_size
    maxv=$UI_ROWS
    if (( filterable )); then maxv=$(( maxv - 2 )); fi
    if (( maxv < 3 )); then maxv=3; fi
    if (( idx < top )); then top=$idx; fi
    if (( idx >= top + maxv )); then top=$(( idx - maxv + 1 )); fi
    if (( top > n - maxv )); then top=$(( n - maxv )); fi
    if (( top < 0 )); then top=0; fi

    body=()
    if (( filterable )); then
      ui_trunc "$filter" $(( UI_IN - 12 ))
      body+=("${C_DIM}Cerca:${C_RESET} ${C_FIELD} ${UI_T}█ ${C_RESET}" "")
    fi
    if (( n == 0 )); then
      body+=("${C_DIM}  Nessun risultato.${C_RESET}")
    fi
    for (( j=top; j<top+maxv && j<n; j++ )); do
      label="${all[${view[$j]}]}"
      mark=" "
      [[ "$label" == "$current" ]] && mark="●"
      if (( j == idx )); then
        ui_padr " ▶ ${mark} ${label}" "$UI_IN"
        body+=("${C_SEL}${UI_T}${C_RESET}")
      else
        ui_trunc "   ${mark} ${label}" "$UI_IN"
        body+=("$UI_T")
      fi
    done
    row="$(( n == 0 ? 0 : idx + 1 ))/${n}"
    if (( top > 0 )); then row+="  ↑"; fi
    if (( top + maxv < n )); then row+="  ↓"; fi
    body+=("${C_DIM}$(printf '%*s' "$UI_IN" "$row")${C_RESET}")

    if (( filterable )); then
      help="↑↓ sposta · digita per cercare · Invio/→ scegli · Esc/← indietro"
    else
      help="↑↓ sposta · Invio/→ scegli · Esc/←/Backspace indietro"
    fi
    ui_draw "$title" "$crumb" "$desc" "$help" "${body[@]}"
    read_key
    case "$KEY" in
      UP)   if (( n > 0 )); then idx=$(( (idx - 1 + n) % n )); fi ;;
      DOWN) if (( n > 0 )); then idx=$(( (idx + 1) % n )); fi ;;
      PGUP) idx=$(( idx - maxv )) ;;
      PGDN) idx=$(( idx + maxv )) ;;
      HOME) idx=0 ;;
      END)  idx=$(( n - 1 )) ;;
      ENTER|RIGHT|TAB)
        if (( n > 0 )); then
          UI_INDEX=${view[$idx]}
          UI_RESULT="${all[$UI_INDEX]}"
          return 0
        fi
        ;;
      ESC|LEFT|EOF) return 1 ;;
      BACKSPACE)
        if [[ -n "$filter" ]]; then filter="${filter%?}"; idx=0; else return 1; fi
        ;;
      CLEAR) filter=""; idx=0 ;;
      SPACE) if (( filterable )); then filter+=" "; idx=0; fi ;;
      CHAR)
        if (( filterable )); then
          filter+="$KEY_CHAR"; idx=0
        else
          case "$KEY_CHAR" in
            k) if (( n > 0 )); then idx=$(( (idx - 1 + n) % n )); fi ;;
            j) if (( n > 0 )); then idx=$(( (idx + 1) % n )); fi ;;
            q|h) return 1 ;;
            l) if (( n > 0 )); then UI_INDEX=${view[$idx]}; UI_RESULT="${all[$UI_INDEX]}"; return 0; fi ;;
          esac
        fi
        ;;
    esac
  done
}

# Campo di testo con validazione.
# ui_input TITOLO PERCORSO DESCRIZIONE VALORE VALIDATORE ERRORE [segreto]
# Esito: 0 = confermato (UI_RESULT), 1 = indietro.
ui_input() {
  local title="$1" crumb="$2" desc="$3" value="$4" validator="$5" errmsg="$6" secret="${7:-0}"
  local msg="" shown
  while true; do
    ui_size
    if (( secret )); then
      ui_rep '•' "${#value}"; shown="$UI_REP"
    else
      shown="$value"
    fi
    if (( ${#shown} > UI_IN - 6 )); then shown="…${shown: -$(( UI_IN - 7 ))}"; fi
    ui_padr "${shown}█" $(( UI_IN - 4 ))
    local -a body=("" "  ${C_FIELD} ${UI_T} ${C_RESET}" "")
    if [[ -n "$msg" ]]; then
      body+=("  ${C_RED}✗ ${msg}${C_RESET}")
    else
      body+=("")
    fi
    ui_draw "$title" "$crumb" "$desc" "Invio conferma · Esc indietro · Backspace cancella · Ctrl+U svuota" "${body[@]}"
    read_key
    case "$KEY" in
      ENTER)
        if [[ -z "$validator" ]] || "$validator" "$value"; then
          UI_RESULT="$value"; return 0
        fi
        msg="$errmsg"
        ;;
      ESC|EOF) return 1 ;;
      BACKSPACE) value="${value%?}"; msg="" ;;
      CLEAR) value=""; msg="" ;;
      SPACE) value+=" "; msg="" ;;
      CHAR) value+="$KEY_CHAR"; msg="" ;;
    esac
  done
}

# Domanda sì/no. ui_confirm TITOLO TESTO [default: 1 = No]
ui_confirm() {
  local title="$1" text="$2" sel="${3:-1}" yes no line
  while true; do
    ui_size
    local -a body=()
    ui_wrap "$text" $(( UI_IN - 2 ))
    for line in "${UI_WRAPPED[@]}"; do body+=("  $line"); done
    if (( sel == 0 )); then yes="${C_BTN}  Sì  ${C_RESET}"; no="${C_DIM}[ No ]${C_RESET}"
    else yes="${C_DIM}[ Sì ]${C_RESET}"; no="${C_BTN}  No  ${C_RESET}"; fi
    body+=("" "        ${yes}      ${no}")
    ui_draw "$title" "Conferma" "" "←→ scegli · Invio conferma · s/n · Esc annulla" "${body[@]}"
    read_key
    case "$KEY" in
      LEFT) sel=0 ;;
      RIGHT) sel=1 ;;
      TAB|BTAB|UP|DOWN) sel=$(( 1 - sel )) ;;
      ENTER) return "$sel" ;;
      ESC|EOF) return 1 ;;
      CHAR)
        case "$KEY_CHAR" in
          s|S|y|Y) return 0 ;;
          n|N|q) return 1 ;;
        esac
        ;;
    esac
  done
}

# Messaggio informativo; qualsiasi tasto torna indietro.
ui_message() {
  local title="$1" crumb="$2" text="$3" line
  ui_size
  local -a body=()
  ui_wrap "$text" $(( UI_IN - 2 ))
  for line in "${UI_WRAPPED[@]}"; do body+=("  $line"); done
  ui_draw "$title" "$crumb" "" "Premi un tasto per tornare indietro" "${body[@]}"
  read_key
  return 0
}

ui_wait() {
  ui_size
  ui_draw "$1" "$2" "" "Attendere…" "" "  ${C_CYAN}⟳${C_RESET} $3"
}

# Lista di valori + inserimento manuale (fuso, locale, tastiera).
# ui_pick TITOLO DESCRIZIONE CORRENTE VALIDATORE ERRORE ESEMPIO opzioni...
ui_pick() {
  local title="$1" desc="$2" current="$3" validator="$4" errmsg="$5" example="$6"; shift 6
  local crumb="Menu › ${title}"
  while true; do
    ui_list "$title" "$crumb" "$desc" "$current" 1 1 "$@" "$UI_MANUAL" || return 1
    if [[ "$UI_RESULT" != "$UI_MANUAL" ]]; then
      return 0
    fi
    if ui_input "$title" "${crumb} › Inserisci a mano" "Esempio: ${example}" "$current" "$validator" "$errmsg"; then
      return 0
    fi
    # Esc dal campo manuale: si torna alla lista
  done
}

list_timezones() {
  if has_systemd && command -v timedatectl >/dev/null 2>&1; then
    timedatectl list-timezones 2>/dev/null && return 0
  fi
  if [[ -d /usr/share/zoneinfo ]]; then
    (cd /usr/share/zoneinfo && find . -type f 2>/dev/null | sed 's|^\./||' \
      | grep -E '^((Africa|America|Antarctica|Arctic|Asia|Atlantic|Australia|Europe|Indian|Pacific)/|UTC$)' | sort) && return 0
  fi
  printf '%s\n' Europe/Rome Europe/Berlin Europe/Paris Europe/Zurich Europe/London Europe/Madrid UTC America/New_York
}

list_locales() {
  local out=""
  if [[ -r /usr/share/i18n/SUPPORTED ]]; then
    out="$(awk '$2=="UTF-8"{print $1}' /usr/share/i18n/SUPPORTED)" || out=""
  fi
  if [[ -n "$out" ]]; then
    printf '%s\n' "$out"
  else
    printf '%s\n' it_IT.UTF-8 en_US.UTF-8 en_GB.UTF-8 de_DE.UTF-8 fr_FR.UTF-8 es_ES.UTF-8 pt_PT.UTF-8 de_CH.UTF-8 C.UTF-8
  fi
}

list_keymaps() {
  local out=""
  if command -v localectl >/dev/null 2>&1; then
    out="$(localectl list-x11-keymap-layouts 2>/dev/null)" || out=""
  fi
  if [[ -z "$out" && -d /usr/share/bkeymaps ]]; then
    out="$(ls /usr/share/bkeymaps 2>/dev/null)" || out=""
  fi
  if [[ -n "$out" ]]; then
    printf '%s\n' "$out"
  else
    printf '%s\n' it us gb de fr ch es pt
  fi
}

edit_timezone() {
  local -a opts
  mapfile -t opts < <(list_timezones)
  if ui_pick "Fuso orario" "Digita per filtrare, es. \"rome\". Nel sistema ora: ${SYS_TZ}." \
      "$TIMEZONE" valid_timezone "Fuso orario non valido o non presente in /usr/share/zoneinfo." "Europe/Rome" "${opts[@]}"; then
    TIMEZONE="$UI_RESULT"; EN_TIMEZONE=1
  fi
  return 0
}

edit_locale() {
  local -a opts
  mapfile -t opts < <(list_locales)
  if ui_pick "Locale" "Lingua e formati (date, numeri, valuta). Digita per filtrare, es. \"it_\". Nel sistema ora: ${SYS_LANG}." \
      "$LOCALE" valid_locale "Formato non valido: usa lingua_PAESE.UTF-8." "it_IT.UTF-8" "${opts[@]}"; then
    LOCALE="$UI_RESULT"; EN_LOCALE=1
  fi
  return 0
}

edit_keyboard() {
  local -a opts
  mapfile -t opts < <(list_keymaps)
  if ui_pick "Tastiera" "Layout per console e X11. Digita per filtrare. Nel sistema ora: ${SYS_KEYMAP}." \
      "$KEYMAP" valid_keymap "Codice layout non valido." "it" "${opts[@]}"; then
    KEYMAP="$UI_RESULT"; EN_KEYBOARD=1
  fi
  return 0
}

# Procedura guidata rete IPv4: ogni passo torna a quello precedente con Esc/←.
edit_network() {
  if (( SKIP_NETWORK )); then
    ui_message "Rete" "Menu › Rete" "La configurazione di rete è bloccata dall'opzione --skip-network."
    return 0
  fi
  local -a ifaces labels
  local step=0 steps i addr pfx v
  local iface="$NET_IFACE" mode="$NET_MODE" ip="${NET_IP:-}" prefix="${NET_PREFIX:-24}" gw="${NET_GATEWAY:-}" dns="$NET_DNS"
  mapfile -t ifaces < <(list_interfaces)
  [[ -n "$iface" ]] || iface="$(get_interface)"
  local note=""
  if (( IS_WSL )); then note=" In WSL la rete è gestita da Windows: di solito non va modificata."; fi

  while true; do
    if [[ "$mode" == "static" ]]; then steps=6; else steps=2; fi
    local crumb="Menu › Rete › Passo $(( step + 1 )) di ${steps}"
    case "$step" in
      0)
        labels=()
        for i in "${ifaces[@]}"; do
          addr="$(iface_addr "$i")"
          labels+=("$(printf '%-12s %s' "$i" "${addr:-senza IPv4}")")
        done
        local cur=""
        for i in "${labels[@]}"; do [[ "${i%% *}" == "$iface" ]] && cur="$i"; done
        ui_list "Interfaccia di rete" "$crumb" "Scegli la scheda da configurare.${note}" "$cur" 0 1 "${labels[@]}" "$UI_MANUAL" || return 0
        if [[ "$UI_RESULT" == "$UI_MANUAL" ]]; then
          ui_input "Interfaccia di rete" "$crumb › Inserisci a mano" "Nome interfaccia, es. eth0, enp3s0, wlan0." "$iface" valid_iface "Nome interfaccia non valido." || continue
          iface="$UI_RESULT"
        else
          iface="${ifaces[$UI_INDEX]}"
        fi
        step=1
        ;;
      1)
        local mcur="DHCP (automatico)" cur_desc=""
        if [[ "$iface" == "$NET_IFACE" && -n "$NET_IP" ]]; then
          cur_desc="Ora: $( (( NET_MODE_KNOWN )) && { [[ "$NET_MODE" == "static" ]] && printf 'statico ' || printf 'DHCP '; } ; true)${NET_IP}/${NET_PREFIX} gw ${NET_GATEWAY:-?} dns ${NET_DNS}."
        fi
        [[ "$mode" == "static" ]] && mcur="Statico (manuale)"
        if ! ui_list "Modalità IPv4 · ${iface}" "$crumb" "DHCP riceve l'indirizzo dal router. Statico richiede IP, netmask, gateway e DNS. ${cur_desc}" \
            "$mcur" 0 0 "DHCP (automatico)" "Statico (manuale)"; then
          step=0; continue
        fi
        if (( UI_INDEX == 0 )); then
          mode="dhcp"; break
        fi
        mode="static"; step=2
        ;;
      2)
        if ui_input "Indirizzo IPv4 · ${iface}" "$crumb" "Esempio: 192.168.1.50" "${ip:-192.168.1.50}" valid_ipv4 "Indirizzo IPv4 non valido."; then
          ip="$UI_RESULT"; step=3
        else step=1; fi
        ;;
      3)
        if ui_input "Netmask · ${iface}" "$crumb" "Prefisso (24) oppure netmask (255.255.255.0)." "$prefix" valid_prefix "Netmask o prefisso non valido."; then
          prefix="$(parse_mask_or_prefix "$UI_RESULT")"; step=4
        else step=2; fi
        ;;
      4)
        v="$gw"
        if [[ -z "$v" ]]; then v="${ip%.*}.1"; fi
        if ui_input "Gateway · ${iface}" "$crumb" "Di solito l'indirizzo del router, es. 192.168.1.1" "$v" valid_ipv4 "Gateway IPv4 non valido."; then
          gw="$UI_RESULT"; step=5
        else step=3; fi
        ;;
      5)
        if ui_input "Server DNS · ${iface}" "$crumb" "Uno o più indirizzi separati da spazio, es. 1.1.1.1 8.8.8.8" "$dns" valid_dns_list "Uno o più DNS non sono IPv4 validi."; then
          dns="$UI_RESULT"; break
        else step=4; fi
        ;;
    esac
  done

  NET_IFACE="$iface"; NET_MODE="$mode"; NET_IP="$ip"; NET_PREFIX="$prefix"; NET_GATEWAY="$gw"; NET_DNS="$dns"
  EN_NETWORK=1
  return 0
}

# Procedura guidata Wi-Fi tramite NetworkManager.
edit_wifi() {
  if (( SKIP_NETWORK )); then
    ui_message "Wi-Fi" "Menu › Wi-Fi" "La configurazione Wi-Fi è bloccata dall'opzione --skip-network."
    return 0
  fi
  local dev
  dev="$(wifi_device)"
  if [[ -z "$dev" ]]; then
    local why="Serve NetworkManager attivo (nmcli) e una scheda Wi-Fi."
    if (( IS_WSL )); then why="In WSL il Wi-Fi è gestito da Windows: qui non c'è nessuna scheda Wi-Fi da configurare."
    elif ! command -v nmcli >/dev/null 2>&1; then why+=" nmcli non è installato."
    elif ! networkmanager_active; then why+=" NetworkManager non è in esecuzione."
    else why+=" Nessuna scheda Wi-Fi trovata."; fi
    ui_message "Wi-Fi non disponibile" "Menu › Wi-Fi" "$why"
    return 0
  fi

  local step=0 ssid="${WIFI_SSID:-$WIFI_CUR_SSID}" psk="$WIFI_PSK" secured="$WIFI_SECURED" hidden="$WIFI_HIDDEN" profile="$WIFI_PROFILE" state
  local -a ssids secs labels
  local scanned=0 line s sig sec bars i cur
  local rescan="↻ Cerca di nuovo" manual="✎ Rete nascosta (inserisci il nome)…"

  while true; do
    local crumb="Menu › Wi-Fi › Passo $(( step + 1 )) di 2"
    case "$step" in
      0)
        if (( ! scanned )); then
          ui_wait "Wi-Fi" "$crumb" "Ricerca delle reti Wi-Fi su ${dev}…"
          ssids=(); secs=(); labels=()
          while IFS= read -r line; do
            IFS=: read -r sig sec s <<< "$line" || true
            s="${s//\\:/:}"
            [[ -n "$s" ]] || continue
            for i in "${ssids[@]}"; do [[ "$i" == "$s" ]] && continue 2; done
            [[ "$sig" =~ ^[0-9]+$ ]] || sig=0
            if   (( sig >= 75 )); then bars="▂▄▆█"
            elif (( sig >= 50 )); then bars="▂▄▆ "
            elif (( sig >= 25 )); then bars="▂▄  "
            else bars="▂   "; fi
            [[ "$sec" == "--" ]] && sec=""
            ssids+=("$s"); secs+=("$sec")
            ui_trunc "$s" 28
            state=""
            if [[ "$s" == "$WIFI_CUR_SSID" ]]; then state="connessa"
            elif [[ -n "${WIFI_SAVED[$s]:-}" ]]; then state="salvata"; fi
            ui_trunc "${sec:-aperta}" 10
            labels+=("$(printf '%-28s %s %3s%%  %-10s %s' "${s:0:28}" "$bars" "$sig" "$UI_T" "$state")")
          done < <(nmcli -t -f SIGNAL,SECURITY,SSID device wifi list ifname "$dev" --rescan yes 2>/dev/null | sort -t: -k1,1nr || true)
          scanned=1
        fi
        cur=""
        for i in "${!ssids[@]}"; do [[ "${ssids[$i]}" == "$ssid" ]] && cur="${labels[$i]}"; done
        ui_list "Reti Wi-Fi · ${dev}" "$crumb" "$( (( ${#ssids[@]} == 1 )) && printf '1 rete trovata' || printf '%s reti trovate' "${#ssids[@]}"). Digita per filtrare per nome." "$cur" 1 2 "${labels[@]}" "$rescan" "$manual" || return 0
        if [[ "$UI_RESULT" == "$rescan" ]]; then
          scanned=0; continue
        elif [[ "$UI_RESULT" == "$manual" ]]; then
          ui_input "Rete nascosta" "$crumb › Nome rete" "Nome esatto della rete (SSID)." "$( (( hidden )) && printf %s "$ssid" || true)" valid_ssid "Il nome deve avere da 1 a 32 caratteri." || continue
          [[ "$UI_RESULT" == "$ssid" ]] || psk=""
          ssid="$UI_RESULT"; hidden=1; secured=1
        else
          if [[ "${ssids[$UI_INDEX]}" == "$WIFI_CUR_SSID" ]]; then
            ui_message "Wi-Fi" "$crumb" "Sei già connesso a \"$WIFI_CUR_SSID\": nessuna modifica da fare."
            EN_WIFI=0
            return 0
          fi
          [[ "${ssids[$UI_INDEX]}" == "$ssid" ]] || psk=""
          ssid="${ssids[$UI_INDEX]}"; hidden=0
          if [[ -n "${secs[$UI_INDEX]}" ]]; then secured=1; else secured=0; fi
        fi
        # Rete già salvata in NetworkManager: si riusa il profilo, senza chiedere la password
        profile="${WIFI_SAVED[$ssid]:-}"
        if [[ -n "$profile" ]]; then psk=""; break; fi
        if (( secured )); then step=1; else psk=""; break; fi
        ;;
      1)
        if ui_input "Password Wi-Fi · ${ssid}" "$crumb" "Password della rete (8-63 caratteri). Non viene mostrata né salvata nel log." \
            "$psk" valid_psk "La password deve avere da 8 a 63 caratteri." 1; then
          psk="$UI_RESULT"; break
        fi
        step=0
        ;;
    esac
  done

  WIFI_IFACE="$dev"; WIFI_SSID="$ssid"; WIFI_PSK="$psk"; WIFI_SECURED="$secured"; WIFI_HIDDEN="$hidden"; WIFI_PROFILE="$profile"
  EN_WIFI=1
  return 0
}

# Riepilogo finale: 0 = applica, 1 = torna al menu
tui_summary_screen() {
  local sel=0 i
  local -a names vals ens
  while true; do
    ui_size
    names=("Fuso orario" "Locale" "Tastiera" "Rete IPv4" "Wi-Fi")
    vals=("$TIMEZONE" "$LOCALE" "$KEYMAP" "$(net_summary_string)" "$(wifi_summary_string)")
    ens=("$EN_TIMEZONE" "$EN_LOCALE" "$EN_KEYBOARD" "$(( EN_NETWORK && !SKIP_NETWORK ))" "$(( EN_WIFI && !SKIP_NETWORK ))")
    local -a body=()
    for i in 0 1 2 3 4; do
      ui_padr "${names[$i]}" 13
      if (( ens[i] )); then
        local v="$UI_T"
        ui_trunc "${vals[$i]}" $(( UI_IN - 22 ))
        body+=("  ${C_GREEN}✓${C_RESET} ${v}  ${C_BOLD}${UI_T}${C_RESET}")
      else
        body+=("  ${C_DIM}–${C_RESET} ${C_DIM}${UI_T}  nessuna modifica${C_RESET}")
      fi
    done
    body+=("")
    if (( EN_NETWORK && !SKIP_NETWORK )); then
      body+=("  ${C_YELLOW}⚠ La rete verrà riconfigurata: la connessione può cadere.${C_RESET}")
    fi
    if (( EN_WIFI && !SKIP_NETWORK )); then
      body+=("  ${C_YELLOW}⚠ Verrà avviata la connessione Wi-Fi a \"${WIFI_SSID}\".${C_RESET}")
    fi
    if (( EUID != 0 )); then
      body+=("  ${C_YELLOW}⚠ Non sei root: rilancia con sudo (o doas).${C_RESET}")
    fi
    body+=("")
    if (( sel == 0 )); then
      ui_padr " ▶ Applica configurazione" 30; body+=("${C_SEL}${UI_T}${C_RESET}")
      body+=("    Torna al menu")
    else
      body+=("    Applica configurazione")
      ui_padr " ◀ Torna al menu" 30; body+=("${C_SEL}${UI_T}${C_RESET}")
    fi
    ui_draw "Riepilogo" "Menu › Riepilogo" "Prima di modificare, i file di configurazione vengono salvati in /var/backups/linux-setup." \
      "↑↓ scegli · Invio conferma · Esc/← torna al menu" "${body[@]}"
    read_key
    case "$KEY" in
      UP|DOWN|TAB|BTAB) sel=$(( 1 - sel )) ;;
      ENTER|RIGHT) return "$sel" ;;
      ESC|LEFT|BACKSPACE|EOF) return 1 ;;
      CHAR)
        case "$KEY_CHAR" in
          k|j) sel=$(( 1 - sel )) ;;
          q|h) return 1 ;;
        esac
        ;;
    esac
  done
}

# Azione della voce selezionata nel menu: 0 = applica (riepilogo confermato)
run_tui_enter() {
  case "$1" in
    0) edit_timezone ;;
    1) edit_locale ;;
    2) edit_keyboard ;;
    3) edit_network ;;
    4) edit_wifi ;;
    5) if tui_summary_screen && ui_confirm "System setup" "Applicare adesso i moduli selezionati nel riepilogo?"; then return 0; fi ;;
  esac
  return 1
}

# La bozza è locale a questa apertura del menu. Tornare indietro la scarta.
edit_system_setup() {
  local TIMEZONE="$TIMEZONE" LOCALE="$LOCALE" KEYMAP="$KEYMAP"
  local EN_TIMEZONE=1 EN_LOCALE=1 EN_KEYBOARD=1 EN_NETWORK=0 EN_WIFI=0
  local NET_IFACE="" NET_MODE=dhcp NET_IP="" NET_PREFIX="" NET_GATEWAY="" NET_DNS="$NET_DNS" NET_MODE_KNOWN=0
  local WIFI_IFACE="" WIFI_SSID="" WIFI_PSK="" WIFI_SECURED=1 WIFI_HIDDEN=0 WIFI_CUR_SSID="" WIFI_PROFILE=""
  local -A WIFI_SAVED=()
  read_system_info
  if (( ! SKIP_NETWORK )); then read_network_state; fi
  local cursor=0 total=7 i active
  local -a names vals ens descs
  names=("Fuso orario" "Locale" "Tastiera" "Rete IPv4" "Wi-Fi")
  descs=(
    "Fuso orario di sistema. Invio per scegliere dalla lista, Spazio per includerlo o escluderlo."
    "Lingua e formati di sistema; su Debian genera il locale, su postmarketOS/Alpine usa musl-locales."
    "Layout di tastiera per console e X11. Sulle interfacce grafiche mobili si imposta anche dalle impostazioni."
    "Indirizzo IPv4 via NetworkManager o Netplan: DHCP o statico. Può interrompere la connessione."
    "Connessione a una rete Wi-Fi tramite NetworkManager, con ricerca delle reti vicine."
    "Mostra il riepilogo; da lì confermi e applichi."
    "Torna al menu principale e scarta la bozza."
  )
  while true; do
    ui_size
    vals=("$TIMEZONE" "$LOCALE" "$KEYMAP" "$(net_summary_string)" "$(wifi_summary_string)")
    ens=("$EN_TIMEZONE" "$EN_LOCALE" "$EN_KEYBOARD" "$(( EN_NETWORK && !SKIP_NETWORK ))" "$(( EN_WIFI && !SKIP_NETWORK ))")
    active=0
    local -a body=()
    for i in 0 1 2 3 4; do
      local chk="[ ]" plainrow
      (( ens[i] )) && { chk="[✓]"; active=$(( active + 1 )); }
      ui_padr "${names[$i]}" 12
      local nm="$UI_T"
      ui_trunc "${vals[$i]}" $(( UI_IN - 22 ))
      if (( i == cursor )); then
        ui_padr " ▶ ${chk} ${nm}  ${UI_T}" "$UI_IN"
        body+=("${C_SEL}${UI_T}${C_RESET}")
      elif (( ens[i] )); then
        body+=("   ${C_GREEN}${chk}${C_RESET} ${nm}  ${C_BOLD}${UI_T}${C_RESET}")
      else
        body+=("   ${C_DIM}${chk} ${nm}  ${UI_T}${C_RESET}")
      fi
    done
    body+=("")
    if (( cursor == 5 )); then ui_padr " ▶ Riepilogo e applica…" "$UI_IN"; body+=("${C_SEL}${UI_T}${C_RESET}")
    else body+=("   ${C_CYAN}Riepilogo e applica…${C_RESET}"); fi
    if (( cursor == 6 )); then ui_padr " ▶ Indietro · scarta bozza" "$UI_IN"; body+=("${C_SEL}${UI_T}${C_RESET}")
    else body+=("   ${C_DIM}Indietro · scarta bozza${C_RESET}"); fi

    ui_draw "System setup" "Menu › System setup · ${active} moduli selezionati" "${descs[$cursor]}" \
      "↑↓ sposta · Spazio attiva · Invio modifica · Esc torna al menu" "${body[@]}"
    read_key
    case "$KEY" in
      UP) cursor=$(( (cursor - 1 + total) % total )) ;;
      DOWN|TAB) cursor=$(( (cursor + 1) % total )) ;;
      BTAB) cursor=$(( (cursor - 1 + total) % total )) ;;
      HOME|PGUP) cursor=0 ;;
      END|PGDN) cursor=$(( total - 1 )) ;;
      SPACE)
        case "$cursor" in
          0) EN_TIMEZONE=$(( !EN_TIMEZONE )) ;;
          1) EN_LOCALE=$(( !EN_LOCALE )) ;;
          2) EN_KEYBOARD=$(( !EN_KEYBOARD )) ;;
          3) if (( !SKIP_NETWORK )); then
               if (( EN_NETWORK )); then EN_NETWORK=0; else edit_network; fi
             fi ;;
          4) if (( !SKIP_NETWORK )); then
               if (( EN_WIFI )); then EN_WIFI=0; elif [[ -n "$WIFI_SSID" ]]; then EN_WIFI=1; else edit_wifi; fi
             fi ;;
        esac
        ;;
      ENTER|RIGHT) if (( cursor == 6 )); then return 0; fi
        if run_tui_enter "$cursor"; then apply_system_setup; return 0; fi ;;
      ESC|LEFT|BACKSPACE) return 0 ;;
      EOF) cleanup_terminal; die "Input del terminale chiuso." ;;
      CHAR)
        case "$KEY_CHAR" in
          k) cursor=$(( (cursor - 1 + total) % total )) ;;
          j) cursor=$(( (cursor + 1) % total )) ;;
          l|e) if (( cursor == 6 )); then return 0; fi
            if run_tui_enter "$cursor"; then apply_system_setup; return 0; fi ;;
          [1-7]) cursor=$(( KEY_CHAR - 1 )) ;;
          a|A) EN_TIMEZONE=1; EN_LOCALE=1; EN_KEYBOARD=1 ;;
          n|N) EN_TIMEZONE=0; EN_LOCALE=0; EN_KEYBOARD=0; EN_NETWORK=0; EN_WIFI=0 ;;
          q|Q) return 0 ;;
        esac
        ;;
    esac
  done
}

# =====================================================================
# Moduli di configurazione sistema
# =====================================================================

# 1. Fuso orario
setup_timezone() {
  (( EN_TIMEZONE )) || { info "Fuso orario invariato."; return 0; }
  info "Configuro il fuso orario: $TIMEZONE"
  if has_systemd && command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-timezone "$TIMEZONE"
  else
    if [[ ! -f "/usr/share/zoneinfo/$TIMEZONE" ]]; then
      info "Installo tzdata."
      pkg_install tzdata || warn "Installazione di tzdata non riuscita."
    fi
    [[ -f "/usr/share/zoneinfo/$TIMEZONE" ]] || die "Fuso orario non trovato: /usr/share/zoneinfo/$TIMEZONE"
    backup_file /etc/localtime
    backup_file /etc/timezone
    ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    printf '%s\n' "$TIMEZONE" > /etc/timezone
  fi
  ok "Fuso orario: $TIMEZONE ($(date '+%H:%M %Z'))"
}

# 2. Locale
setup_locale() {
  (( EN_LOCALE )) || { info "Locale invariato."; return 0; }
  info "Configuro il locale: $LOCALE"

  if [[ "$DISTRO_FAMILY" == "alpine" ]]; then
    # musl: niente locale-gen, le traduzioni arrivano da musl-locales.
    pkg_install musl-locales >/dev/null 2>&1 || warn "Installazione di musl-locales non riuscita."
    local f=/etc/profile.d/zz-linux-setup-locale.sh
    backup_file "$f"
    printf '# Generato da linux-setup\nexport LANG=%s\n' "$LOCALE" > "$f"
    chmod 644 "$f"
    if has_systemd && command -v localectl >/dev/null 2>&1; then
      backup_file /etc/locale.conf
      localectl set-locale "LANG=$LOCALE" || warn "localectl set-locale non riuscito."
    fi
    ok "Locale impostato in $f. Effettua un nuovo login per applicarlo."
    return 0
  fi

  command -v locale-gen >/dev/null 2>&1 || {
    info "Installo il pacchetto locales."
    pkg_install locales
  }
  backup_file /etc/locale.gen
  backup_file /etc/default/locale
  if ! grep -Eq "^[[:space:]]*${LOCALE//./\\.}[[:space:]]+UTF-8" /etc/locale.gen; then
    printf '%s UTF-8\n' "$LOCALE" >> /etc/locale.gen
  fi
  locale-gen "$LOCALE"
  update-locale LANG="$LOCALE" LC_TIME="$LOCALE" LC_NUMERIC="$LOCALE" LC_MONETARY="$LOCALE" LC_PAPER="$LOCALE" LC_MEASUREMENT="$LOCALE"
  ok "Locale generato e impostato. Potrebbe essere necessario un nuovo login."
}

# 3. Tastiera
setup_keyboard() {
  (( EN_KEYBOARD )) || { info "Tastiera invariata."; return 0; }
  info "Configuro la tastiera: $KEYMAP"
  local done_any=0

  if has_systemd && command -v localectl >/dev/null 2>&1; then
    if localectl set-keymap "$KEYMAP" 2>/dev/null; then done_any=1
    else warn "Keymap console \"$KEYMAP\" non disponibile (normale in WSL/container)."; fi
    if localectl set-x11-keymap "$KEYMAP"; then done_any=1
    else warn "Impossibile impostare la keymap X11 con localectl."; fi
  elif [[ "$DISTRO_FAMILY" == "alpine" ]]; then
    [[ -d "/usr/share/bkeymaps/$KEYMAP" ]] || pkg_install kbd-bkeymaps >/dev/null 2>&1 || true
    if command -v setup-keymap >/dev/null 2>&1 && [[ -f "/usr/share/bkeymaps/$KEYMAP/$KEYMAP.bmap.gz" ]]; then
      backup_file /etc/conf.d/loadkmap
      if setup-keymap "$KEYMAP" "$KEYMAP" >/dev/null 2>&1; then done_any=1
      else warn "setup-keymap non riuscito."; fi
    else
      warn "Keymap console \"$KEYMAP\" non disponibile."
    fi
  elif command -v dpkg-reconfigure >/dev/null 2>&1; then
    backup_file /etc/default/keyboard
    cat > /etc/default/keyboard <<EOF
XKBMODEL="pc105"
XKBLAYOUT="$KEYMAP"
XKBVARIANT=""
XKBOPTIONS=""
BACKSPACE="guess"
EOF
    dpkg-reconfigure -f noninteractive keyboard-configuration >/dev/null 2>&1 || true
    done_any=1
  fi

  if (( done_any )); then
    ok "Tastiera impostata (serve un nuovo login in alcuni ambienti)."
  else
    warn "Tastiera non configurata."
  fi
  if [[ "${ID:-}" == "postmarketos" ]]; then
    info "Su Phosh/Plasma Mobile il layout della tastiera si sceglie anche dalle impostazioni dell'interfaccia."
  fi
  return 0
}

setup_network_nm() {
  local iface="$1" mode="$2" cidr="$3" gateway="$4" dns="$5" con
  con="$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | awk -F: -v d="$iface" '$2==d && !f {print $1; f=1}' || true)"
  [[ -n "$con" ]] || die "Nessuna connessione NetworkManager attiva trovata per $iface."
  info "NetworkManager: profilo '$con' su $iface"
  nmcli -f GENERAL.NAME,GENERAL.DEVICE,IP4.ADDRESS,IP4.GATEWAY,IP4.DNS device show "$iface" > "$BACKUP_DIR/network-before.txt" 2>&1 || true

  if [[ "$mode" == "dhcp" ]]; then
    nmcli connection modify "$con" ipv4.method auto ipv4.addresses "" ipv4.gateway "" ipv4.dns ""
  else
    nmcli connection modify "$con" ipv4.method manual ipv4.addresses "$cidr" ipv4.gateway "$gateway" ipv4.dns "$dns"
  fi
  info "Riattivo il profilo di rete. La connessione potrebbe interrompersi brevemente."
  nmcli connection up "$con" ifname "$iface"
  ok "Rete aggiornata tramite NetworkManager."
}

setup_network_netplan() {
  local iface="$1" mode="$2" cidr="$3" gateway="$4" dns="$5" renderer="networkd" file="/etc/netplan/99-linux-setup.yaml"
  if grep -Rqs 'renderer:[[:space:]]*NetworkManager' /etc/netplan 2>/dev/null; then
    renderer="NetworkManager"
  fi
  mkdir -p "$BACKUP_DIR/etc/netplan"
  cp -a /etc/netplan/. "$BACKUP_DIR/etc/netplan/"
  [[ ! -L "$file" && ( ! -e "$file" || -f "$file" ) ]] || die "File Netplan gestito non regolare: $file"
  local candidate answer="$ADMIN_TMP/netplan-try" rc=0
  candidate=$(mktemp /etc/netplan/.linux-setup.XXXXXXXX)

  {
    printf 'network:\n  version: 2\n  renderer: %s\n  ethernets:\n    %s:\n' "$renderer" "$iface"
    if [[ "$mode" == "dhcp" ]]; then
      printf '      dhcp4: true\n'
    else
      local server
      printf '      dhcp4: false\n      addresses:\n        - %s\n      routes:\n        - to: default\n          via: %s\n      nameservers:\n        addresses:\n' "$cidr" "$gateway"
      for server in $dns; do printf '        - %s\n' "$server"; done
    fi
  } > "$candidate"
  mv -f "$candidate" "$file"
  info "Netplan richiede conferma entro 120 secondi."
  # Alcune versioni restituiscono zero anche dopo un rollback riuscito.
  cleanup_terminal >/dev/tty
  LC_ALL=C netplan try --timeout 120 </dev/tty 2>&1 | tee "$answer" >/dev/tty || rc=$?
  tui_init </dev/tty >/dev/tty || return 1
  if (( rc != 0 )) || ! grep -Fxq 'Configuration accepted.' "$answer"; then
    if [[ -f "$BACKUP_DIR$file" ]]; then cp -p "$BACKUP_DIR$file" "$file"
    else rm -- "$file"; fi
    netplan generate
    err "Configurazione Netplan non confermata. Ripristinato il file precedente."
    return 1
  fi
  ok "Configurazione Netplan applicata e confermata."
}

# 4. Rete IPv4 (solo se configurata dalla TUI: il riepilogo fa da conferma)
setup_network() {
  (( EN_NETWORK && !SKIP_NETWORK )) || { info "Rete invariata."; return 0; }
  if (( ! TUI_USED )); then
    warn "La rete si configura solo dall'interfaccia interattiva: lasciata invariata."
    return 0
  fi
  local iface="${NET_IFACE:-$(get_interface)}" cidr=""
  [[ -n "$iface" ]] || { warn "Nessuna interfaccia di rete individuata."; return 0; }
  valid_iface "$iface" || die "Nome interfaccia non valido."
  info "Configuro la rete su $iface ($NET_MODE)"
  if [[ "$NET_MODE" == "static" ]]; then
    valid_ipv4 "$NET_IP" || die "Indirizzo IPv4 non valido."
    valid_ipv4 "$NET_GATEWAY" || die "Gateway IPv4 non valido."
    valid_dns_list "$NET_DNS" || die "DNS non valido."
    cidr="$NET_IP/$NET_PREFIX"
  fi

  if networkmanager_active; then
    setup_network_nm "$iface" "$NET_MODE" "$cidr" "$NET_GATEWAY" "$NET_DNS"
  elif command -v netplan >/dev/null 2>&1 && [[ -d /etc/netplan ]]; then
    setup_network_netplan "$iface" "$NET_MODE" "$cidr" "$NET_GATEWAY" "$NET_DNS"
  else
    warn "Gestore di rete non supportato: nessuna modifica effettuata."
    warn "Sono supportati NetworkManager e Netplan."
  fi
  return 0
}

# 5. Wi-Fi
setup_wifi() {
  (( EN_WIFI && !SKIP_NETWORK )) || { info "Wi-Fi invariato."; return 0; }
  if (( ! TUI_USED )); then
    warn "Il Wi-Fi si configura solo dall'interfaccia interattiva: lasciato invariato."
    return 0
  fi
  networkmanager_active || { warn "NetworkManager non attivo: Wi-Fi non configurato."; return 0; }
  if [[ -n "$WIFI_PROFILE" ]]; then
    info "Attivo la rete Wi-Fi salvata \"$WIFI_SSID\" (profilo \"$WIFI_PROFILE\")…"
    if nmcli connection up id "$WIFI_PROFILE"; then ok "Connesso a \"$WIFI_SSID\"."
    else warn "Attivazione di \"$WIFI_PROFILE\" non riuscita."; fi
    return 0
  fi
  local -a args=(device wifi connect "$WIFI_SSID")
  [[ -n "$WIFI_IFACE" ]] && args+=(ifname "$WIFI_IFACE")
  (( WIFI_SECURED )) && args+=(password "$WIFI_PSK")
  (( WIFI_HIDDEN )) && args+=(hidden yes)
  info "Mi connetto alla rete Wi-Fi \"$WIFI_SSID\"…"
  if nmcli "${args[@]}"; then
    ok "Connesso a \"$WIFI_SSID\". La rete verrà ricordata da NetworkManager."
  else
    warn "Connessione a \"$WIFI_SSID\" non riuscita: controlla password e segnale."
  fi
  WIFI_PSK=""
  return 0
}

# Gestori interattivi. I comandi ricevono sempre argomenti distinti.
admin_notice() { ui_message "$section" "Menu › $section" "$1"; }
admin_choose() { local hint="$1"; shift; ui_list "$section" "Menu › $section" "$hint" "" 0 0 "$@"; }
admin_field() { ui_input "$section" "Menu › $section" "$1" "${3:-}" "$2" "Valore non valido."; }

admin_workspace() {
  if [[ -z "$ADMIN_TMP" ]]; then
    ADMIN_TMP=$(mktemp -d /tmp/linux-setup.XXXXXXXX) || { admin_notice "Impossibile creare i file temporanei."; return 1; }
  fi
}

# Risultati paginati su disco, anche per alberi di directory o registri estesi.
admin_report() {
  local caption="$1" rc="$2" page=0 count offset
  local -a rows
  ui_size
  if ! sed $'s/\033\\[[0-9;]*m//g' "$ADMIN_TMP/output" | LC_ALL=C tr -d '\000-\010\013-\037\177' |
       expand -t 4 | fold -s -w "$UI_IN" > "$ADMIN_TMP/pages"; then
    admin_notice "Impossibile visualizzare il risultato (codice comando $rc)."
    return 1
  fi
  count=$(awk 'END {print NR}' "$ADMIN_TMP/pages")
  while true; do
    ui_size
    (( page < count )) || page=$(( count > UI_ROWS ? count - UI_ROWS : 0 ))
    offset=$((page+1))
    mapfile -t rows < <(sed -n "${offset},$((page+UI_ROWS))p;$((page+UI_ROWS))q" "$ADMIN_TMP/pages")
    (( ${#rows[@]} )) || rows=("Il comando non ha prodotto messaggi.")
    ui_draw "$caption" "$section · righe $offset–$((page+${#rows[@]})) di $count" "" "↑↓ scorri · PgSu/PgGiù pagina · Invio/Esc chiudi" "${rows[@]}"
    read_key
    case "$KEY" in
      UP) (( page > 0 )) && page=$((page-1)) ;;
      DOWN) (( page+UI_ROWS < count )) && page=$((page+1)) ;;
      PGUP) page=$((page > UI_ROWS ? page-UI_ROWS : 0)) ;;
      PGDN) (( page+UI_ROWS < count )) && page=$((page+UI_ROWS)) ;;
      HOME) page=0 ;;
      END) page=$((count > UI_ROWS ? count-UI_ROWS : 0)) ;;
      ENTER|ESC|LEFT|BACKSPACE|EOF) return 0 ;;
      CHAR) [[ "$KEY_CHAR" == q ]] && return 0 ;;
    esac
  done
}

admin_run() {
  local caption="$1" rc=0
  shift
  admin_workspace || return 1
  ui_wait "$section" "Gestione sistema" "$caption"
  "$@" </dev/null > "$ADMIN_TMP/output" 2>&1 || rc=$?
  [[ -s "$ADMIN_TMP/output" ]] || printf '%s\n' "Comando completato senza messaggi." > "$ADMIN_TMP/output"
  if (( rc )); then caption="Errore $rc · $caption"; else caption="OK · $caption"; fi
  admin_report "$caption" "$rc" || return 1
  return "$rc"
}

admin_change() {
  local prompt="$1"; shift
  if (( EUID != 0 )); then
    admin_notice "Per questa operazione avvia setup.sh con sudo o doas."
    return 1
  fi
  ui_confirm "$section" "$prompt" || return 1
  admin_run "Esito operazione" "$@"
}

valid_pkg() { [[ "$1" =~ ^[a-z0-9][a-z0-9.+_-]*$ ]]; }
valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }
valid_dir() { [[ "$1" == /* && -d "$1" && "$1" != *[[:cntrl:]]* ]]; }
valid_user() { [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,30}$ ]]; }
valid_alias() { [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,39}$ ]]; }
valid_usb_id() { [[ "$1" =~ ^[0-9a-fA-F]{4}$ ]]; }
valid_serial() { [[ -z "$1" || "$1" =~ ^[a-zA-Z0-9._:-]{1,120}$ ]]; }

pkg_transaction() {
  local op="$1" pkg="${2:-}" reason="$3"
  local -a args=("$op") apply preview
  if [[ -n "$pkg" ]]; then
    valid_pkg "$pkg" || { admin_notice "Nome pacchetto non valido."; return 1; }
    if [[ "$DISTRO_FAMILY" == debian ]]; then
      # apt-get può interpretare nomi sconosciuti con punti come regex.
      if ! apt-cache pkgnames "$pkg" | grep -Fx -- "$pkg" >/dev/null; then
        admin_notice "Pacchetto '$pkg' assente dagli indici APT. Aggiorna gli indici e riprova."
        return 1
      fi
    fi
    args+=("$pkg")
  fi
  if [[ "$DISTRO_FAMILY" == debian ]]; then
    apply=(apt-get -y); preview=(apt-get -s)
    if [[ "$op" == install || "$op" == upgrade ]]; then apply+=(--no-remove); preview+=(--no-remove); fi
  else
    apply=(apk); preview=(apk --simulate)
    case "$op" in install) args[0]=add ;; remove) args[0]=del ;; esac
  fi
  admin_run "Anteprima · ${args[*]}" "${preview[@]}" "${args[@]}" || return 1
  admin_change "$reason Eseguire ${args[*]}?" "${apply[@]}" "${args[@]}"
}

admin_packages() {
  local action="$1" backend=apt-get op
  [[ "$DISTRO_FAMILY" == alpine ]] && backend=apk
  case "$action" in
    0) admin_change "Scaricare gli indici dei repository configurati?" "$backend" update ;;
    1) pkg_transaction upgrade "" "Aggiornare i pacchetti secondo l’anteprima?" ;;
    2|3)
      if (( action == 2 )); then op=install; else op=remove; fi
      admin_field "Nome esatto del pacchetto da gestire." valid_pkg || return
      pkg_transaction "$op" "$UI_RESULT" "Verifica le dipendenze nell’anteprima."
      ;;
    4)
      if [[ "$backend" == apk ]]; then
        admin_change "Eliminare i pacchetti obsoleti dalla cache locale APK?" apk cache clean
      else
        admin_change "Eliminare gli archivi .deb scaricati nella cache APT?" apt-get clean
      fi ;;
    5) pkg_transaction autoremove "" "Rimuovere le dipendenze inutilizzate elencate nell’anteprima?" ;;
  esac
}

service_action() {
  local unit="$1" op="$2"
  local -a cmd
  if has_systemd && command -v systemctl >/dev/null; then
    cmd=(systemctl --no-pager "$op" "$unit")
  elif command -v rc-service >/dev/null; then
    cmd=(rc-service "$unit" "$op")
  else
    admin_notice "Gestione servizi non disponibile. È richiesto systemd attivo oppure OpenRC."
    return 1
  fi
  admin_change "Eseguire $op sul servizio $unit? Le attività che lo utilizzano possono interrompersi." "${cmd[@]}"
}

admin_docker() {
  local pkg=docker.io container op entries
  local -a containers docker_cmd=(docker --host unix:///var/run/docker.sock)
  [[ "$DISTRO_FAMILY" == alpine ]] && pkg=docker
  case "$1" in
    0) pkg_transaction install "$pkg" "Installare Docker dai repository di sistema?" ;;
    1) pkg_transaction remove "$pkg" "Disinstallare il pacchetto Docker della distribuzione? I container in esecuzione possono fermarsi. I volumi non vengono eliminati." ;;
    2) service_action docker start ;;
    3) service_action docker stop ;;
    4) admin_run "Container locali" "${docker_cmd[@]}" ps -a ;;
    5|6)
      if [[ "$1" == 5 ]]; then op=start; else op=stop; fi
      if ! entries=$("${docker_cmd[@]}" ps -a --no-trunc --format '{{.ID}} {{.Names}} {{.State}}' 2>&1); then
        admin_notice "Impossibile interrogare Docker. Controlla installazione, servizio e accesso al socket locale."; return 1
      fi
      if [[ -z "$entries" ]]; then admin_notice "Nessun container presente."; return 0; fi
      mapfile -t containers <<< "$entries"
      admin_choose "Seleziona il container locale." "${containers[@]}" || return
      container=${UI_RESULT%% *}
      [[ "$container" =~ ^[0-9a-f]{64}$ ]] || { admin_notice "ID container non valido."; return 1; }
      admin_change "Eseguire $op sul container ${UI_RESULT#* }?" "${docker_cmd[@]}" "$op" "$container"
      ;;
  esac
}

storage_sizes() { du -x -k -d 1 "$1" | sort -nr; }
admin_storage() {
  case "$1" in
    0) admin_run "Filesystem montati" df -h ;;
    1) admin_run "Utilizzo inode" df -i ;;
    2)
      admin_field "Directory assoluta da analizzare sullo stesso filesystem. Dimensioni in KiB." valid_dir /var || return
      admin_run "Utilizzo per directory (KiB)" storage_sizes "$UI_RESULT"
      ;;
  esac
}

# Gli alias vivono in /dev/linux-setup e non sostituiscono nomi di device.
USB_RULE_DIR=/etc/udev/rules.d
USB_MARKER='# linuxCmdSimplifier: alias USB'

usb_inventory() {
  local dev vendor product serial
  printf 'Percorso USB    VID:PID     Numero di serie\n'
  for dev in /sys/bus/usb/devices/*; do
    [[ -r "$dev/idVendor" && -r "$dev/idProduct" ]] || continue
    read -r vendor < "$dev/idVendor" || continue
    read -r product < "$dev/idProduct" || continue
    serial=""
    if [[ -r "$dev/serial" ]]; then read -r serial < "$dev/serial" || :; fi
    printf '%-15s %s:%s   %s\n' "${dev##*/}" "$vendor" "$product" "${serial:--}"
  done
}

usb_owned() {
  local header
  [[ -f "$1" && ! -L "$1" ]] && IFS= read -r header < "$1" && [[ "$header" == "$USB_MARKER" ]]
}

usb_write() (
  local file="$1" rule="$2" tmp
  mkdir -p "$USB_RULE_DIR" || return 1
  tmp=$(mktemp "$USB_RULE_DIR/.linux-setup.XXXXXXXX") || return 1
  trap 'rm -f -- "$tmp"' EXIT
  printf '%s\n%s\n' "$USB_MARKER" "$rule" > "$tmp" && chmod 644 "$tmp" || return 1
  ln -T "$tmp" "$file" || { echo "Alias già presente o file non scrivibile."; return 1; }
  if ! udevadm control --reload-rules; then
    rm -- "$file" || return 1
    udevadm control --reload-rules || :
    echo "Ricarica fallita. Nuova regola rimossa dal disco."; return 1
  fi
  echo "Regola creata. Ricollega il dispositivo per applicarla."
)

usb_delete() {
  local file="$1" saved
  usb_owned "$file" || { echo "Regola assente o non gestita."; return 1; }
  mkdir -p "$BACKUP_DIR" || return 1
  saved=$(mktemp "$BACKUP_DIR/${file##*/}.XXXXXXXX") || return 1
  cp -p "$file" "$saved" && rm -- "$file" || return 1
  if ! udevadm control --reload-rules; then
    if (set -o noclobber; cat "$saved" > "$file"); then
      udevadm control --reload-rules || :
    fi
    echo "Ricarica fallita. Copia della regola in $saved"; return 1
  fi
  echo "Regola rimossa. Backup in $saved. Ricollega il dispositivo."
}

admin_usb() {
  local file alias_name vendor product serial rule prefix type
  local -a aliases=()
  case "$1" in
    0) admin_run "Dispositivi USB rilevati" usb_inventory ;;
    1|3)
      for file in "$USB_RULE_DIR"/80-linux-setup-*.rules; do
        usb_owned "$file" || continue
        alias_name=${file##*/80-linux-setup-}; alias_name=${alias_name%.rules}
        valid_alias "$alias_name" && aliases+=("$alias_name")
      done
      if (( ! ${#aliases[@]} )); then admin_notice "Nessuna regola creata da questo gestore."; return 0; fi
      admin_choose "Seleziona un alias." "${aliases[@]}" || return
      file="$USB_RULE_DIR/80-linux-setup-$UI_RESULT.rules"
      if [[ "$1" == 1 ]]; then admin_run "Regola per $UI_RESULT" cat "$file"
      else admin_change "Rimuovere l’alias /dev/linux-setup/$UI_RESULT e ricaricare udev?" usb_delete "$file"; fi
      ;;
    2)
      if ! command -v udevadm >/dev/null; then admin_notice "È richiesto udev attivo con udevadm."; return 1; fi
      admin_choose "Quale nodo deve ricevere l’alias?" "Porta seriale USB (tty)" "Dispositivo USB (anche USB/IP)" || return
      type=$UI_INDEX
      admin_field "Vendor ID USB, quattro cifre esadecimali." valid_usb_id || return; vendor=${UI_RESULT,,}
      admin_field "Product ID USB, quattro cifre esadecimali." valid_usb_id || return; product=${UI_RESULT,,}
      admin_field "Numero di serie. Se vuoto, anche dispositivi identici corrisponderanno." valid_serial || return; serial=$UI_RESULT
      admin_field "Nome dell’alias sotto /dev/linux-setup/ (lettere, cifre, trattino o underscore)." valid_alias || return; alias_name=$UI_RESULT
      if (( type == 0 )); then rule='SUBSYSTEM=="tty"'; prefix=ATTRS
      else rule='SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device"'; prefix=ATTR; fi
      rule+=", ${prefix}{idVendor}==\"$vendor\", ${prefix}{idProduct}==\"$product\""
      if [[ -n "$serial" ]]; then rule+=", ${prefix}{serial}==\"$serial\""; fi
      rule+=", SYMLINK+=\"linux-setup/$alias_name\""
      admin_change "Creare /dev/linux-setup/$alias_name per $vendor:$product (seriale ${serial:-qualsiasi}) e ricaricare le regole?" usb_write "$USB_RULE_DIR/80-linux-setup-$alias_name.rules" "$rule"
      ;;
  esac
}

admin_firewall() {
  local action="$1" op port proto target verb
  local -a args=()
  if [[ "$section" == UFW ]]; then
    case "$action" in
      0) admin_run "Stato e regole UFW" ufw status numbered; return ;;
      1) admin_change "Abilitare UFW anche all’avvio? Verifica prima la regola per la porta SSH. Una sessione remota può interrompersi." ufw --force enable; return ;;
      2) admin_change "Disattivare UFW e la sua protezione all’avvio?" ufw --force disable; return ;;
    esac
  elif (( action == 0 )); then
    admin_run "Regole IPv4 · tabella filter" iptables -w 5 -S
    return
  fi
  admin_field "Porta di destinazione in ingresso (1–65535)." valid_port || return
  port=$UI_RESULT
  admin_choose "Protocollo di trasporto." tcp udp || return
  proto=$UI_RESULT
  if [[ "$section" == UFW ]]; then
    admin_choose "Tipo di regola in ingresso per $port/$proto." allow deny || return
    target=$UI_RESULT
    if (( action == 4 )); then args+=(delete); fi
    args+=("$target" in "$port/$proto")
    admin_change "Applicare ufw ${args[*]}? La modifica può influire sull’accesso remoto." ufw --force "${args[@]}"
  else
    admin_choose "Azione sul traffico IPv4 verso $port/$proto." ACCEPT DROP || return
    target=$UI_RESULT
    if (( action == 1 )); then op=-A; verb="Aggiungere in fondo a"; else op=-D; verb="Rimuovere da"; fi
    admin_change "$verb INPUT la regola TCP/UDP $proto porta $port, azione $target? La modifica è temporanea e può influire sull’accesso remoto." firewall_rule "$op" "$proto" "$port" "$target"
  fi
}

firewall_rule() {
  local op="$1" rc state
  local -a match=(-p "$2" --dport "$3" -m comment --comment linuxCmdSimplifier -j "$4")
  if command -v ufw >/dev/null; then
    state=$(LC_ALL=C ufw status) || { echo "Impossibile verificare lo stato di UFW."; return 1; }
    if [[ "$state" != "Status: inactive"* ]]; then echo "Gestisci le regole dalla voce UFW mentre UFW è attivo."; return 1; fi
  fi
  if [[ "$op" == -A ]]; then
    if iptables -w 5 -C INPUT "${match[@]}"; then echo "Regola già presente."; return 0
    else rc=$?; (( rc == 1 )) || return "$rc"; fi
  fi
  iptables -w 5 "$op" INPUT "${match[@]}"
}

account_list() {
  awk -F: '{printf "%-22s %6s   %s\n", $1, $3, $6}' /etc/passwd
}

manageable_users() {
  local min
  min=$(awk '$1=="UID_MIN" {print $2; exit}' /etc/login.defs 2>/dev/null) || min=""
  [[ "$min" =~ ^[0-9]+$ ]] || min=1000
  awk -F: -v min="$min" -v sudo_user="${SUDO_USER:-}" -v doas_user="${DOAS_USER:-}" -v login_user="$(logname 2>/dev/null || true)" \
    '$3 >= min && $3 > 0 && $3 < 65534 && $1 != sudo_user && $1 != doas_user && $1 != login_user {print $1}' /etc/passwd
}

account_delete() {
  local name="$1"
  manageable_users | grep -Fx -- "$name" >/dev/null || { echo "Account protetto o assente."; return 1; }
  if [[ "$DISTRO_FAMILY" == alpine ]]; then deluser "$name"; else userdel "$name"; fi
}

valid_password() { (( ${#1} >= 8 && ${#1} <= 256 )) && [[ "$1" != *[[:cntrl:]]* ]]; }

account_set_password() {
  manageable_users | grep -Fx -- "$1" >/dev/null || { echo "Account protetto o assente."; return 1; }
  printf '%s:%s\n' "$1" "$new_password" | chpasswd
}

account_password_dialog() {
  local name="$1" new_password=""
  if (( EUID != 0 )); then admin_notice "Per cambiare la password avvia setup.sh con sudo o doas."; return 1; fi
  ui_input "Password di $name" "Menu › Utenti" "Inserisci la nuova password (8–256 caratteri)." "" valid_password "Password non valida." 1 || return
  new_password=$UI_RESULT; UI_RESULT=""
  ui_input "Conferma password" "Menu › Utenti" "Ripeti la password per $name." "" valid_password "Password non valida." 1 || return
  if [[ "$UI_RESULT" != "$new_password" ]]; then UI_RESULT=""; admin_notice "Le password non coincidono."; return 1; fi
  UI_RESULT=""
  admin_change "Impostare la nuova password per $name?" account_set_password "$name"
}

admin_users() {
  local name
  local -a users
  case "$1" in
    0) admin_run "Utenti locali · UID e home" account_list ;;
    1)
      admin_field "Nome del nuovo account locale. Viene creata la home con password inizialmente bloccata." valid_user || return
      name=$UI_RESULT
      if [[ "$DISTRO_FAMILY" == alpine ]]; then admin_change "Creare l’utente $name?" adduser -D "$name"
      else admin_change "Creare l’utente $name?" useradd -m "$name"; fi ;;
    2|3|4)
      mapfile -t users < <(manageable_users)
      if (( ! ${#users[@]} )); then admin_notice "Nessun account ordinario selezionabile."; return 0; fi
      admin_choose "Seleziona un account locale ordinario." "${users[@]}" || return
      name=$UI_RESULT
      valid_user "$name" || { admin_notice "Nome utente non supportato."; return 1; }
      if [[ "$1" == 2 ]]; then admin_run "Gruppi di $name" id "$name"
      elif [[ "$1" == 4 ]]; then account_password_dialog "$name"
      else admin_change "Eliminare l’account $name conservando la home?" account_delete "$name"; fi ;;
  esac
}

admin_nic() {
  local dev op
  local -a nics=()
  case "$1" in
    0) admin_run "Indirizzi delle interfacce" ip addr show ;;
    1) admin_run "Rotte IPv4" ip -4 route show ;;
    2|3)
      for dev in /sys/class/net/*; do
        [[ -e "$dev" && "${dev##*/}" != lo ]] && nics+=("${dev##*/}")
      done
      if (( ! ${#nics[@]} )); then admin_notice "Nessuna scheda di rete disponibile."; return 0; fi
      admin_choose "Scegli l’interfaccia da modificare." "${nics[@]}" || return
      dev=$UI_RESULT
      if [[ "$1" == 2 ]]; then op=up; else op=down; fi
      admin_change "Impostare $dev $op? È una modifica immediata e può interrompere la connessione, anche SSH." ip link set dev "$dev" "$op" ;;
  esac
}

valid_jail() { [[ "$1" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,80}$ ]]; }
admin_fail2ban() {
  local jail ip op
  case "$1" in
    0) admin_run "Stato e jail attive" fail2ban-client status ;;
    1|2|3)
      admin_field "Nome di una jail attiva, come indicato nella schermata Stato." valid_jail || return
      jail=$UI_RESULT
      if [[ "$1" == 1 ]]; then admin_run "Stato jail $jail" fail2ban-client status "$jail"; return; fi
      admin_field "Indirizzo IPv4 da gestire nella jail $jail." valid_ipv4 || return
      ip=$UI_RESULT
      if [[ "$1" == 2 ]]; then op=banip; else op=unbanip; fi
      admin_change "Eseguire $op su $ip nella jail $jail?" fail2ban-client set "$jail" "$op" "$ip"
      ;;
    4) service_action fail2ban start ;;
    5) service_action fail2ban stop ;;
  esac
}

admin_section() {
  local section="$1" handler hint="Le modifiche richiedono conferma." last=""
  local -a actions
  case "$section" in
    Pacchetti)
      handler=admin_packages
      actions=("Aggiorna indici" "Aggiorna pacchetti installati" "Installa pacchetto" "Disinstalla pacchetto" "Pulisci cache")
      if [[ "$DISTRO_FAMILY" == debian ]]; then actions+=("Rimuovi dipendenze inutilizzate"); fi ;;
    Docker)
      handler=admin_docker
      actions=("Installa Docker" "Disinstalla Docker" "Avvia servizio" "Ferma servizio" "Elenca container" "Avvia container" "Ferma container") ;;
    "USB e regole udev")
      handler=admin_usb
      actions=("Dispositivi e identificatori" "Visualizza regola" "Crea alias persistente" "Rimuovi alias") ;;
    Archiviazione)
      handler=admin_storage; hint="Analisi in sola lettura."
      actions=("Spazio per filesystem" "Utilizzo inode" "Dimensioni per directory") ;;
    UFW)
      handler=admin_firewall
      actions=("Stato e regole" "Abilita firewall" "Disabilita firewall" "Aggiungi regola" "Elimina regola") ;;
    "iptables IPv4")
      handler=admin_firewall; hint="Tabella filter. Le regole create qui sono temporanee e identificate da un commento."
      actions=("Visualizza regole" "Aggiungi regola INPUT" "Elimina regola INPUT gestita") ;;
    Utenti)
      handler=admin_users
      actions=("Elenca utenti" "Crea account" "Visualizza gruppi" "Elimina account" "Imposta password") ;;
    "Schede di rete")
      handler=admin_nic; hint="Stato e collegamento immediato. Configura IPv4 e Wi-Fi da System setup."
      actions=("Interfacce e indirizzi" "Tabella di routing" "Attiva interfaccia" "Disattiva interfaccia") ;;
    Fail2ban)
      handler=admin_fail2ban
      actions=("Stato e jail attive" "Dettagli jail" "Blocca IPv4" "Sblocca IPv4" "Avvia servizio" "Ferma servizio") ;;
    *) return 1 ;;
  esac
  while ui_list "$section" "Menu › $section" "$hint" "$last" 0 0 "${actions[@]}"; do
    last=$UI_RESULT
    "$handler" "$UI_INDEX" || :
  done
  return 0
}

run_tui() {
  tui_init || die "Apri un terminale interattivo per usare la TUI."
  local last="" item
  local -a sections=("System setup" "Pacchetti" "Docker" "USB e regole udev" "Archiviazione" "UFW" "iptables IPv4" "Utenti")
  if (( ! SKIP_NETWORK )); then sections+=("Schede di rete"); fi
  sections+=("Fail2ban" "Esci")
  while ui_list "Menu principale" "linuxCmdSimplifier" "Scegli un gestore. System setup applica solo dopo la conferma del riepilogo." "$last" 0 0 "${sections[@]}"; do
    item=$UI_RESULT; last=$item
    case "$item" in
      "System setup") edit_system_setup ;;
      Esci) break ;;
      *) admin_section "$item" ;;
    esac
  done
  cleanup_terminal
}

# --- Avvio ---

apply_system_setup() {
  if (( EUID != 0 )); then
    ui_message "System setup" "Menu" "Avvia setup.sh con sudo o doas per applicare le modifiche."
    return 0
  fi
  if (( !(EN_TIMEZONE || EN_LOCALE || EN_KEYBOARD || EN_NETWORK || EN_WIFI) )); then
    ui_message "System setup" "Menu" "Nessun modulo selezionato."
    return 0
  fi
  local section="System setup" rc=0
  admin_workspace || return 0
  ui_wait "$section" "Menu" "Applicazione dei moduli confermati…"
  # La subshell conserva errexit per fermarsi al primo errore; la TUI ne mostra l'esito.
  trap - ERR
  set +e
  (
    set -e
    trap on_error ERR
    mkdir -p "$(dirname "$LOG_FILE")" "$BACKUP_ROOT"
    BACKUP_DIR=$(mktemp -d "$BACKUP_ROOT/sessione.XXXXXXXX")
    touch "$LOG_FILE"


    echo
    info "Avvio configurazione su ${PRETTY_NAME:-$ID}"
    info "Backup in: $BACKUP_DIR"

    setup_timezone
    setup_locale
    setup_keyboard
    setup_network
    setup_wifi

    echo
    ok "Esecuzione dei moduli terminata."
    info "Log: $LOG_FILE"
    info "Backup: $BACKUP_DIR"
  ) > "$ADMIN_TMP/output" 2>&1
  rc=$?
  set -e
  trap on_error ERR
  if ! cat "$ADMIN_TMP/output" >> "$LOG_FILE"; then
    printf '\nImpossibile scrivere il log in %s.\n' "$LOG_FILE" >> "$ADMIN_TMP/output"
    rc=1
  fi
  if (( rc )); then admin_report "Errore $rc · System setup" "$rc"
  else admin_report "Esito · System setup" 0; fi
}

if [[ -n "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0
fi

# Con "curl ... | sudo bash" lo stdin è la pipe che contiene lo script stesso:
# la TUI non partirebbe e i "read" consumerebbero righe dello script.
# In quel caso l'input viene letto dal terminale reale (/dev/tty), se disponibile.
# Bash legge l'intero blocco if/fi prima di eseguirlo.
if [[ ! -t 0 ]] && (: </dev/tty) 2>/dev/null; then
  run_tui </dev/tty
else
  run_tui
fi
exit $?
