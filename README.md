# linuxCmdSimplifier

Configurazione iniziale guidata di un sistema Linux, da terminale, con un'interfaccia testuale (TUI).

```sh
curl -fsSL https://easylinux.fn.deltonn.it | sudo bash
```

Su postmarketOS / Alpine serve prima bash:

```sh
sudo apk add bash curl
curl -fsSL https://easylinux.fn.deltonn.it | doas bash
```

## Cosa configura

| Modulo      | Debian / Ubuntu / Mint                  | postmarketOS / Alpine                                 |
|-------------|-----------------------------------------|-------------------------------------------------------|
| Fuso orario | `timedatectl`                           | `timedatectl` (systemd) o `/etc/localtime` + tzdata   |
| Locale      | `locale-gen` + `update-locale`          | `musl-locales` + `/etc/profile.d` (e `localectl`)     |
| Tastiera    | `localectl` o `keyboard-configuration`  | `localectl` (systemd) o `setup-keymap`                |
| Rete IPv4   | NetworkManager o Netplan, DHCP/statico  | NetworkManager                                        |
| Wi-Fi       | NetworkManager (`nmcli`)                | NetworkManager (`nmcli`)                              |

Rete e Wi-Fi restano disattivati finché non li configuri dal menu. Prima di modificare, i file vengono
salvati in `/var/backups/linux-setup/`; il log è in `/var/log/linux-setup.log`.

## Tasti

- `↑` `↓` (o `j` `k`): sposta · `PgSu` `PgGiù` `Home` `Fine`
- `Invio` o `→`: apri / scegli / avanti
- `Esc`, `←` o `Backspace`: indietro di un passo
- `Spazio`: attiva o disattiva un modulo
- Nelle liste lunghe (fusi, locale, layout, reti Wi-Fi) basta digitare per cercare
- `q`: esci senza applicare nulla

## Opzioni

```sh
sudo bash setup.sh --yes            # nessuna domanda: fuso, locale e tastiera predefiniti
sudo bash setup.sh --skip-network   # nasconde rete e Wi-Fi
```
