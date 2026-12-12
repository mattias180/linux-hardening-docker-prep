# Verifiering av 1.0.0

Körd 2026-12-12 på en tillfällig Ubuntu 24.04 LTS-container (LXC, unprivileged,
`nesting=1,keyctl=1`) på pve3, `192.168.31.172`. Containern skapades enbart för
testet och förstördes efteråt.

Kommando:

```bash
bash /root/lhp.sh --config /root/test.conf --yes
# test.conf: PROFILE/HARDEN_LEVEL=standard, ADMIN_NETS=192.168.31.0/24,127.0.0.1/32,
#            PORTAINER=ja, PORTAINER_PORT=9443, DOCKER_FW=ja, ADMIN_USER=root
```

## Steg 6 — kontrolltabell (första körningen, efter brandväggsfixen)

| Kontroll | Värde |
|----------|-------|
| Docker-daemon svarar | 29.10.2 |
| compose-plugin | 5.8.1 |
| loggdrivrutin | `json-file`, max-size 10m |
| datalagring | `/var/lib/docker` |
| `net.ipv4.ip_forward` | 1 |
| brandvägg (ufw) | active |
| `DOCKER-USER`-regler | 8 |
| `DOCKER-USER` avslutas med DROP | ja |
| baslinjen aktiverad vid start | enabled |
| Portainer svarar (HTTPS) | 200 (307 mot `/`) |
| containrar som kör | 1 (`portainer/portainer-ce:2.45.4`) |

Resultat: `VÄRDEN ÄR REDO SOM DOCKER-VÄRD`.

## Brandväggsbaslinjen — A/B-test

| Test | `ADMIN_NETS` | curl från 192.168.31.28 mot `https://192.168.31.172:9443/` | DROP-räknare |
|------|--------------|-------------------------------------------------------------|--------------|
| Tillåtet | `192.168.31.0/24,127.0.0.1/32` | `307` | 0 |
| Stängt | `127.0.0.1/32` | `000` (timeout) | 0 → 6 paket / 360 byte |
| Återställt | `192.168.31.0/24,127.0.0.1/32` | `307` | – |

Alltså: blockeringen kommer från `DOCKER-USER`-kedjan, inte från ufw.

Container-utgående kontrollerades medan baslinjen var aktiv:

```bash
docker run --rm alpine:latest sh -c 'wget -q -O- http://example.com | head -c 60'
# -> <!doctype html><html lang=en><head><meta charset=utf-8>...
```

## Idempotens

Skriptet kördes två gånger i samma container (efter brandväggsfixen). Andra
körningen gick igenom alla sex steg utan fel: härdning, Docker (befintlig
installation behölls), `daemon.json` (befintlig behölls), kataloger,
`DOCKER-USER` (8 regler igen), Portainer (redan igång) och verifieringen.

## Härdning — stickprov

| Kontroll | Värde |
|----------|-------|
| fail2ban | active |
| unattended-upgrades | active |
| journald (`JOURNALD_MAX=200M`) | `/etc/systemd/journald.conf.d/99-size.conf`: `SystemMaxUse=200M` |
| sshd | `Port 22`, `PermitRootLogin prohibit-password`, `PasswordAuthentication yes` |
| banner (`/etc/issue.net`) | `Endast behörig personal. All aktivitet loggas.` |
| ufw | `22/tcp` från `ADMIN_NETS`, `9443/tcp` från `ADMIN_NETS` (portainer) |
| swap | hoppas över i container (korrekt — `systemd-detect-virt --container`) |
| loggar | `/var/log/linux-hardening-docker-prep/{hardening.log,install-*.log}` (0600) |

## Torrkörning (`--dry-run`)

Körd i en andra, tom Ubuntu 24.04-container (191) före och efter:

| Mått | Före | Efter |
|------|------|-------|
| installerade paket (`dpkg -l \| wc -l`) | 345 | 345 |
| `/etc/docker` | finns inte | finns inte |
| `/opt/docker` | finns inte | finns inte |
| `ufw status` | inactive | inactive |
| `/etc/sysctl.d/*docker*` | 0 filer | 0 filer |
| `/usr/local/sbin/docker-user-baseline.sh` | finns inte | finns inte |
| sshd-backup i `/root` | – | ingen |

Enda spåret: loggkatalogen `/var/log/linux-hardening-docker-prep` skapas
(avsiktligt — loggen måste kunna skrivas).

## Vad som INTE testades

* Fysisk server / VM (swap, `sysctl`-härdning, automatisk omstart) — bara
  container. Skriptet hoppar medvetet över swap och sysctl i container.
* Nivåerna `minimal` och `hard`.
* Portainers admin-konto skapades inte (skulle kräva webbläsarbesök inom 5 min).
