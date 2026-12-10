#!/usr/bin/env bash
#
# linux-setup - provisioning base interattivo (TUI) per Debian, Ubuntu, Linux Mint,
# postmarketOS e Alpine.
#
# Uso:
#   curl -fsSL https://easylinux.fn.deltonn.it | sudo bash
#   sudo bash setup.sh [--yes] [--skip-network]
#
# Su postmarketOS/Alpine serve bash:  apk add bash curl
#
set -Eeuo pipefail
shopt -s extglob
export DEBIAN_FRONTEND=noninteractive

SCRIPT_VERSION="2.1.0"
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

ASSUME_YES=0
SKIP_NETWORK=0
LOG_FILE="/var/log/linux-setup.log"
BACKUP_DIR="/var/backups/linux-setup/$(date +%Y%m%d-%H%M%S)"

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
LOG_REDIRECTED=0

info() { printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()  { printf '%s[ERR ]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
die()  { cleanup_terminal; err "$*"; exit 1; }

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
  cleanup_terminal
  err "Errore alla riga ${line} (exit $rc). Log: $LOG_FILE"
  exit "$rc"
}

trap 'rc=$?; cleanup_terminal; exit $rc' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap on_error ERR

usage() {
  cat <<'EOF'
Uso: setup.sh [opzioni]

  --yes, -y          Modalità non interattiva (fuso, locale, tastiera); non tocca rete e Wi-Fi
  --skip-network     Nasconde la configurazione di rete e Wi-Fi
  --help, -h         Mostra questo aiuto

Senza --yes si apre l'interfaccia interattiva nel terminale.
EOF
}

for arg in "$@"; do
  case "$arg" in
    --yes|-y) ASSUME_YES=1 ;;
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
    mkdir -p "$BACKUP_DIR$(dirname "$file")"
    cp -a "$file" "$BACKUP_DIR$file"
  fi
  return 0
}

# --- Validazione ---

# Converte una netmask IPv4 dotted-decimal in prefisso CIDR.
mask_to_prefix() {
  local mask="$1" IFS=.
  local -a octets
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
  [[ "$ip" =~ ^[0-9.]+$ ]] || return 1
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
  [[ "$tz" =~ ^[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*$ ]] || return 1
  if [[ -d /usr/share/zoneinfo ]]; then
    [[ -f "/usr/share/zoneinfo/$tz" ]]
  fi
}

valid_locale() { [[ "$1" =~ ^[a-z]{2,3}(_[A-Z]{2})?(\.[A-Za-z0-9-]+)?(@[A-Za-z0-9._-]+)?$ ]]; }
valid_keymap() { [[ "$1" =~ ^[a-zA-Z0-9_-]+(\+[a-zA-Z0-9_-]+)*$ ]]; }
valid_iface()  { [[ "$1" =~ ^[A-Za-z0-9_.:@-]{1,15}$ ]]; }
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
  local s="$1" n="$2"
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

ui_quit() {
  if ui_confirm "Uscire?" "Esci senza applicare nessuna modifica al sistema?"; then
    cleanup_terminal
    info "Uscita: nessuna modifica applicata."
    exit 0
  fi
  return 0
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
    5) if tui_summary_screen; then return 0; fi ;;
    6) ui_quit ;;
  esac
  return 1
}

# Menu principale
run_tui() {
  tui_init || {
    warn "Terminale non interattivo rilevato: applico fuso, locale e tastiera predefiniti."
    return 0
  }
  read_system_info
  read_network_state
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
    "Chiude senza modificare nulla."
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
    if (( cursor == 5 )); then ui_padr " ▶ Avvia: riepilogo e applica…" "$UI_IN"; body+=("${C_SEL}${UI_T}${C_RESET}")
    else body+=("   ${C_CYAN}${C_BOLD}Avvia: riepilogo e applica…${C_RESET}"); fi
    if (( cursor == 6 )); then ui_padr " ▶ Esci senza modifiche" "$UI_IN"; body+=("${C_SEL}${UI_T}${C_RESET}")
    else body+=("   ${C_DIM}Esci senza modifiche${C_RESET}"); fi

    ui_draw "Configurazione" "Menu · ${active} $( (( active == 1 )) && printf "modulo attivo" || printf "moduli attivi")" "${descs[$cursor]}" \
      "↑↓ sposta · Spazio attiva · Invio/→ modifica · 1-7 vai · a tutti · n nessuno · q esci" "${body[@]}"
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
      ENTER|RIGHT) if run_tui_enter "$cursor"; then cleanup_terminal; return 0; fi ;;
      ESC) ui_quit ;;
      EOF) cleanup_terminal; die "Input del terminale chiuso." ;;
      CHAR)
        case "$KEY_CHAR" in
          k) cursor=$(( (cursor - 1 + total) % total )) ;;
          j) cursor=$(( (cursor + 1) % total )) ;;
          l|e) if run_tui_enter "$cursor"; then cleanup_terminal; return 0; fi ;;
          [1-7]) cursor=$(( KEY_CHAR - 1 )) ;;
          a|A) EN_TIMEZONE=1; EN_LOCALE=1; EN_KEYBOARD=1 ;;
          n|N) EN_TIMEZONE=0; EN_LOCALE=0; EN_KEYBOARD=0; EN_NETWORK=0; EN_WIFI=0 ;;
          q|Q) ui_quit ;;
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
  cp -a /etc/netplan/. "$BACKUP_DIR/etc/netplan/" 2>/dev/null || true
  backup_file "$file"

  {
    printf 'network:\n  version: 2\n  renderer: %s\n  ethernets:\n    %s:\n' "$renderer" "$iface"
    if [[ "$mode" == "dhcp" ]]; then
      printf '      dhcp4: true\n'
    else
      local server
      printf '      dhcp4: false\n      addresses:\n        - %s\n      routes:\n        - to: default\n          via: %s\n      nameservers:\n        addresses:\n' "$cidr" "$gateway"
      for server in $dns; do printf '        - %s\n' "$server"; done
    fi
  } > "$file"
  chmod 600 "$file"
  netplan generate
  info "Applico Netplan in modalità try (rollback automatico se non confermi)."
  netplan try --timeout 120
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

# --- Avvio ---

main() {
  if (( ASSUME_YES )); then
    EN_NETWORK=0
    EN_WIFI=0
  else
    run_tui
  fi

  [[ $EUID -eq 0 ]] || die "Esegui come root per applicare le modifiche: curl -fsSL https://easylinux.fn.deltonn.it | sudo bash"

  mkdir -p "$(dirname "$LOG_FILE")" "$BACKUP_DIR"
  touch "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
  LOG_REDIRECTED=1

  echo
  info "Avvio configurazione su ${PRETTY_NAME:-$ID}"
  info "Backup in: $BACKUP_DIR"

  setup_timezone
  setup_locale
  setup_keyboard
  setup_network
  setup_wifi

  echo
  ok "Setup completato."
  info "Fuso: $TIMEZONE | Locale: $LOCALE | Tastiera: $KEYMAP"
  info "Log: $LOG_FILE"
  info "Backup: $BACKUP_DIR"
}

# Con "curl ... | sudo bash" lo stdin è la pipe che contiene lo script stesso:
# la TUI non partirebbe e i "read" consumerebbero righe dello script.
# In quel caso l'input viene letto dal terminale reale (/dev/tty), se disponibile.
# Bash legge l'intero blocco if/fi prima di eseguirlo.
if [[ ! -t 0 ]] && (: </dev/tty) 2>/dev/null; then
  main "$@" </dev/tty
else
  main "$@"
fi
exit $?
