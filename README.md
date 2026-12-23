# 📝 Wxnderlist – Proxmox-Installer

Ein-Klick-Installer für [Wxnderlist](https://github.com/myobie/wxnderlist) (MIT) auf Proxmox VE –
im Stil der [Proxmox VE Community Scripts](https://community-scripts.github.io/ProxmoxVE/).

**Wxnderlist** ist eine Self-Hosted-Listen-App („Make and share lists“): Listen und To-dos,
gemeinsam nutzbar über die Web-App, iPhone-/iPad-/Mac-Apps, die CLI `wx` und einen
**MCP-Server** für Claude, ChatGPT & Co. Der Server ist in **Elixir/Phoenix** geschrieben,
nutzt **PostgreSQL 17** und Dateispeicher. Selbst gehostet gibt es **keine Selbstregistrierung**:
Ein Admin legt Personen an und erzeugt Einmal-Sign-in-Links.
Der Installer ergänzt beim Build einen kleinen lokalen Patch für **E-Mail+Passwort-Login** des
Admin-Kontos (Upstream selbst ist passwortlos und braucht ohne SMTP einen Sign-in-Link). Die
Erfolgsmeldung zeigt deshalb am Ende **E-Mail und Passwort** direkt zum Anmelden.

![Vorschaubild der Web-UI von Wxnderlist](docs/preview.png)

## Installation (Einzeiler, auf dem Proxmox-Host als root)

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/WxnderlistServer/main/install/wxnderlist.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen):

```bash
... " --email du@example.com                              # Admin-E-Mail (Default admin@wxnderlist.local)
... " --id 150 --port 4000 --memory 4096 --disk 16
... " --ip 192.168.1.50/24 --gateway 192.168.1.1         # statische IP statt DHCP
... " --host wx.example.com                               # öffentlicher Host (Domain/Proxy)
... " --storage local-lvm                                # Storage explizit wählen
```

Was das Script tut:

- erstellt einen **unprivilegierten LXC** (Debian 13, Default: **4 vCPU, 4 GB RAM, 16 GB Disk**,
  Hostname `wxnderlist`, `nesting=1,keyctl=1`, `onboot=1`, nächste freie CT-ID)
- installiert **Docker CE** im Container (Fallback: Debian `docker.io`; bei LXC-Overlay-Problemen
  automatisch `vfs`)
- holt den Upstream-Quellcode (gepinnt auf den getesteten Commit) nach `/opt/wxnderlist/src`,
  wendet den lokalen Patch `patches/wxnderlist-password-login.patch` an (E-Mail+Passwort-Login für
  den Admin, PBKDF2-Hash) und baut die Docker-Images aus Upstream-`Dockerfile` + `all-in-one/Dockerfile`
  (Tags `wxnderlist:<sha>-pw1` / `wxnderlist-all-in-one:<sha>-pw1`; Elixir-Release + PostgreSQL 17 +
  lokaler Dateispeicher in **einem** Container)
- startet den Container `wxnderlist` per **systemd** (`Restart=always`, Port `4000`,
  Docker-Volume `wxnderlist-data` für `/data`, Backup-Verzeichnis `/opt/wxnderlist/backups`)
- legt die Konfiguration in `/opt/wxnderlist/wxnderlist.env` ab (`WX_HOST=<CT-IP>`, `WX_PORT=4000`,
  `WX_ADMIN_EMAIL=<admin>`, `WX_ADMIN_PASSWORD_HASH=pbkdf2_sha256$…`, `chmod 600`) – weitere optionale
  Upstream-Einstellungen (SMTP, Hosts, …) können dort ergänzt werden
- richtet ein **tägliches Backup** (03:00, 14 Stück, Datenbank + Dateien) per systemd-Timer ein
- legt den ersten Admin an (`--email`, Default `admin@wxnderlist.local`), erzeugt ein zufälliges
  Passwort (`/opt/wxnderlist/admin-password.txt`, `chmod 600`, Hash in `wxnderlist.env`) und zeigt
  **E-Mail + Passwort** in der Erfolgsmeldung; zusätzlich wird ein Einmal-Sign-in-Link (2 Tage
  gültig, einmal nutzbar) erzeugt
- verifiziert: `systemctl is-active wxnderlist`, `GET /_health` = 200 (mit Commit-SHA),
  `GET /sign_in` = 200 mit Passwortfeld, Erreichbarkeit vom Proxmox-Host

> **Erster Build dauert ca. 10–20 Minuten** (Elixir, Rust-NIF, Node-Assets, Tailwind).
> Danach ist der CT sofort startklar; Updates bauen nur bei neuem Upstream-Commit oder Patch-Stand.

### Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| Build (einmalig, Standard) | 4 | 4096 MB | 16 GB |
| Build auf knappem Host (`--cpu 2 --memory 3072`) | 2 | 3072 MB | 16 GB |
| Laufzeit (wenige Personen, Listen) | 1–2 | 1024–2048 MB | 8–16 GB |

Der Default ist auf den einmaligen Docker-Build ausgelegt (Rust-NIF + Elixir-Release).
Im Betrieb reicht deutlich weniger; `--memory/--cpu` lassen sich beim Install setzen.
**Storage:** Thin-Pools (`lvmthin`) werden nur mit Reserve (25 %, min. 5 GB) automatisch gewählt;
ist der Thin-Pool zu voll, wählt der Installer `dir`/`lvm` – reicht nirgends genug Platz, bricht er
**vor** `pct create` ab. Auf dicht belegten Hosts (z. B. ProxSmartHome mit >84 % belegtem Thin-Pool)
`--storage local-lvm` explizit angeben: Thin belegt nur den tatsächlich geschriebenen Platz.

### Optionen

| Option | Bedeutung |
|---|---|
| `--id <N>` | Container-ID (Default: nächste freie ID) |
| `--port <N>` | Web-Port im Container (Default: `4000`) |
| `--email <adresse>` | Admin-E-Mail (Default `admin@wxnderlist.local`); E-Mail+Passwort in der Erfolgsmeldung |
| `--host <name>` | Öffentlicher Hostname (Default: CT-IP; z. B. Domain hinter Reverse-Proxy) |
| `--ref <git-ref>` | Upstream-Commit/Tag (Default: gepinnter Stand; bei `--update`: `main`) |
| `--cpu <N>`, `--memory <MB>`, `--disk <GB>`, `--swap <MB>` | LXC-Ressourcen |
| `--ip <IP/CIDR>`, `--gateway <IP>` | Statische IP statt DHCP |
| `--storage <name>`, `--template-storage <name>` | Storage explizit wählen |
| `--password <pw>`, `--sshkey <datei\|url>` | CT-Root-Passwort / SSH-Public-Key |
| `--update` | Quellcode + Images neu bauen, Neustart (Daten, Admin, Konfiguration bleiben) |
| `--status` | Zustand, Version, Container-Health, HTTP-Check, letztes Backup |
| `--uninstall [--yes]` | Container inkl. Daten löschen |
| `--force` | Bestehenden `wxnderlist`-CT zerstören und neu anlegen |
| `--non-interactive`, `--yes`, `--debug`, `--help` | Automation / Trace / Hilfe |

## Nach der Installation

Am Ende zeigt die Summary:

- **Web-URL:** `http://<CT-IP>:4000` (bei `--host` die Domain)
- **Admin-Login: E-Mail + Passwort** (Default `admin@wxnderlist.local`, mit `--email` eigene Adresse) –
  damit direkt auf `/sign_in` anmelden; das Passwort steht auch root-only in
  `/opt/wxnderlist/admin-password.txt` (0600)
- **Einmal-Sign-in-Link** als Alternative (2 Tage gültig, einmal nutzbar)
- CT-ID, Version (Commit), ggf. Root-Passwort, Verwaltungsbefehle

**Wichtig:** Auf einem Self-Hosted-Server kann sich niemand selbst registrieren. Der Admin wird vom
Installer automatisch angelegt (Adresse per `--email`, beim bestehenden CT per `--update --email`
änderbar). Der lokale Passwort-Login gilt für diese Admin-Adresse; weitere Personen werden per
`people add` angelegt und melden sich über Einladungs-/Sign-in-Links an (oder der Admin lädt sie in
Settings ▸ People ein):

```bash
# auf dem Proxmox-Host:
pct exec <CT-ID> -- docker exec wxnderlist /app/people add du@example.com --admin
# weitere Personen anlegen:
pct exec <CT-ID> -- docker exec wxnderlist /app/people add ann@example.com --name "Ann"
# neuen Sign-in-Link erzeugen / Personen verwalten:
pct exec <CT-ID> -- docker exec wxnderlist /app/people link du@example.com
pct exec <CT-ID> -- docker exec wxnderlist /app/people list
```

Der Link ist **2 Tage gültig und einmal nutzbar**. Im Web gibt es unter **Settings ▸ People**
(als Admin) dieselben Funktionen inkl. Einladen, Admin/Mitglied, Abmelden, Entfernen.

**Admin-Passwort ändern/rotieren:** im Container `/opt/wxnderlist/admin-password.txt` löschen und
`--update` ausführen – der Installer erzeugt ein neues Passwort, aktualisiert den PBKDF2-Hash
(210.000 Iterationen, SHA-256) in `wxnderlist.env` und zeigt beides in der Erfolgsmeldung.

**Apps & CLI verbinden:**

- **iPhone/iPad-App:** App Store – siehe [iPhone-/iPad-App verbinden](#iphone-ipad-app-verbinden).
- **Mac-App:** Download unter https://wxnderlist.app (macOS 26 oder neuer); dort ebenfalls
  **„Use another server…“** bzw. Settings ▸ Account ▸ **Server** wählen.
- CLI `wx` (Linux/macOS): `wx login --link "<sign-in-link>"` (Binary:
  `https://github.com/myobie/wxnderlist/releases/latest`).
- MCP für AI-Assistenten: `http://<CT-IP>:4000/mcp` (siehe Upstream
  [docs/mcp-oauth.md](https://github.com/myobie/wxnderlist/blob/main/docs/mcp-oauth.md);
  Web-Clients von außen brauchen HTTPS).

**E-Mail (optional):** Der lokale Admin-Passwort-Login funktioniert ohne SMTP. Ohne SMTP werden
Upstream-Sign-in-Codes nicht gemailt – Einmal-Links aus Settings ▸ People / CLI funktionieren
trotzdem; weitere Personen nutzen diese Links. Für E-Mail-Codes und Benachrichtigungen in
`/opt/wxnderlist/wxnderlist.env` ergänzen (z. B. `MAIL_FROM`, `SMTP_HOST`, `SMTP_USERNAME`,
`SMTP_PASSWORD`), danach:

```bash
pct exec <CT-ID> -- systemctl restart wxnderlist
```

## iPhone-/iPad-App verbinden

Die offizielle **Wxnderlist-App für iPhone und iPad** gibt es im App Store und als TestFlight-Beta:

- **App Store:** https://apps.apple.com/app/wxnderlist/id6844573358
- **TestFlight-Beta** (neuere Versionen früher): https://wxnderlist.app/beta
  (Beitritt über https://testflight.apple.com/join/ZURPxhJG)
- Voraussetzung laut Upstream-Projekt: **iOS/iPadOS 26** oder neuer.

**Mit dem eigenen Server verbinden:**

1. App installieren und öffnen.
2. Auf dem Anmeldebildschirm **„Use another server…“** wählen und die Serveradresse
   eintragen, z. B. `http://<CT-IP>:4000` (im LAN z. B. `http://10.120.1.12:4000`).
   Bei einem Hostnamen immer mit `http://` beginnen, wenn kein HTTPS eingerichtet ist.
   Ist die App bereits woanders angemeldet: **Settings ▸ Account ▸ Server** bzw.
   **„Sign In to Another Server…“** – das meldet zuerst ab, die Listen auf dem alten Server
   bleiben erhalten.
3. Da auf einem Self-Hosted-Server niemand sich selbst registrieren kann, muss die Person
   angelegt sein. Einen **Einmal-Sign-in-Link** (2 Tage gültig, einmal nutzbar) erzeugst du
   auf dem Proxmox-Host:

   ```bash
   # Admin (bzw. bestehende Person):
   pct exec <CT-ID> -- docker exec wxnderlist /app/people link du@example.com
   # Neue Person anlegen (gibt direkt einen Link aus):
   pct exec <CT-ID> -- docker exec wxnderlist /app/people add ann@example.com --name "Ann"
   ```

   Der Link steht auch im Container unter `/opt/wxnderlist/admin-link.txt` (Admin) bzw. in
   der Installer-Summary. Öffne ihn auf dem iPhone: **„Open in the Wxnderlist App“** wählen
   (alternativ im Safari-Kontext „Sign In“). Danach ist die App mit dem Server verbunden.
4. **Alternative ohne Link:** Im bereits angemeldeten Web unter **Settings ▸ Account ▸
   Add a Device** einen **QR-Code/Code** erzeugen und in der App eingeben.

> **Hinweis:** Der lokale **E-Mail+Passwort-Login gilt nur für die Web-Oberfläche**. Die
> iPhone-/iPad-App nutzt den Upstream-Login per Einmal-Sign-in-Link bzw. Geräte-Code. Für den
> Admin funktioniert der Link genauso; weitere Personen bekommen ihren Link über
> `people add`/`people link` oder Einladung in Settings ▸ People.

**Netzwerk:** Im vertrauenswürdigen LAN funktioniert `http://<CT-IP>:4000` (auch in den Apps).
Für Zugriff von unterwegs **kein HTTP ins Internet öffnen**, sondern HTTPS/Tailscale nutzen
(siehe [HTTPS & Reverse-Proxy](#https--reverse-proxy)); die Serveradresse in der App dann mit
`https://…` eintragen. Nach einem Serveradress-/HTTPS-Wechsel muss man sich auf den Geräten neu
anmelden.

## Verwaltung (auf dem Proxmox-Host)

```bash
# Status (Service, Container-Health, Version, HTTP, letztes Backup)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/WxnderlistServer/main/install/wxnderlist.sh)" --status

# Update: holt Upstream main, baut neue Images, tauscht mit Rollback-Schutz
… " --update

# Update mit Admin-E-Mail (setzt Admin-Adresse; Passwort bleibt und wird wieder angezeigt)
… " --update --email du@example.com
# Passwort rotieren: vorher pct exec <CT-ID> -- rm -f /opt/wxnderlist/admin-password.txt; dann --update

# Deinstallieren (Container + Daten weg; vorher Rückfrage, mit --yes ohne)
… " --uninstall --yes
```

Im Container:

- **Daten:** Docker-Volume `wxnderlist-data` → `/data` (PostgreSQL, Dateien, `secret_key_base`).
  Ein `--update` lässt das Volume unangetastet; die App macht vor Datenbank-Änderungen
  automatisch eine Sicherung in `/data/backups` (`before-update-…`, die letzte).
- **Backups:** systemd-Timer `wxnderlist-backup.timer` täglich 03:00 →
  `/opt/wxnderlist/backups/wx-YYYY-MM-DD-HHMMSS` (Datenbank-Dump + Dateien, 14 neueste).
  Manuell: `pct exec <CT-ID> -- /opt/wxnderlist/backup.sh`.
  **Aufbewahrung:** Backups enthalten alle Listen, Dateien und den Server-Schlüssel – vertraulich
  behandeln und regelmäßig auf ein anderes Gerät kopieren. Restore-Anleitung:
  [Upstream docs/self-hosting.md](https://github.com/myobie/wxnderlist/blob/main/docs/self-hosting.md)
  (Abschnitt „In one container“, Restoring mit `/import`).
- **Logs:** `pct exec <CT-ID> -- journalctl -u wxnderlist -n 100` bzw.
  `pct exec <CT-ID> -- docker logs --tail 100 wxnderlist`.
- **Konfiguration:** `/opt/wxnderlist/wxnderlist.env` (`chmod 600`), Service:
  `/etc/systemd/system/wxnderlist.service`, Startskript `/opt/wxnderlist/run.sh`.

## HTTPS & Reverse-Proxy

LAN-Betrieb über `http://<CT-IP>:4000` funktioniert vollständig (Web, Apps, CLI). Für
**HTTPS** (notwendig u. a. für MCP-Web-Clients, sichere Cookies und PWA-Installierbarkeit)
empfiehlt Upstream einen Reverse-Proxy (nginx/Caddy) oder Tailscale/Cloudflare Tunnel:
**[Upstream docs/self-hosting.md – Reaching it over HTTPS](https://github.com/myobie/wxnderlist/blob/main/docs/self-hosting.md#reaching-it-over-https).
Dabei in `/opt/wxnderlist/wxnderlist.env` z. B. setzen:

```ini
WX_HOST=wx.example.com
WX_SCHEME=https
WX_PORT=443
WX_OTHER_HOSTS=<CT-IP>          # optional, falls direkter LAN-Zugriff bleiben soll
```

und den Container auf `127.0.0.1` binden/Proxy davorsetzen (die systemd-Unit startet
`docker run -p ${WX_PORT}:4000`; für den Proxy die Portfreigabe anpassen). Details und
Header (`Host`, `X-Real-IP`, WebSockets) stehen in der Upstream-Doku.

## PWA & Mobile

Upstream liefert Manifest (`/manifest.webmanifest`), Icons (192, 512, maskable 512),
`apple-touch-icon` und `viewport-fit=cover` mit – die Web-App lässt sich auf dem Homescreen
ablegen. Einen eigenen **Service Worker** gibt es upstream nicht (kein Offline-Cache).
Chrome-Install-Prompt und Service-Worker-Funktionen brauchen einen **Secure Context**
(HTTPS oder `localhost`); über `http://<CT-IP>:4000` funktionieren Manifest/Icons und
iOS-„Zum Home-Bildschirm“-Web-Clip, der volle Install-Prompt erst hinter HTTPS.

## Bekannte Stolpersteine

| Problem | Ursache | Lösung |
|---|---|---|
| Build bricht ab / Exit 137 | RAM zu knapp (Elixir + Rust-NIF + BuildKit) | `--memory 4096` oder mehr, `--cpu 3–4`; `--update` erneut |
| Build dauert lange | Erster Build kompiliert Elixir-Release + Rust-NIF + Assets (~10–20 min) | normal; `--update` auf denselben Commit überspringt den Build |
| „Kein Storage hat genug Platz“ | Thin-Pool-Reserve (25 %/min. 5 GB) verletzt, `dir` zu klein | `--storage local-lvm` (Thin belegt nur echten Platz) oder Host aufräumen |
| Kein Login / „No account“ | Self-Hosted: keine Selbstregistrierung | Admin-Login mit E-Mail+Passwort aus der Summary; weitere Personen per `people add`/Einladung |
| E-Mail+Passwort-Login schlägt fehl | falsche Adresse oder falsches Passwort (gilt nur für `WX_ADMIN_EMAIL`) | E-Mail+Passwort aus der Summary nutzen; Passwort rotieren: `admin-password.txt` löschen + `--update` |
| Sign-in-Link ungültig | Link ist einmalig und 2 Tage gültig | neuen Link erzeugen (`people link <email>` oder Settings ▸ People) |
| Web-UI lädt, aber Aktionen/WebSocket scheitern nach IP-Wechsel | `WX_HOST` pinnt die Adresse; DHCP hat IP geändert | statische IP/DHCP-Reservierung, oder `--update` (setzt `WX_HOST` auf neue IP), ggf. `--host` |
| Kein E-Mail-Versand | kein SMTP in `.env` | Admin-Login per Passwort funktioniert weiter; für weitere Personen Links aus People/CLI nutzen oder SMTP in `/opt/wxnderlist/wxnderlist.env` ergänzen + `systemctl restart wxnderlist` |
| `http://` + Chrome-Install-Prompt fehlt | kein Secure Context | HTTPS-Reverse-Proxy/Tunnel verwenden |
| Docker startet im LXC nicht | overlay2 im unprivilegierten LXC nicht verfügbar | Installer testet automatisch `vfs` als Fallback |
| CT-IP nach Neustart anders | DHCP | statische IP (`--ip ... --gateway ...`) oder Reservierung im Router |

## Sicherheit

- LXC läuft **unprivilegiert** (`nesting=1,keyctl=1` nur für Docker).
- Keine Selbstregistrierung; Admin-Links sind **Einmal-Links** mit 2 Tagen Gültigkeit.
- Admin-Passwort: zufällig erzeugt (20 Zeichen), nur als **PBKDF2-SHA256-Hash** (210.000 Iterationen,
  Salt) in `wxnderlist.env` (`chmod 600`); Klartext root-only in `/opt/wxnderlist/admin-password.txt`
  (`chmod 600`). Es wird in der Erfolgsmeldung angezeigt – nach dem ersten Login rotieren, wenn die
  Ausgabe geteilt/gespeichert wurde; Rate-Limit auf Passwort-Versuche ist aktiv.
- Der lokale Patch (`patches/wxnderlist-password-login.patch`) ändert nur Sign-in-Formular/Controller,
  Rate-Limit und Hash-Prüfung; der Upstream-Code bleibt sonst unverändert.
- `wxnderlist.env` ist `chmod 600`; Passwörter/Hashes stehen nicht in Build-Logs; das
  Installer-Log auf dem PVE-Host (`/tmp/wxnderlist-installer-*.log`, enthält die Summary) wird
  mit `chmod 600` angelegt.
- Port `4000` nur im LAN erreichbar lassen; **niemals** unverschlüsseltes HTTP ins Internet öffnen.
- Vor Installation/Update ein Backup/Snapshot der bestehenden CTs/VMs bzw. der PVE-Konfiguration
  anlegen; `--uninstall` löscht den Container samt Daten.

## Tests & Live-Nachweis

- **Mock-Harness:** `bash harness/run.sh` → **263/263 PASS** (Installer-Argumente, `bash -c`-`$0`-
  Fallback, Storage-Parsing KiB/Bytes/inaktiv/Reserve, Arch-Filter amd64/arm64, VM-ID-Kollision,
  Template-Download, Docker-CE-Repo/Fallback, vfs-Fallback, BuildKit-Retry, Build-Fehler, Passwort-
  Patch/Build-Tag `-pw1`, Default-Admin + E-Mail/Passwort-Summary, PBKDF2-Hash in 0600-env,
  Migration bestehender Admin aus `admin-link.txt`, Build-Tag-Erhalt für Update-Skip, env-Datei
  0600, systemd-Units, Update inkl. DHCP-IP-Wechsel/Port-Erhalt/Build-Skip/Rollback, Status,
  Uninstall, ERR-Trap, `--debug`).
- **Lint:** `bash -n` + `shellcheck -S warning` für Installer, Inner-Script und Harness sauber.
- **UI-/PWA-Check:** `python3 harness/ui_check.py --base-url … --email … --password …` (oder
  `--signin-link …`) (Playwright: Sign-in per E-Mail+Passwort, Demo-Liste, Desktop 768–1920 px,
  Mobile 320–430 px, PWA-Bausteine, Screenshots).
- **Patch-Kompatibilität:** `git apply --check patches/wxnderlist-password-login.patch` sauber auf
  gepinntem `a02522b`, auf `c8be05a`, im Live-Build `2c1bc2e` und auf aktuellem `main` `a094b31`
  (Stand 2026-12-23).

**Live-Test auf ProxSmartHome (2026-12-22/23, PVE 9.1.1, Kernel 6.17.2-2-pve, 10.120.1.11):**

*Runde 1 – Installer v1.0.0 (Erstinstallation, Update, Reboot, UI/PWA):*
- **Veröffentlichter One-Liner** (Commit `989e351`; Raw-URL HTTP 200, SHA-256 identisch mit lokal):
  ```bash
  bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/WxnderlistServer/main/install/wxnderlist.sh)" --non-interactive --email admin@example.com
  ```
  → **Exit 0**; Erstbuild inkl. Elixir/Rust/Node ~17 min (4 vCPU / 4096 MB / 2048 MB Swap / 16 GB Disk)
- CT **100 `wxnderlist`** @ **`http://10.120.1.12:4000`**, Debian 13, Storage **`local`** (automatisch
  gewählt, weil `local-lvm` die 25-%-Reserve-Regel verletzte), unprivileged, `nesting=1,keyctl=1`,
  `onboot: 1`; `/opt/wxnderlist/wxnderlist.env` 0600 (`WX_HOST=10.120.1.12`, `WX_PORT=4000`)
- `GET /_health` = **200** `OK a02522b`; `GET /sign_in` = **200**; `GET /` = 302; Admin
  `admin@example.com` angelegt, Einmal-Sign-in-Link getestet
- **Reboot-Test:** `pct reboot 100` → Service wieder `active`, `/_health` 200, IP unverändert,
  `onboot: 1`; Docker-Volume, Admin und Daten erhalten
- **Update-Test** über denselben veröffentlichten One-Liner mit `--update`: holt Upstream `main`
  (neuer Commit `c8be05a`), baut die Images neu, schaltet `current`/`previous` mit Rollback-Schutz
  um, startet neu → `/_health` 200 `OK c8be05a`; `wxnderlist.env`-Hash vorher/nachher identisch,
  Admin und Daten erhalten; automatischer DB-Dump `before-update-…dump` in `/data/backups`;
  nur `current` + `previous` bleiben liegen
- **Status** über den veröffentlichten One-Liner mit `--status`: Service aktiv, Container
  `running / health=healthy`, Version `c8be05a`, WX_HOST/Port, `/_health` 200
- **Backup:** `pct exec 100 -- /opt/wxnderlist/backup.sh` → `/opt/wxnderlist/backups/wx-2026-12-23-073350`
  (Datenbank-Dump + Dateien); `wxnderlist-backup.timer` enabled (täglich 03:00, 14 Stück)
- **UI/PWA (Playwright, Live-Instanz vor und nach dem Update):** Sign-in + Demo-Liste „Welcome“
  mit To-dos; kein horizontales Scrollen bei Desktop 768/1024/1280/1440/1920 px und Mobile
  320/360/375/390/414/430 px (`scrollWidth == innerWidth`, 0 überlaufende sichtbare Elemente);
  keine Console-Errors, keine 4xx/5xx-Requests; sichtbare Text-Inputs auf Mobile ≥ 16 px;
  Manifest `/manifest.webmanifest` 200 (`name`, `short_name`, `start_url`, `display: standalone`,
  `theme_color`, `background_color`), Icons 192/512/maskable 512 + `apple-touch-icon` 180×180
  alle 200; **kein Service Worker** upstream (`sw.js` 404) → im LAN-HTTP nur Manifest/Icons/
  Web-Clip, voller Install-Prompt erst mit HTTPS
- Vorschaubilder `docs/preview.png` (1440×900) und `docs/preview-mobile.png` (390×844) stammen aus
  der echten Live-UI (Demo-Daten)

*Runde 2 – Installer v1.1.0 mit lokalem Passwort-Login-Patch `pw1` (2026-12-23):*
- **Update** von CT 100 (Upstream `main` `2c1bc2e`) über den Installer v1.1.0: Patch
  `wxnderlist-password-login.patch` sauber angewendet, Images `wxnderlist:2c1bc2e-pw1` +
  `wxnderlist-all-in-one:2c1bc2e-pw1` gebaut (~18 min, weil der Builder-Cache nach der
  Erstinstallation gepruned war), `current`/`previous` getauscht, `/_health` 200 `OK 2c1bc2e`,
  Daten und Admin erhalten; `current-version` = `2c1bc2e`; Image-Tag `2c1bc2e-pw1` bleibt für
  künftige Build-Skips erhalten.
- `wxnderlist.env` (0600) enthält jetzt `WX_ADMIN_EMAIL=admin@example.com` und
  `WX_ADMIN_PASSWORD_HASH=pbkdf2_sha256$210000$…`; `/opt/wxnderlist/admin-password.txt` 0600;
  die **Erfolgsmeldung** zeigt `E-Mail: admin@example.com`, das zufällige 20-Zeichen-**Passwort**
  und zusätzlich den Einmal-Sign-in-Link.
- **Login-Test (Playwright):** falsches Passwort → „That email and password don't match." (bleibt
  auf `/sign_in`); richtiges Passwort → `/app`; anschließender UI/PWA-Check per Passwort-Login
  komplett grün (Desktop 768–1920 px, Mobile 320–430 px, 0 Layout-Fehler, 0 Console-Errors,
  0 4xx/5xx, Manifest/Icons 200, `sw.js` 404).
- **Verifikation des Installers:** `GET /sign_in` 200 mit Passwortfeld, `systemctl is-active`
  aktiv, `/_health` 200; Installer-Log auf dem Host wird root-only (`chmod 600`) angelegt.
- **Veröffentlichter One-Liner** (Commit `1573b07`; Raw-URL HTTP 200, SHA-256
  `f91e652f…` identisch mit lokal): Update auf CT 100 mit vollem Commit `2c1bc2e3…` → Image-Tag
  `2c1bc2e-pw1` vorhanden, Build übersprungen, Patch erneut angewendet, Neustart, `/_health` 200
  `OK 2c1bc2e`, Summary zeigt erneut `E-Mail: admin@example.com` + dasselbe Passwort (Datei
  `admin-password.txt` bleibt erhalten), Passwort-Login im Browser weiter grün, Installer-Log
  `/tmp/wxnderlist-installer-*.log` mit `chmod 600`.

## Kredit

Server, Web-App, Apps, CLI und Docker-Images kommen von
[myobie/wxnderlist](https://github.com/myobie/wxnderlist) (MIT-Lizenz). Dieser Installer
verpackt den offiziellen All-in-One-Container bequem in einen Proxmox-LXC und ergänzt beim Build
den kleinen lokalen Passwort-Login-Patch (`patches/wxnderlist-password-login.patch`).
