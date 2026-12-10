# linuxCmdSimplifier

Console di amministrazione in italiano per Debian, Ubuntu, Linux Mint, Alpine e postmarketOS. Il menu funziona con Bash e usa gli strumenti della distribuzione.

Dalla directory del progetto, apri un terminale ed esegui

```sh
sudo bash setup.sh
```

Su Alpine e postmarketOS puoi usare `doas bash setup.sh`. È necessario avere Bash installato. Con `bash setup.sh` puoi consultare i dati accessibili al tuo utente. Le modifiche richiedono privilegi di amministrazione.

## System setup

Apri **System setup** per configurare fuso orario, locale, tastiera, IPv4 o Wi-Fi. Premi **Spazio** per includere o escludere un modulo e **Invio** per modificarne i valori. Rete e Wi-Fi sono inizialmente deselezionati.

Per applicare la bozza scegli **Riepilogo e applica**, controlla i moduli e conferma con **Sì**. **Esc** dal menu System setup scarta la bozza. Puoi usare gli altri gestori e uscire senza applicare il provisioning. Questa versione richiede un terminale interattivo e rifiuta la precedente opzione `--yes`.

IPv4 usa NetworkManager o Netplan e il Wi-Fi usa NetworkManager. Quando si usa Netplan, compare anche la sua conferma temporizzata della connessione. I log del provisioning sono in `/var/log/linux-setup.log` e i backup in `/var/backups/linux-setup/`. Con `--skip-network` si bloccano IPv4 e Wi-Fi in System setup e si nasconde il gestore delle schede di rete.

## Gestori del menu principale

| Gestore | Operazioni |
| --- | --- |
| Pacchetti | Aggiornamento degli indici, upgrade, installazione, disinstallazione e pulizia cache tramite APT o APK. APT offre anche la rimozione delle dipendenze inutilizzate. Installazione, rimozione e upgrade mostrano la simulazione prima della conferma. |
| Docker | Installa o rimuove il pacchetto della distribuzione (`docker.io` su Debian e derivate, `docker` su Alpine). Avvia o ferma il servizio e i singoli container sul socket locale. La rimozione conserva i volumi. |
| USB e regole udev | Mostra VID, PID e seriali. Crea, consulta e rimuove alias persistenti sotto `/dev/linux-setup/` per porte seriali USB o dispositivi USB, inclusi quelli già esposti tramite USB/IP. Usa il seriale per distinguere dispositivi identici. Ricollega il dispositivo dopo la modifica. Richiede udev attivo. |
| Archiviazione | Mostra spazio libero, inode e dimensioni delle directory in KiB, ordinate per occupazione e limitate al filesystem scelto. |
| UFW | Stato, attivazione, disattivazione, aggiunta e rimozione di regole in ingresso per porta e protocollo. |
| iptables IPv4 | Mostra la tabella filter. Aggiunge in fondo a INPUT regole TCP/UDP ACCEPT o DROP e rimuove quelle contrassegnate dal gestore. Le regole sono temporanee. Con UFW attivo le modifiche passano dal gestore UFW. |
| Utenti | Elenco degli account locali, creazione con home e password bloccata, gruppi, impostazione password e rimozione conservando la home. La selezione per modifica esclude root, gli account di sistema e l’utente di sessione identificabile. |
| Schede di rete | Interfacce, indirizzi, rotte IPv4 e attivazione o disattivazione immediata del collegamento. |
| Fail2ban | Stato, dettagli delle jail, blocco e sblocco di IPv4, avvio e arresto del servizio. |

I gestori mostrano l’esito di ogni comando. Per installare uno strumento mancante usa **Pacchetti**. La gestione dei servizi richiede systemd attivo o OpenRC. Prima di cambiare il firewall o disattivare una scheda da remoto, verifica la porta SSH e l’interfaccia della sessione.

## Navigazione

- **↑ / ↓** o **j / k** per spostarti nei menu. **Invio** o **→** per aprire.
- **Esc** o **←** per tornare indietro. Nei campi di testo **Backspace** cancella e **Ctrl+U** svuota il campo.
- **PgSu / PgGiù**, **Home** e **Fine** per scorrere i risultati lunghi.
- Nelle conferme è preselezionato **No**. Le azioni già confermate nei singoli gestori hanno effetto immediato.

## Verifica locale

```sh
bash -n setup.sh
bash tests/managers.sh
python3 tests/tui.py
```

I test dei gestori usano comandi sostitutivi e directory temporanee. I test della TUI pilotano un terminale simulato. Con `fakeroot` installato verificano anche le conferme e gli errori delle operazioni privilegiate.
