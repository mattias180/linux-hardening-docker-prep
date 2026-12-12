# Changelog

Alla viktiga ändringar i det här projektet dokumenteras här.
Format: [Keep a Changelog](https://keepachangelog.com/sv/1.1.0/), semantisk
versionshantering.

## [1.0.1] – 2026-12-12

Inga funktionsändringar i skriptet. Repot publicerades som offentligt och
dokumentationen städades från testmiljöns interna adresser.

### Ändrat
* `docs/verifiering.md` använder nu dokumentationsadresser (`192.0.2.0/24`) i
  stället för det interna testnätet, och Proxmox-noden nämns utan värdnamn.
* `docker-prep.conf.example`: exempelanvändare i stället för en verklig.
* `SCRIPT_VERSION` 1.0.1.

## [1.0.0] – 2026-12-12

Första versionen. Projektet ersätter det tidigare `docs-vault`-paketet
(`1-docker-host.sh` + `2-docs-vault.sh`) med ett enda skript som bara härdar
Linux och förbereder värden som Docker-värd — inga appar, inga stackar.

### Tillagt
* Ett självständigt skript, `linux-hardening-docker-prep.sh`, med härdnings­motorn
  inbäddad (tidigare `scripts/ubuntu-lockdown.sh`): inget "kopiera hela paketet".
* `DOCKER-USER`-baslinje som stänger publicerade containerportar för allt utom
  `ADMIN_NETS`, värden själv och container-utgående, med loggning av droppad
  trafik. Installeras som `/usr/local/sbin/docker-user-baseline.sh` och
  `docker-user-baseline.service`.
* `sysctl.d`-drop-in för det Docker behöver (`ip_forward`, `bridge-nf-call`).
* Verifiering med 10 kontroller, inklusive `DOCKER-USER`-räknare och
  Portainer-svar.
* `docker-prep.conf.example` för helt frågefri körning.

### Ändrat
* Portainer CE är enda containern och kan stängas av (`PORTAINER=nej`);
  Dockge är borttaget.
* Loggarna flyttade till `/var/log/linux-hardening-docker-prep/` (även
  härdningens sammanfattning).
* fail2ban-jailen heter `docker-prep.local`.

### Borttaget
* BookStack, Vaultwarden, nginx, certifikat, backup, larm, BookStack-mallar,
  containerhanteraren Dockge och alla stackinstallationer.
