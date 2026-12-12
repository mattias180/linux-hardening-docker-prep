# linux-hardening-docker-prep

Ett enda självständigt skript som gör två saker på en Ubuntu-server:

1. **Härdar Linux** — SSH, brandvägg, uppdateringar, sysctl, journald, fail2ban,
   swap, sudo-policy, onödiga tjänster (tre nivåer: `minimal`, `standard`, `hard`).
2. **Förbereder värden som Docker-värd** — Docker CE, compose-plugin,
   `daemon.json`, `/opt/docker/stacks` och en brandväggsbaslinje för
   publicerade containerportar.

Skriptet installerar **inga appar och inga stackar**. Det enda som startas som
container är **Portainer CE** (containerhanterare), och den kan stängas av med
`PORTAINER=nej`. BookStack, Vaultwarden och liknande hör inte hemma här — de
installeras i efterhand som egna stackar i `/opt/docker/stacks`.

## Krav

* Ubuntu 24.04 LTS (server) — skriptet är skrivet för Ubuntu, testat där
* Root/sudo
* Utgående internet (APT, Docker-repo, image-hämtning)
* 2 vCPU, 2 GB RAM, 15 GB ledigt disk (mer om du ska köra flera stackar)

## Snabbstart

```bash
sudo ./linux-hardening-docker-prep.sh                 # frågar allt först
sudo ./linux-hardening-docker-prep.sh --yes           # standardvärden, inga frågor
sudo ./linux-hardening-docker-prep.sh --dry-run       # visar planen, ändrar inget
sudo ./linux-hardening-docker-prep.sh --no-harden     # bara Docker-delen
sudo ./linux-hardening-docker-prep.sh --config docker-prep.conf --yes
```

Alla frågor ställs i början (Fas 0), sammanfattas, och inget ändras förrän du
svarar `ja`. Skriptet är idempotent — kör om hur många gånger som helst.
Härdningen rullar automatiskt tillbaka SSH-ändringen om den nya sessionen inte
bekräftas (interaktiv körning).

Flaggor: `-y/--yes`, `--config <fil>`, `--dry-run`, `--no-harden`,
`-V/--version`, `-h/--help`.

## Steg

| Steg | Vad som händer |
|------|----------------|
| 1 | Härdning av Ubuntu (inbäddad motor, nivå minimal/standard/hard) |
| 2 | Förkontroll: OS, resurser, brandvägg, befintlig Docker, ledig port |
| 3 | Docker CE + compose-plugin + `daemon.json` (loggrotation 10m×3, live-restore, ev. data-root) + docker-grupp |
| 4 | `/opt/docker/stacks`, sysctl för Docker, brandväggsbaslinje (`DOCKER-USER`), UFW-regel för Portainer |
| 5 | Portainer CE (pinnad version, `no-new-privileges`, read-only docker.sock) |
| 6 | Verifiering (10 kontroller) och överlämning |

Allt loggas till `/var/log/linux-hardening-docker-prep/` (0600, hemligheter
maskeras). Härdningens egen sammanfattning hamnar i `hardening.log`.

## Brandväggsbaslinjen (viktigast att förstå)

Docker kringgår UFW: en publicerad port (`-p 8080:80`) blir nåbar för **alla**
som kan routa till värden, oavsett `ufw`-regler. Skriptet lägger därför en
baslinje i kedjan `DOCKER-USER` via `/usr/local/sbin/docker-user-baseline.sh`
(aktiverad som `docker-user-baseline.service`):

| # | Regel |
|---|-------|
| 1 | loopback släpps |
| 2 | etablerade sessioner (`RELATED,ESTABLISHED`) släpps |
| 3 | trafik som **värden själv** startar (`addrtype --src-type LOCAL`) släpps |
| 4 | varje nät i `ADMIN_NETS` släpps |
| 5 | container-utgående (via standardrutans interface) släpps |
| 6 | allt annat loggas (max 6/min) och **släpps inte** |

Konsekvens: en publicerad containerport nås bara från `ADMIN_NETS` och från
värden själv. Ska fler nät in — lägg till dem i `ADMIN_NETS` och kör om
skriptet, eller redigera `docker-user-baseline.sh` och kör
`systemctl restart docker-user-baseline`. Stäng av helt med `DOCKER_FW=nej`.

Verifierat i test (se `docs/verifiering.md`): med `ADMIN_NETS` som bara
innehöll loopback gick anrop utifrån inte fram (curl `000`, DROP-räknaren ökade
från 0 till 6 paket), med rätt `ADMIN_NETS` svarade Portainer `307` — och
container-utgående mot internet fungerade hela tiden.

## Filer

```
linux-hardening-docker-prep.sh   hela skriptet (härdningsmotorn är inbäddad)
docker-prep.conf.example         svarsfil för --config
docs/verifiering.md              mätvärden från verifieringskörningen
CHANGELOG.md                     versionshistorik
```

## Efter installationen

* Portainer: `https://<värd>:9443` från `ADMIN_NETS` — skapa admin-konto vid
  första besöket (Portainer låser möjligheten efter 5 minuter; starta då om
  containern med `cd /opt/docker/portainer && docker compose restart`).
* Nya stackar: `/opt/docker/stacks/<namn>/compose.yaml`, kör med
  `docker compose up -d` i katalogen.
* Logg: `tail -f /var/log/linux-hardening-docker-prep/latest.log`
* Diskanvändning: `docker system df` (`docker system prune` vid behov)

## Mallar för servrar, switchar och brandväggar

Det här skriptet rör inte BookStack. Dokumentations- och lösenordsdelen finns i
det tidigare projektet `docs-vault` (BookStack + Vaultwarden), som är orört.

## Versionshistorik

| Version | Datum | Ändringar |
|---------|-------|-----------|
| 1.0.1 | 2026-12-12 | Inga funktionsändringar: testmiljöns interna adresser neutraliserade i dokumentationen, exempelanvändare i svarsfilen. Repot offentligt. |
| 1.0.0 | 2026-12-12 | Första versionen: härdning (minimal/standard/hard) + Docker-värdsförberedelse i ett enda skript. Härdningsmotorn är inbäddad (tidigare `scripts/ubuntu-lockdown.sh`). Inga appar installeras; Portainer CE är valfri. Nytt: `DOCKER-USER`-baslinje för publicerade portar, sysctl-drop-in för Docker, verifiering med 10 kontroller. |
