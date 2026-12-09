#!/usr/bin/env bash
#
# linux-setup - provisioning base interattivo (TUI) per Debian, Ubuntu e Linux Mint
# Uso:
#   sudo bash setup.sh
#   sudo bash setup.sh --yes
#   sudo bash setup.sh --skip-network
#
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

VERSION="1.1.0"
TIMEZONE="Europe/Rome"
LOCALE="it_IT.UTF-8"
KEYMAP="it"

# Stato moduli (1 = attivo, 0 = disattivo)
EN_TIMEZONE=1
EN_LOCALE=1
EN_KEYBOARD=1
EN_NETWORK=1

# Parametri di rete configurabili dalla GUI
NET_IFACE=""
NET_MODE="dhcp" # dhcp | static
NET_IP=""
NET_PREFIX=""
NET_GATEWAY=""
NET_DNS="1.1.1.1 8.8.8.8"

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
C_REV=$'\033[7m'

TUI_ACTIVE=0
LOG_REDIRECTED=0

info() { printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()  { printf '%s[ERR ]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
die()  { err "$*"; exit 1; }

cleanup_terminal() {
  if (( TUI_ACTIVE )); then
    tput cnorm 2>/dev/null || printf '\033[?25h'
    tput rmcup 2>/dev/null || printf '\033[?1049l'
    TUI_ACTIVE=0
  fi
}

on_error() {
  local rc=$? line="${LINENO:-?}"
  cleanup_terminal
  err "Errore alla riga ${line} (exit $rc). Log: $LOG_FILE"
  exit "$rc"
}

trap cleanup_terminal EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap on_error ERR

usage() {
  cat <<'EOF'
Uso: setup.sh [opzioni]

  --yes, -y          Modalità non interattiva; non modifica la rete
  --skip-network     Salta completamente la configurazione di rete
  --help, -h         Mostra questo aiuto

Senza --yes si apre la GUI interattiva da terminale.
EOF
}

for arg in "$@"; do
  case "$arg" in
    --yes|-y) ASSUME_YES=1 ;;
    --skip-network) SKIP_NETWORK=1; EN_NETWORK=0 ;;
    --help|-h) usage; exit 0 ;;
    *) die "Opzione non riconosciuta: $arg" ;;
  esac
done

[[ -r /etc/os-release ]] || die "Impossibile identificare la distribuzione."
. /etc/os-release
case "${ID:-}" in
  debian|ubuntu|linuxmint) ;;
  *) die "Distribuzione non supportata: ${PRETTY_NAME:-${ID:-sconosciuta}}. Supportate: Debian, Ubuntu, Linux Mint." ;;
esac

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

parse_mask_or_prefix() {
  local mask="$1"
  if [[ "$mask" =~ ^[0-9]{1,2}$ ]] && (( 10#$mask >= 1 && 10#$mask <= 32 )); then
    printf '%s' "$((10#$mask))"
  else
    mask_to_prefix "$mask"
  fi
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

valid_dns_list() {
  local dns="$1" server
  [[ -n "${dns// }" ]] || return 1
  for server in $dns; do
    valid_ipv4 "$server" || return 1
  done
}

valid_timezone() {
  local tz="$1"
  [[ -n "$tz" ]] || return 1
  if [[ -d /usr/share/zoneinfo ]]; then
    [[ -f "/usr/share/zoneinfo/$tz" ]]
  else
    [[ "$tz" =~ ^[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*$ ]]
  fi
}

valid_locale() {
  local loc="$1"
  [[ "$loc" =~ ^[a-z]{2,3}(_[A-Z]{2})?(\.[A-Za-z0-9-]+)?(@[A-Za-z0-9._-]+)?$ ]]
}

valid_keymap() {
  local km="$1"
  [[ "$km" =~ ^[a-zA-Z0-9_-]+(\+[a-zA-Z0-9_-]+)*$ ]]
}

get_interface() {
  local iface
  iface="$(ip -o route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  if [[ -z "$iface" ]]; then
    iface="$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^(lo|docker|br-|veth)/ {sub(/@.*/, "", $2); print $2; exit}')"
  fi
  printf '%s' "$iface"
}

list_interfaces() {
  ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo$/ {sub(/@.*/, "", $2); print $2}'
}

networkmanager_active() {
  command -v nmcli >/dev/null && systemctl is-active --quiet NetworkManager
}

# --- Helper TUI ---

tui_init() {
  [[ -t 0 && -t 1 ]] || return 1
  tput smcup 2>/dev/null || printf '\033[?1049h'
  tput civis 2>/dev/null || printf '\033[?25l'
  TUI_ACTIVE=1
}

tui_clear() {
  tput clear 2>/dev/null || printf '\033[2J\033[H'
}

# Legge un tasto singolo o sequenza freccia: stampa UP, DOWN, LEFT, RIGHT, ENTER, SPACE, ESC, o il carattere
read_key() {
  local k seq1 seq2
  IFS= read -rsn1 k || { printf 'ESC'; return; }
  if [[ "$k" == $'\x1b' ]]; then
    if IFS= read -rsn1 -t 0.05 seq1 && [[ "$seq1" == "[" ]]; then
      if IFS= read -rsn1 -t 0.05 seq2; then
        case "$seq2" in
          A) printf 'UP'; return ;;
          B) printf 'DOWN'; return ;;
          C) printf 'RIGHT'; return ;;
          D) printf 'LEFT'; return ;;
        esac
      fi
    fi
    printf 'ESC'
    return
  fi
  case "$k" in
    ""|$'\n'|$'\r') printf 'ENTER' ;;
    " ") printf 'SPACE' ;;
    *) printf '%s' "$k" ;;
  esac
}

# Prompt testuale dentro la TUI con validazione e messaggi di errore
tui_prompt_value() {
  local title="$1" hint="$2" current="$3" validator="$4" err_msg="$5"
  local input="" msg=""

  while true; do
    tui_clear
    printf '%s%s=== %s ===%s\n\n' "$C_CYAN" "$C_BOLD" "$title" "$C_RESET"
    [[ -n "$hint" ]] && printf '%s%s%s\n\n' "$C_DIM" "$hint" "$C_RESET"
    printf 'Valore attuale: %s%s%s\n\n' "$C_BOLD" "$current" "$C_RESET"
    [[ -n "$msg" ]] && printf '%s%s%s\n\n' "$C_RED" "$msg" "$C_RESET"

    tput cnorm 2>/dev/null || printf '\033[?25h'
    printf 'Nuovo valore (Invio = mantieni attuale, "-" = annulla): '
    IFS= read -r input || input=""
    tput civis 2>/dev/null || printf '\033[?25l'

    if [[ "$input" == "-" ]]; then
      printf '%s' "$current"
      return 1
    fi
    if [[ -z "$input" ]]; then
      printf '%s' "$current"
      return 0
    fi
    if [[ -z "$validator" ]] || "$validator" "$input"; then
      printf '%s' "$input"
      return 0
    fi
    msg="$err_msg"
  done
}

# Menu a scelta singola con frecce su/giù + opzione opzionale di valore personalizzato
tui_select_from_list() {
  local title="$1" allow_custom="$2" current="$3"
  shift 3
  local -a options=("$@")
  local total=${#options[@]}
  local extra=0
  (( allow_custom )) && extra=1
  local count=$(( total + extra ))
  local idx=0 i key label

  for (( i=0; i<total; i++ )); do
    if [[ "${options[$i]}" == "$current" ]]; then
      idx=$i
      break
    fi
  done

  while true; do
    tui_clear
    printf '%s%s=== %s ===%s\n' "$C_CYAN" "$C_BOLD" "$title" "$C_RESET"
    printf '%sAttuale: %s%s%s\n\n' "$C_DIM" "$C_RESET$C_BOLD" "$current" "$C_RESET"

    for (( i=0; i<count; i++ )); do
      if (( i < total )); then
        label="${options[$i]}"
      else
        label="Inserisci valore personalizzato..."
      fi
      if (( i == idx )); then
        printf '  %s▸ %s%s\n' "$C_REV" "$label" "$C_RESET"
      else
        printf '    %s\n' "$label"
      fi
    done

    printf '\n%s[↑/↓] Scorri   [Invio] Seleziona   [Esc] Annulla%s\n' "$C_DIM" "$C_RESET"
    key="$(read_key)"
    case "$key" in
      UP)    (( idx = (idx - 1 + count) % count )) ;;
      DOWN)  (( idx = (idx + 1) % count )) ;;
      ENTER)
        if (( idx < total )); then
          printf '%s' "${options[$idx]}"
          return 0
        else
          printf 'CUSTOM'
          return 0
        fi
        ;;
      ESC|q|Q)
        printf '%s' "$current"
        return 1
        ;;
    esac
  done
}

configure_timezone_tui() {
  local choice custom
  choice="$(tui_select_from_list "Fuso orario (Timezone)" 1 "$TIMEZONE" \
    "Europe/Rome" "Europe/Berlin" "Europe/Paris" "Europe/Zurich" "Europe/London" "UTC" "America/New_York")" || return 0
  if [[ "$choice" == "CUSTOM" ]]; then
    custom="$(tui_prompt_value "Fuso orario personalizzato" \
      "Esempi: Europe/Rome, Europe/Madrid, Asia/Tokyo" \
      "$TIMEZONE" "valid_timezone" "Fuso orario non valido o non presente in /usr/share/zoneinfo.")" || return 0
    TIMEZONE="$custom"
  else
    TIMEZONE="$choice"
  fi
  EN_TIMEZONE=1
}

configure_locale_tui() {
  local choice custom
  choice="$(tui_select_from_list "Locale di sistema" 1 "$LOCALE" \
    "it_IT.UTF-8" "en_US.UTF-8" "en_GB.UTF-8" "de_DE.UTF-8" "fr_FR.UTF-8")" || return 0
  if [[ "$choice" == "CUSTOM" ]]; then
    custom="$(tui_prompt_value "Locale personalizzato" \
      "Formato tipico: lingua_PAESE.UTF-8 (es. it_IT.UTF-8)" \
      "$LOCALE" "valid_locale" "Formato locale non valido.")" || return 0
    LOCALE="$custom"
  else
    LOCALE="$choice"
  fi
  EN_LOCALE=1
}

configure_keyboard_tui() {
  local choice custom
  choice="$(tui_select_from_list "Layout tastiera" 1 "$KEYMAP" \
    "it" "us" "gb" "de" "fr" "ch")" || return 0
  if [[ "$choice" == "CUSTOM" ]]; then
    custom="$(tui_prompt_value "Layout tastiera personalizzato" \
      "Codice layout X11/console (es. it, us, de)" \
      "$KEYMAP" "valid_keymap" "Codice layout non valido.")" || return 0
    KEYMAP="$custom"
  else
    KEYMAP="$choice"
  fi
  EN_KEYBOARD=1
}

configure_network_tui() {
  (( SKIP_NETWORK )) && return 0

  local -a ifaces=()
  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] && ifaces+=("$line")
  done < <(list_interfaces)

  if [[ -z "$NET_IFACE" ]]; then
    NET_IFACE="$(get_interface)"
    [[ -z "$NET_IFACE" && ${#ifaces[@]} -gt 0 ]] && NET_IFACE="${ifaces[0]}"
  fi

  if (( ${#ifaces[@]} > 0 )); then
    local sel_iface
    sel_iface="$(tui_select_from_list "Interfaccia di rete" 1 "${NET_IFACE:-${ifaces[0]}}" "${ifaces[@]}")" || return 0
    if [[ "$sel_iface" == "CUSTOM" ]]; then
      sel_iface="$(tui_prompt_value "Nome interfaccia di rete" \
        "Inserisci il nome dell'interfaccia (es. eth0, ens3, enp3s0)" \
        "$NET_IFACE" "" "")" || return 0
    fi
    NET_IFACE="$sel_iface"
  else
    NET_IFACE="$(tui_prompt_value "Nome interfaccia di rete" \
      "Nessuna interfaccia rilevata automaticamente; inserisci il nome" \
      "$NET_IFACE" "" "")" || return 0
  fi

  local mode_sel
  mode_sel="$(tui_select_from_list "Modalità IPv4 per $NET_IFACE" 0 "$NET_MODE" "dhcp" "static")" || return 0
  NET_MODE="$mode_sel"

  if [[ "$NET_MODE" == "static" ]]; then
    local ip_val mask_val prefix_val gw_val dns_val
    ip_val="$(tui_prompt_value "Indirizzo IPv4 statico ($NET_IFACE)" \
      "Esempio: 192.168.1.50" \
      "${NET_IP:-192.168.1.50}" "valid_ipv4" "Indirizzo IPv4 non valido.")" || return 0
    NET_IP="$ip_val"

    local current_mask_disp="${NET_PREFIX:-24}"
    while true; do
      mask_val="$(tui_prompt_value "Subnet mask o prefisso CIDR ($NET_IFACE)" \
        "Esempio: 24 oppure 255.255.255.0" \
        "$current_mask_disp" "" "")" || return 0
      if prefix_val="$(parse_mask_or_prefix "$mask_val")"; then
        NET_PREFIX="$prefix_val"
        break
      fi
      tui_clear
      printf '%sSubnet mask o prefisso CIDR non valido: %s%s\n\nPremi un tasto per riprovare...' "$C_RED" "$mask_val" "$C_RESET"
      read -rsn1 _ || true
    done

    gw_val="$(tui_prompt_value "Gateway IPv4 ($NET_IFACE)" \
      "Esempio: 192.168.1.1" \
      "${NET_GATEWAY:-192.168.1.1}" "valid_ipv4" "Gateway IPv4 non valido.")" || return 0
    NET_GATEWAY="$gw_val"

    dns_val="$(tui_prompt_value "Server DNS separati da spazio ($NET_IFACE)" \
      "Esempio: 1.1.1.1 8.8.8.8" \
      "$NET_DNS" "valid_dns_list" "Uno o più indirizzi DNS non sono IPv4 validi.")" || return 0
    NET_DNS="$dns_val"
  fi

  EN_NETWORK=1
}

net_summary_string() {
  if (( SKIP_NETWORK )); then
    printf 'disabilitata (--skip-network)'
    return
  fi
  local iface_disp="${NET_IFACE:-auto}"
  if [[ "$NET_MODE" == "dhcp" ]]; then
    printf '%s [DHCP]' "$iface_disp"
  else
    printf '%s [Statica: %s/%s gw %s dns: %s]' \
      "$iface_disp" "${NET_IP:-?}" "${NET_PREFIX:-?}" "${NET_GATEWAY:-?}" "${NET_DNS:-?}"
  fi
}

# Schermata di riepilogo prima dell'avvio
tui_summary_screen() {
  while true; do
    tui_clear
    printf '%s%s=== Riepilogo configurazione ===%s\n\n' "$C_CYAN" "$C_BOLD" "$C_RESET"

    printf '  1. Fuso orario : %s%-10s%s  (%s)\n' \
      "$C_BOLD" "$( (( EN_TIMEZONE )) && printf 'ATTIVO' || printf 'SALTATO' )" "$C_RESET" "$TIMEZONE"
    printf '  2. Locale      : %s%-10s%s  (%s)\n' \
      "$C_BOLD" "$( (( EN_LOCALE )) && printf 'ATTIVO' || printf 'SALTATO' )" "$C_RESET" "$LOCALE"
    printf '  3. Tastiera    : %s%-10s%s  (%s)\n' \
      "$C_BOLD" "$( (( EN_KEYBOARD )) && printf 'ATTIVO' || printf 'SALTATO' )" "$C_RESET" "$KEYMAP"
    printf '  4. Rete        : %s%-10s%s  (%s)\n' \
      "$C_BOLD" "$( (( EN_NETWORK && !SKIP_NETWORK )) && printf 'ATTIVO' || printf 'SALTATO' )" "$C_RESET" "$(net_summary_string)"

    if [[ $EUID -ne 0 ]]; then
      printf '\n%sNota: non sei root (EUID=%d). L'\''esecuzione reale richiederà: sudo bash setup.sh%s\n' \
        "$C_YELLOW" "$EUID" "$C_RESET"
    fi

    printf '\n%s[Invio] Avvia configurazione   [Esc / b] Torna al menu   [q] Esci%s\n' "$C_DIM" "$C_RESET"
    local key
    key="$(read_key)"
    case "$key" in
      ENTER) return 0 ;;
      ESC|b|B) return 1 ;;
      q|Q) cleanup_terminal; exit 0 ;;
    esac
  done
}

# Menu principale interattivo: frecce su/giù, Spazio per spuntare, destra/e per parametri
run_tui() {
  tui_init || {
    warn "Terminale non interattivo rilevato: uso configurazione predefinita."
    return 0
  }

  local cursor=0
  local total_rows=6 # 4 moduli + "Avvia / Riepilogo..." + "Esci"

  while true; do
    tui_clear
    printf '%s%slinux-setup v%s%s — %s%s%s\n' \
      "$C_CYAN" "$C_BOLD" "$VERSION" "$C_RESET" "$C_DIM" "${PRETTY_NAME:-$ID}" "$C_RESET"
    printf '%s[↑/↓] Scorri   [Spazio] Abilita/Disabilita   [→ / e] Modifica parametri   [Invio] Riepilogo   [a] Tutti   [n] Nessuno   [q] Esci%s\n\n' \
      "$C_DIM" "$C_RESET"

    local -a rows=()
    local c_tz c_loc c_kb c_net net_active

    (( EN_TIMEZONE )) && c_tz="${C_GREEN}[✓]${C_RESET}" || c_tz="${C_DIM}[ ]${C_RESET}"
    (( EN_LOCALE ))   && c_loc="${C_GREEN}[✓]${C_RESET}" || c_loc="${C_DIM}[ ]${C_RESET}"
    (( EN_KEYBOARD )) && c_kb="${C_GREEN}[✓]${C_RESET}" || c_kb="${C_DIM}[ ]${C_RESET}"

    net_active=0
    (( EN_NETWORK && !SKIP_NETWORK )) && net_active=1
    (( net_active )) && c_net="${C_GREEN}[✓]${C_RESET}" || c_net="${C_DIM}[ ]${C_RESET}"

    rows+=(
      "$(printf '%s Fuso orario  -> %s%s%s' "$c_tz" "$C_BOLD" "$TIMEZONE" "$C_RESET")"
      "$(printf '%s Locale       -> %s%s%s' "$c_loc" "$C_BOLD" "$LOCALE" "$C_RESET")"
      "$(printf '%s Tastiera     -> %s%s%s' "$c_kb" "$C_BOLD" "$KEYMAP" "$C_RESET")"
      "$(printf '%s Rete         -> %s%s%s' "$c_net" "$C_BOLD" "$(net_summary_string)" "$C_RESET")"
      "$(printf '%s%s▸ Procedi al riepilogo ed esegui%s' "$C_CYAN" "$C_BOLD" "$C_RESET")"
      "$(printf '%sEsci senza applicare modifiche%s' "$C_RED" "$C_RESET")"
    )

    local i
    for (( i=0; i<total_rows; i++ )); do
      if (( i == 4 )); then
        printf '\n'
      fi
      if (( i == cursor )); then
        printf '  %s► %s%s\n' "$C_REV" "${rows[$i]}" "$C_RESET"
      else
        printf '    %s\n' "${rows[$i]}"
      fi
    done

    if (( SKIP_NETWORK )); then
      printf '\n%sNota: --skip-network attivo, la configurazione di rete è bloccata.%s\n' "$C_YELLOW" "$C_RESET"
    fi

    local key
    key="$(read_key)"
    case "$key" in
      UP)
        (( cursor = (cursor - 1 + total_rows) % total_rows ))
        ;;
      DOWN)
        (( cursor = (cursor + 1) % total_rows ))
        ;;
      SPACE)
        case "$cursor" in
          0) (( EN_TIMEZONE = !EN_TIMEZONE )) ;;
          1) (( EN_LOCALE = !EN_LOCALE )) ;;
          2) (( EN_KEYBOARD = !EN_KEYBOARD )) ;;
          3)
            if (( SKIP_NETWORK )); then
              :
            else
              (( EN_NETWORK = !EN_NETWORK ))
            fi
            ;;
          4)
            if tui_summary_screen; then
              cleanup_terminal
              return 0
            fi
            ;;
          5)
            cleanup_terminal
            exit 0
            ;;
        esac
        ;;
      RIGHT|e|E)
        case "$cursor" in
          0) configure_timezone_tui ;;
          1) configure_locale_tui ;;
          2) configure_keyboard_tui ;;
          3) configure_network_tui ;;
        esac
        ;;
      ENTER)
        if (( cursor == 5 )); then
          cleanup_terminal
          exit 0
        fi
        if tui_summary_screen; then
          cleanup_terminal
          return 0
        fi
        ;;
      a|A)
        EN_TIMEZONE=1
        EN_LOCALE=1
        EN_KEYBOARD=1
        (( SKIP_NETWORK )) || EN_NETWORK=1
        ;;
      n|N)
        EN_TIMEZONE=0
        EN_LOCALE=0
        EN_KEYBOARD=0
        EN_NETWORK=0
        ;;
      q|Q)
        cleanup_terminal
        exit 0
        ;;
    esac
  done
}

# --- Moduli di configurazione sistema ---

# 1. Fuso orario
setup_timezone() {
  (( EN_TIMEZONE )) || { info "Fuso orario saltato."; return; }
  info "Configuro il fuso orario: $TIMEZONE"
  command -v timedatectl >/dev/null || die "timedatectl non disponibile."
  timedatectl set-timezone "$TIMEZONE"
  ok "Fuso orario: $(timedatectl show -p Timezone --value)"
}

# 2. Locale
setup_locale() {
  (( EN_LOCALE )) || { info "Locale saltato."; return; }
  info "Configuro il locale: $LOCALE"
  command -v locale-gen >/dev/null || {
    info "Installo il pacchetto locales."
    apt-get update
    apt-get install -y locales
  }

  backup_file /etc/locale.gen
  backup_file /etc/default/locale

  if ! grep -Eq "^[[:space:]]*${LOCALE//./\\.}[[:space:]]+UTF-8" /etc/locale.gen; then
    printf '%s UTF-8\n' "$LOCALE" >> /etc/locale.gen
  fi
  locale-gen "$LOCALE"
  update-locale LANG="$LOCALE" LC_TIME="$LOCALE" LC_NUMERIC="$LOCALE" LC_MONETARY="$LOCALE" LC_PAPER="$LOCALE" LC_MEASUREMENT="$LOCALE"
  ok "Locale generato e impostato. Potrebbe essere necessario effettuare un nuovo login."
}

# 3. Tastiera
setup_keyboard() {
  (( EN_KEYBOARD )) || { info "Tastiera saltata."; return; }
  info "Configuro la tastiera: $KEYMAP"
  if command -v localectl >/dev/null; then
    local kb_ok=0
    if localectl set-keymap "$KEYMAP"; then kb_ok=1; else warn "Impossibile impostare la keymap console con localectl (normale in WSL/container)."; fi
    if localectl set-x11-keymap "$KEYMAP"; then kb_ok=1; else warn "Impossibile impostare la keymap X11 con localectl."; fi
    if (( ! kb_ok )); then
      warn "Tastiera non configurata."
      return 0
    fi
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
  ok "Configurazione tastiera applicata (nuovo login/sessione necessario in alcuni ambienti)."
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
      for server in $dns; do dns_yaml+="        - ${server}"$'\n'; done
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
  (( EN_NETWORK )) || { info "Rete saltata."; return; }
  (( SKIP_NETWORK )) && { info "Rete saltata (--skip-network)."; return; }
  if (( ASSUME_YES )); then
    info "Modalità --yes: rete lasciata invariata."
    return
  fi
  if [[ ! -t 0 ]]; then
    warn "Nessun terminale interattivo: rete lasciata invariata."
    return
  fi

  echo
  info "Configurazione rete"
  local iface
  iface="${NET_IFACE:-$(get_interface)}"
  [[ -n "$iface" ]] || { warn "Nessuna interfaccia di rete individuata."; return; }
  info "Interfaccia selezionata: $iface"

  local mode="$NET_MODE" cidr="" gateway="$NET_GATEWAY" dns="$NET_DNS"

  if [[ "$mode" == "dhcp" ]]; then
    read -r -p "Modalità attuale: DHCP. Confermi [d]hcp oppure vuoi passare a [s]tatica? [D/s] " ans
    [[ "${ans,,}" =~ ^(s|statica|static)$ ]] && mode="static"
  fi

  if [[ "$mode" == "static" ]]; then
    local ip mask prefix
    ip="${NET_IP:-}"
    if [[ -z "$ip" ]]; then
      read -r -p "Indirizzo IPv4 (es. 192.168.1.50): " ip
    fi
    valid_ipv4 "$ip" || die "Indirizzo IPv4 non valido."

    if [[ -n "${NET_PREFIX:-}" ]]; then
      prefix="$NET_PREFIX"
    else
      read -r -p "Netmask (es. 255.255.255.0 oppure prefisso 24): " mask
      prefix="$(parse_mask_or_prefix "$mask")" || die "Netmask non valida."
    fi
    cidr="$ip/$prefix"

    if [[ -z "$gateway" ]]; then
      read -r -p "Gateway IPv4: " gateway
    fi
    valid_ipv4 "$gateway" || die "Gateway IPv4 non valido."

    if [[ -z "$dns" ]]; then
      read -r -p "DNS (separati da spazio, es. 1.1.1.1 8.8.8.8): " dns
    fi
    valid_dns_list "$dns" || die "DNS non valido."
  fi

  confirm "Confermi la modifica della rete ($mode) su $iface? La connessione può interrompersi." || {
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

# --- Avvio ---

main() {
  if (( ASSUME_YES )); then
    EN_NETWORK=0
  else
    run_tui
  fi

  [[ $EUID -eq 0 ]] || die "Esegui come root per applicare le modifiche: sudo bash setup.sh"

  mkdir -p "$(dirname "$LOG_FILE")" "$BACKUP_DIR"
  touch "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
  LOG_REDIRECTED=1

  echo
  info "Avvio configurazione sistema"
  info "Backup in: $BACKUP_DIR"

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
}

# Con "curl ... | sudo bash" lo stdin e' la pipe che contiene lo script stesso:
# la TUI non partirebbe e i "read" consumerebbero righe dello script.
# In quel caso l'input viene letto dal terminale reale (/dev/tty), se disponibile.
# Bash legge l'intero blocco if/fi prima di eseguirlo.
if [[ ! -t 0 ]] && (: </dev/tty) 2>/dev/null; then
  main "$@" </dev/tty
else
  main "$@"
fi
exit $?
