#!/usr/bin/env bash
# ============================================================================
#  linux-hardening-docker-prep.sh — Linux-härdning + förberedd Docker-värd
#
#  Ett enda självständigt skript. Det gör två saker och inget mer:
#
#     1 Härdar Ubuntu (SSH, brandvägg, uppdateringar, sysctl, fail2ban m.m.)
#     2 Förbereder värden som Docker-värd (Docker CE, compose, daemon.json,
#       stackkatalog, brandväggsbaslinje för publicerade portar)
#
#  Skriptet installerar INGA appar och inga stackar. Enda containern är
#  Portainer CE som förval (stäng av med PORTAINER=nej) — den är en
#  containerhanterare, inte en app, och kan hoppas över helt.
#
#  Snabbstart:      sudo ./linux-hardening-docker-prep.sh
#  Icke-interaktiv: sudo ./linux-hardening-docker-prep.sh --yes
#  Med svarsfil:    sudo ./linux-hardening-docker-prep.sh --config docker-prep.conf --yes
#  Torrkörning:     sudo ./linux-hardening-docker-prep.sh --dry-run
#  Hoppa härdning:  sudo ./linux-hardening-docker-prep.sh --no-harden
#
#  Skriptet är idempotent: kör om hur många gånger som helst. Härdningen rullar
#  automatiskt tillbaka SSH-ändringen om du inte bekräftar den nya sessionen.
# ============================================================================
set -Eeuo pipefail

SCRIPT_VERSION="1.0.0"
SCRIPT_NAME="linux-hardening-docker-prep"
ASSUME_YES=0
DRY_RUN=0
SKIP_HARDEN=0
CONF_FILE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes)        ASSUME_YES=1; shift ;;
    --config)        CONF_FILE="${2:-}"; shift 2 ;;
    --config=*)      CONF_FILE="${1#*=}"; shift ;;
    --dry-run)       DRY_RUN=1; shift ;;
    --no-harden)     SKIP_HARDEN=1; shift ;;
    -V|--version)    echo "$SCRIPT_NAME $SCRIPT_VERSION"; exit 0 ;;
    -h|--help)       awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "Okänd flagga: $1 (använd --help)" >&2; exit 2 ;;
  esac
done

if [[ -t 1 ]]; then B=$'\e[1m'; D=$'\e[2m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; C=$'\e[36m'; N=$'\e[0m'
else B=""; D=""; G=""; Y=""; R=""; C=""; N=""; fi
step() { echo; echo "${B}${C}[$1/${TOTAL_STEPS}]${N} ${B}$2${N}"; }
info() { echo "    $*"; }
ok()   { echo "    ${G}OK${N} $*"; }
warn() { echo "    ${Y}OBS${N} $*"; }
note() { echo "    ${D}$*${N}"; }
die()  { trap - ERR
  if [[ -n "${__DIED:-}" ]]; then exit 1; fi; __DIED=1
  echo "${R}FEL:${N} $*" >&2
  if [[ -n "${LOG_FILE:-}" ]]; then echo "    Loggfil: $LOG_FILE" >&2; fi
  exit 1; }
TOTAL_STEPS=6
trap 'die "avbrutet på rad $LINENO — kommandot ovan misslyckades. Kör om skriptet efter åtgärd: det är idempotent."' ERR

# --- loggning ---------------------------------------------------------------
LOG_DIR="${LOG_DIR:-/var/log/linux-hardening-docker-prep}"
if ! mkdir -p "$LOG_DIR" 2>/dev/null; then
  LOG_DIR="${TMPDIR:-/tmp}/lhp-log"; mkdir -p "$LOG_DIR" 2>/dev/null || LOG_DIR=/tmp
fi
LOG_FILE="$LOG_DIR/install-$(date +%Y%m%d-%H%M%S).log"
: >> "$LOG_FILE"; chmod 600 "$LOG_FILE" 2>/dev/null || true
ln -sfn "$(basename "$LOG_FILE")" "$LOG_DIR/latest.log" 2>/dev/null || true
exec > >(tee -a "$LOG_FILE") 2>&1
if [[ "${DEBUG_LOG:-0}" == "1" ]]; then export PS4='+ rad ${LINENO}: '; set -x; fi

redact_log() {
  local rc=$?
  trap - ERR EXIT
  if [[ -f "$LOG_FILE" ]]; then
    if command -v python3 >/dev/null 2>&1; then
      python3 - "$LOG_FILE" <<'PY' || true
import re, sys
log = sys.argv[1]
t = open(log, encoding="utf-8", errors="replace").read()
t = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", t)
t = re.sub(r"(?i)((?:password|passwd|pass|token|secret|api[_-]?key)[A-Z0-9_]*=)([^\s\"']+)",
           r"\1***MASKERAD***", t)
open(log, "w", encoding="utf-8").write(t)
PY
    else
      sed -i -E 's/\x1b\[[0-9;]*[A-Za-z]//g' "$LOG_FILE"
    fi
  fi
  exit $rc
}
trap redact_log EXIT

{
  echo "======================================================================"
  echo " $SCRIPT_NAME $SCRIPT_VERSION   loggstart: $(date -Is)"
  echo "======================================================================"
  echo "värd:        $(hostname -f 2>/dev/null || hostname)"
  echo "OS:          $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-okänt}") / kernel $(uname -r)"
  echo "hårdvara:    $(uname -m), $(nproc) vCPU, $(free -h | awk '/^Mem:/{print $2}') RAM, $(df -h / | awk 'NR==2{print $2" disk ("$5" använt)"}')"
  echo "kommando:    $0 $*"
  echo "läge:        ASSUME_YES=$ASSUME_YES  DRY_RUN=$DRY_RUN  config=${CONF_FILE:-ingen}  DEBUG_LOG=${DEBUG_LOG:-0}"
  echo "docker:      $(docker --version 2>/dev/null || echo 'ej installerat')"
  echo "----------------------------------------------------------------------"
} | sed 's/^/  /'

[[ $EUID -eq 0 ]] || die "kör som root: sudo $0"
command -v apt-get >/dev/null 2>&1 || die "detta skript kräver Ubuntu/Debian (apt-get saknas)"

# --- frågehjälp -------------------------------------------------------------
ask() {  # ask <variabelnamn> <fråga> <standard>
  local __var="$1" __q="$2" __def="$3" __ans=""
  if [[ -n "${!__var:-}" ]]; then return 0; fi
  if [[ $ASSUME_YES -eq 1 ]]; then printf -v "$__var" '%s' "$__def"; return 0; fi
  printf '    %s %s[%s]%s: ' "$__q" "$D" "$__def" "$N"
  read -r __ans || true
  [[ -z "$__ans" ]] && __ans="$__def"
  printf -v "$__var" '%s' "$__ans"
}
ask_yesno() {  # ask_yesno <variabel> <fråga> <ja|nej>
  local __var="$1" __q="$2" __def="$3" __ans=""
  if [[ -n "${!__var:-}" ]]; then return 0; fi
  if [[ $ASSUME_YES -eq 1 ]]; then printf -v "$__var" '%s' "$__def"; return 0; fi
  while true; do
    printf '    %s %s(j/n)%s [%s]: ' "$__q" "$D" "$N" "$__def"
    read -r __ans || true
    [[ -z "$__ans" ]] && __ans="$__def"
    case "$__ans" in
      ja|j|y|yes|JA|J) printf -v "$__var" '%s' "ja"; return 0 ;;
      nej|n|no|NEJ|N)  printf -v "$__var" '%s' "nej"; return 0 ;;
      *) echo "      svara ja eller nej" ;;
    esac
  done
}

# --- konfigurationsfil (miljövariabler vinner över filen) -------------------
if [[ -n "$CONF_FILE" ]]; then
  [[ -r "$CONF_FILE" ]] || die "kan inte läsa $CONF_FILE"
  # shellcheck disable=SC1090
  . "$CONF_FILE"
  ok "läste $CONF_FILE"
fi

# ============================================================================
#  FAS 0 — alla frågor först
# ============================================================================
echo
echo "${B}Svar och värden${N} ${D}(Enter = standardvärde, allt kan ändras senare)${N}"

echo
echo "  ${B}0.1 Profil${N}"
info "standard = normal server i eget nät; hard = strikt (kräver SSH-nyckel); minimal = bara grunden"
ask PROFILE "Profil (standard/hard/minimal)" "standard"
case "$PROFILE" in standard|hard|minimal) ;; *) die "profilen måste vara standard, hard eller minimal" ;; esac
HARDEN_LEVEL="${HARDEN_LEVEL:-$PROFILE}"
case "$HARDEN_LEVEL" in minimal|standard|hard) ;; *) die "härdningsnivån måste vara minimal, standard eller hard" ;; esac

echo
echo "  ${B}0.2 Server och nät${N}"
ask HOSTNAME_NEW "Serverns hostname (kortnamn)" "$(hostname -s)"
ask TZ_NAME "Tidszon" "Europe/Stockholm"
ask LOCALE_NAME "Språk/locale" "sv_SE.UTF-8"
ask ADMIN_USER "Administrativ användare (SSH)" "${SUDO_USER:-root}"
ask SSH_PORT "SSH-port" "22"
ask ADMIN_NETS "Nät som får administrera (CIDR, flera med komma)" "192.168.0.0/24"

echo
echo "  ${B}0.3 Härdning${N}"
ask_yesno SSH_PASSWORD_AUTH "Tillåt lösenordsinloggning över SSH" "ja"
ask_yesno FAIL2BAN "Installera fail2ban" "ja"
ask_yesno AUTO_UPDATES "Automatiska säkerhetsuppdateringar" "ja"
ask SWAP_SIZE "Swapfilens storlek" "$( [[ $(free -g | awk '/^Mem:/{print $2}') -ge 16 ]] && echo 4G || echo 2G )"
ask REBOOT_TIME "Tid för automatisk omstart (HH:MM)" "03:30"
ask JOURNALD_MAX "Tak för systemloggen" "500M"

echo
echo "  ${B}0.4 Docker${N}"
ask DOCKER_DATA_ROOT "Docker-datalagring (root)" "/var/lib/docker"
ask_yesno PORTAINER "Installera Portainer CE (containerhanterare)" "ja"
ask PORTAINER_PORT "Port för Portainer (HTTPS)" "9443"
[[ "$PORTAINER_PORT" =~ ^[0-9]+$ ]] && (( PORTAINER_PORT > 0 && PORTAINER_PORT < 65536 )) \
  || die "ogiltig port: $PORTAINER_PORT"
ask PORTAINER_VERSION "Portainer-version (pinnad image)" "2.45.4"
ask_yesno PORTAINER_ADMIN_ONLY "Begränsa Portainer-porten till ADMIN_NETS" "ja"
ask_yesno DOCKER_FW "Brandväggsbaslinje för publicerade containerportar (DOCKER-USER)" "ja"

echo
echo "  ${B}0.5 Sammanfattning${N}"
cat <<EOF

    ${B}Server${N}
      hostname ............ $HOSTNAME_NEW        tidszon ..... $TZ_NAME
      admin-användare ..... $ADMIN_USER          SSH-port ..... $SSH_PORT
      administrativa nät .. $ADMIN_NETS

    ${B}Härdning${N} ${D}($HARDEN_LEVEL)${N}
      lösenords-SSH ....... $SSH_PASSWORD_AUTH             fail2ban ..... $FAIL2BAN
      auto-uppdatering .... $AUTO_UPDATES                  swap ......... $SWAP_SIZE
      omstart ............. $REBOOT_TIME                   journald-tak . $JOURNALD_MAX

    ${B}Docker${N}
      datalagring ......... $DOCKER_DATA_ROOT
      portainer ........... $PORTAINER $([[ "$PORTAINER" == "ja" ]] && echo "(port $PORTAINER_PORT, endast admin-nät: $PORTAINER_ADMIN_ONLY)")
      brandväggsbaslinje .. $DOCKER_FW

    ${B}Detta skript installerar inga appar och inga stackar${N} — bara härdning
    och en förberedd Docker-värd. ${D}Enda containern är Portainer (om vald).${N}

EOF
if [[ $DRY_RUN -eq 1 ]]; then
  warn "torrkörning: inga ändringar kommer att göras"
fi
if [[ $ASSUME_YES -ne 1 ]]; then
  printf '    Fortsätt? (ja/nej) [nej]: '; read -r GO || true
  [[ "$GO" == "ja" || "$GO" == "j" ]] || { echo "    Avbrutet — inget ändrat."; exit 0; }
fi

# ============================================================================
#  Härdningsmotorn — inbäddad, skrivs till en tempfil vid körning
#  (samma beprövade motor som tidigare låg i scripts/ubuntu-lockdown.sh)
# ============================================================================
write_lockdown_engine() {
  LOCKDOWN_FILE="$(mktemp "${TMPDIR:-/tmp}/lhp-lockdown-XXXXXX.sh")"
  trap 'rm -f "${LOCKDOWN_FILE:-}"' EXIT
  cat > "$LOCKDOWN_FILE" <<'LOCKDOWN_ENGINE_EOF'
#!/usr/bin/env bash
# ============================================================================
#  Härdningsmotor (inbäddad i linux-hardening-docker-prep.sh)
#  Härdning av Ubuntu 24.04 LTS (fristående server)
#
#     Anropas av linux-hardening-docker-prep.sh med --level <nivå> [--dry-run]
#
#  Nivåer:
#    minimal   uppdateringar, UFW (SSH), SSH-basvarsel, banner
#    standard  + unattended-upgrades, fail2ban, sysctl, journald, swap,
#                sudo-policy, coredumps av, onödiga tjänster av
#    hard      + SSH endast med nyckel (om nyckel finns), AllowUsers,
#                striktare fail2ban, automatisk omstart vid kärnuppdatering
#
#  Skriptet är idempotent, tar backup av sshd-config och rullar automatiskt
#  tillbaka SSH-ändringen om porten slutar lyssna eller om du inte bekräftar
#  den nya sessionen inom SSH_CONFIRM_TIMEOUT sekunder (interaktiv körning).
# ============================================================================
set -euo pipefail

LEVEL="${HARDEN_LEVEL:-standard}"
DRY_RUN="${DRY_RUN:-0}"
HOSTNAME_NEW="${HOSTNAME_NEW:-}"
TZ_NAME="${TZ_NAME:-Europe/Stockholm}"
LOCALE_NAME="${LOCALE_NAME:-sv_SE.UTF-8}"
ADMIN_USER="${ADMIN_USER:-}"
ADMIN_NETS="${ADMIN_NETS:-}"
SSH_PORT="${SSH_PORT:-22}"
SSH_PASSWORD_AUTH="${SSH_PASSWORD_AUTH:-ja}"
SWAP_SIZE="${SWAP_SIZE:-2G}"
SWAP_ENABLE="${SWAP_ENABLE:-ja}"
REBOOT_TIME="${REBOOT_TIME:-03:30}"
JOURNALD_MAX="${JOURNALD_MAX:-500M}"
SSH_CONFIRM_TIMEOUT="${SSH_CONFIRM_TIMEOUT:-60}"
# lxc / docker / kvm m.m. — styr vad som är meningsfullt att göra (swap, sysctl)
CONTAINER_ENV="$(systemd-detect-virt --container 2>/dev/null || true)"
[[ "$CONTAINER_ENV" == "none" ]] && CONTAINER_ENV=""
SYSCTL_HARDEN="${SYSCTL_HARDEN:-ja}"
SUDO_POLICY="${SUDO_POLICY:-ja}"
FAIL2BAN="${FAIL2BAN:-ja}"
AUTO_UPDATES="${AUTO_UPDATES:-ja}"
DISABLE_SERVICES="${DISABLE_SERVICES:-ja}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --level) LEVEL="${2:-}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) sed -n '2,18p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "Okänd flagga: $1"; exit 2 ;;
  esac
done
case "$LEVEL" in minimal|standard|hard) ;; *) echo "FEL: nivån måste vara minimal, standard eller hard"; exit 2 ;; esac

# --- hjälpare ---------------------------------------------------------------
say()  { printf '\n\033[1m[%s]\033[0m %s\n' "$1" "$2"; }
ok()   { printf '    \033[32mOK\033[0m   %s\n' "$*"; }
warn() { printf '    \033[33mVARN\033[0m %s\n' "$*"; }
info() { printf '         %s\n' "$*"; }
die()  { printf '\n\033[31mFEL:\033[0m %s\n' "$*" >&2; exit 1; }

run() {
  if [[ "$DRY_RUN" == "1" ]]; then printf '    [dry-run] %s\n' "$*"; return 0; fi
  "$@"
}
# write_root <fil> [mode]   — innehåll på stdin
write_root() {
  local f="$1" mode="${2:-644}"
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '    [dry-run] skriver %s (%s):\n' "$f" "$mode"
    sed 's/^/             | /'
    return 0
  fi
  install -m "$mode" /dev/stdin "$f"
}
pkg_install() {
  local missing=() p
  for p in "$@"; do dpkg -s "$p" &>/dev/null || missing+=("$p"); done
  if [[ ${#missing[@]} -eq 0 ]]; then ok "redan installerade: $*"; return 0; fi
  info "installerar: ${missing[*]}"
  run apt-get -y -o Dpkg::Options::=--force-confold install "${missing[@]}" >/dev/null || warn "installationen rapporterade fel"
  ok "klart"
}
svc() {
  local action="$1" name="$2"
  systemctl list-unit-files "${name}.service" &>/dev/null || return 0
  case "$action" in
    enable)  run systemctl enable --now "$name" >/dev/null 2>&1 || warn "kunde inte starta $name" ;;
    disable) run systemctl disable --now "$name" >/dev/null 2>&1 || true ;;
    restart) run systemctl restart "$name" >/dev/null 2>&1 || warn "kunde inte starta om $name" ;;
  esac
}

# --- förutsättningar --------------------------------------------------------
[[ $EUID -eq 0 ]] || die "kör som root (sudo)"
[[ -r /etc/os-release ]] || die "/etc/os-release saknas"
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || warn "detta är inte Ubuntu (ID=${ID:-okänt}) — fortsätter försiktigt"

if [[ -z "$ADMIN_USER" ]]; then
  ADMIN_USER="${SUDO_USER:-}"
  if [[ -z "$ADMIN_USER" || "$ADMIN_USER" == "root" ]]; then
    ADMIN_USER="$(awk -F: '$3>=1000 && $3<65534 {print $1; exit}' /etc/passwd)"
  fi
fi
[[ -n "$ADMIN_USER" ]] || die "hittar ingen administrativ användare — sätt ADMIN_USER"
id "$ADMIN_USER" &>/dev/null || die "användaren $ADMIN_USER finns inte"

SSH_CLIENT_IP=""
if [[ -n "${SSH_CONNECTION:-}" ]]; then SSH_CLIENT_IP="${SSH_CONNECTION%% *}"; fi
SSH_EFFECTIVE_PORT="$(sshd -T 2>/dev/null | awk '/^port /{print $2}' | head -1 || true)"
SSH_PORT="${SSH_EFFECTIVE_PORT:-$SSH_PORT}"

say "0/9" "Förutsättningar"
info "härdningsnivå:        $LEVEL"
info "administrativ användare: $ADMIN_USER"
info "SSH-port:             $SSH_PORT   (inkommande klient: ${SSH_CLIENT_IP:-ingen SSH-session})"
info "tidszon/locale:       $TZ_NAME / $LOCALE_NAME"
info "administrationsnät:   ${ADMIN_NETS:-ej angivet}"
if [[ "$DRY_RUN" == "1" ]]; then warn "DRY-RUN: inga ändringar görs, bara planen skrivs ut"; fi
info "vi börjar med paketuppdatering — det kan ta några minuter"
export DEBIAN_FRONTEND=noninteractive

# --- 1. paketbas ------------------------------------------------------------
say "1/9" "Paketbas och uppdateringar"
run apt-get -y update >/dev/null
ok "paketlistor uppdaterade"
if [[ "$LEVEL" == "minimal" ]]; then
  pkg_install ufw
else
  pkg_install ufw fail2ban unattended-upgrades needrestart apt-listchanges argon2
fi
run apt-get -y -o Dpkg::Options::=--force-confold dist-upgrade >/dev/null || warn "dist-upgrade rapporterade fel (fortsätter)"
ok "systemet uppdaterat"

# --- 2. identitet -----------------------------------------------------------
say "2/9" "Identitet: hostname, tidszon, locale, tidssynk"
if [[ -n "$HOSTNAME_NEW" && "$HOSTNAME_NEW" != "$(hostname)" ]]; then
  run hostnamectl set-hostname "$HOSTNAME_NEW"
  if [[ "$DRY_RUN" != "1" ]] && ! grep -q "127.0.1.1[[:space:]]*$HOSTNAME_NEW" /etc/hosts; then
    echo "127.0.1.1 $HOSTNAME_NEW" >> /etc/hosts
  fi
  ok "hostname satt till $HOSTNAME_NEW"
else
  ok "hostname lämnas: $(hostname)"
fi
run timedatectl set-timezone "$TZ_NAME"
ok "tidszon $TZ_NAME"
svc enable systemd-timesyncd
ok "tidssynk aktiverad"

if [[ "$LOCALE_NAME" != "none" ]]; then
  if ! locale -a 2>/dev/null | grep -qi "^${LOCALE_NAME%%.*}"; then
    pkg_install locales
    if [[ "$DRY_RUN" != "1" ]]; then
      grep -q "^${LOCALE_NAME}" /etc/locale.gen 2>/dev/null || echo "$LOCALE_NAME UTF-8" >> /etc/locale.gen
      locale-gen >/dev/null 2>&1 || warn "locale-gen misslyckades"
    fi
  fi
  echo "LANG=$LOCALE_NAME" | write_root /etc/default/locale 644
  ok "locale $LOCALE_NAME"
fi

# --- 3. sysctl --------------------------------------------------------------
say "3/9" "Kärnskydd (sysctl)"
if [[ "$SYSCTL_HARDEN" == "ja" && "$LEVEL" != "minimal" ]]; then
  write_root /etc/sysctl.d/99-hardening.conf 644 <<'EOF'
# docker-prep: bashärdning. ip_forward lämnas orört — Docker behöver det.
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2
kernel.sysrq = 0
kernel.yama.ptrace_scope = 1
fs.suid_dumpable = 0
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
EOF
  if [[ "$DRY_RUN" != "1" ]]; then
    sysctl --system >/dev/null 2>&1 || warn "sysctl kunde inte appliceras fullt ut (delade värden kan vara låsta i containrar)"
  fi
  ok "sysctl-härdning skriven"
else
  ok "hoppar över (nivå minimal eller avstängt)"
fi

# --- 4. UFW -----------------------------------------------------------------
say "4/9" "Brandvägg (UFW)"
IFS=',' read -ra ALLOW_NETS <<< "${ADMIN_NETS:-}"
run ufw --force reset >/dev/null 2>&1 || true
run ufw default deny incoming >/dev/null
run ufw default allow outgoing >/dev/null
ok "standard: neka in, tillåt ut"

if [[ -n "$SSH_CLIENT_IP" ]]; then
  if ! run ufw allow from "$SSH_CLIENT_IP" to any port "$SSH_PORT" proto tcp >/dev/null 2>&1; then
    run ufw allow "${SSH_PORT}/tcp" >/dev/null
    warn "kunde inte begränsa SSH till $SSH_CLIENT_IP — öppnade porten bredare"
  fi
  ok "SSH ($SSH_PORT/tcp) tillåten från din klient $SSH_CLIENT_IP"
fi
for n in "${ALLOW_NETS[@]}"; do
  if [[ -z "$n" ]]; then continue; fi
  run ufw allow from "$n" to any port "$SSH_PORT" proto tcp >/dev/null 2>&1 || true
done
[[ -n "$SSH_CLIENT_IP" || -n "$ADMIN_NETS" ]] || { run ufw allow "${SSH_PORT}/tcp" >/dev/null; warn "ingen klient-IP känd — SSH öppet för alla, begränsa manuellt"; }
ok "SSH ($SSH_PORT/tcp) tillåten från ${ADMIN_NETS:-klient-IP}"

run ufw --force enable >/dev/null
run ufw logging low >/dev/null 2>&1 || true
ok "UFW aktiv (webbportarna öppnas i ett senare steg när apparna är uppe)"

# --- 5. SSH -----------------------------------------------------------------
say "5/9" "SSH-härdning"
SSHD_CONF="/etc/ssh/sshd_config.d/99-hardening.conf"
BACKUP_CONF="/root/sshd_config-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
if [[ "$DRY_RUN" != "1" ]]; then
  tar czf "$BACKUP_CONF" /etc/ssh/sshd_config /etc/ssh/sshd_config.d 2>/dev/null || true
  if [[ -f "$BACKUP_CONF" ]]; then chmod 600 "$BACKUP_CONF"; fi
  info "backup av sshd-config: $BACKUP_CONF"
fi

HAS_KEY="nej"
if [[ -s "/home/$ADMIN_USER/.ssh/authorized_keys" || "$ADMIN_USER" == "root" && -s /root/.ssh/authorized_keys ]]; then
  HAS_KEY="ja"
fi
WANT_PASS="$SSH_PASSWORD_AUTH"
if [[ "$HAS_KEY" != "ja" ]]; then
  warn "ingen SSH-nyckel för $ADMIN_USER — lösenordsinloggning behålls (annars utelåsning)"
  WANT_PASS="ja"
elif [[ "$LEVEL" != "hard" ]]; then
  WANT_PASS="ja"
fi
if [[ "$WANT_PASS" == "nej" ]]; then
  PASS_LINE="PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes"
else
  PASS_LINE="PasswordAuthentication yes
KbdInteractiveAuthentication no
PubkeyAuthentication yes"
fi

ROOT_LOGIN="no"
if [[ "$ADMIN_USER" == "root" ]]; then ROOT_LOGIN="prohibit-password"; warn "du är inloggad som root — root-inloggning lämnas som prohibit-password"; fi

write_root "$SSHD_CONF" 600 <<EOF
# Skapad av linux-hardening-docker-prep (nivå $LEVEL)
Port $SSH_PORT
PermitRootLogin $ROOT_LOGIN
$PASS_LINE
MaxAuthTries 3
MaxSessions 4
LoginGraceTime 20
PermitEmptyPasswords no
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding local
ClientAliveInterval 300
ClientAliveCountMax 2
UseDNS no
Banner /etc/issue.net
LogLevel VERBOSE
EOF

if [[ "$LEVEL" == "hard" ]]; then
  echo "AllowUsers $ADMIN_USER" | write_root /etc/ssh/sshd_config.d/98-allowusers.conf 600
  ok "endast $ADMIN_USER får logga in via SSH"
fi

if [[ "$DRY_RUN" != "1" ]]; then
  # /run/sshd saknas i minimala images och containrar där ssh startas via socket
  mkdir -p /run/sshd 2>/dev/null || true
  if ! sshd -t 2>/tmp/sshd-test.err; then
    warn "sshd -t underkände konfigurationen:"
    sed 's/^/         /' /tmp/sshd-test.err
    rm -f "$SSHD_CONF" /etc/ssh/sshd_config.d/98-allowusers.conf
    die "SSH-konfigurationen togs bort — ingenting är ändrat, inget är låst"
  fi
  ok "sshd -t: konfigurationen är giltig"
fi

apply_sshd() {
  if [[ "$DRY_RUN" == "1" ]]; then echo "    [dry-run] systemctl reload ssh"; return 0; fi
  systemctl reload ssh 2>/dev/null || systemctl restart ssh 2>/dev/null || true
}

if [[ "$DRY_RUN" == "1" ]]; then
  apply_sshd
  ok "SSH-konfiguration planerad"
else
  apply_sshd
  sleep 2
  if ss -tln 2>/dev/null | grep -q ":${SSH_PORT} "; then
    ok "sshd lyssnar fortfarande på port $SSH_PORT"
  else
    warn "sshd lyssnar INTE på $SSH_PORT — rullar tillbaka direkt"
    rm -f "$SSHD_CONF" /etc/ssh/sshd_config.d/98-allowusers.conf
    apply_sshd
    die "SSH-ändringen rullades tillbaka. Inget är låst."
  fi

  if [[ -t 0 && -t 1 && -z "${NONINTERACTIVE:-}" ]]; then
    echo
    echo "    ┌────────────────────────────────────────────────────────────────┐"
    echo "    │ ÖPPNA EN NY SSH-SESSION NU och kontrollera att inloggning      │"
    echo "    │ fungerar innan du svarar. Du har ${SSH_CONFIRM_TIMEOUT} sekunder på dig.       │"
    echo "    └────────────────────────────────────────────────────────────────┘"
    if read -r -t "$SSH_CONFIRM_TIMEOUT" -p "    Fungerar den nya sessionen? Skriv JA: " answer; then
      if [[ "${answer,,}" == "ja" ]]; then
        ok "SSH-härdning behålls"
      else
        warn "inget JA — återställer SSH-konfigurationen"
        rm -f "$SSHD_CONF" /etc/ssh/sshd_config.d/98-allowusers.conf
        apply_sshd
      fi
    else
      warn "ingen bekräftelse inom ${SSH_CONFIRM_TIMEOUT} s — återställer SSH-konfigurationen"
      rm -f "$SSHD_CONF" /etc/ssh/sshd_config.d/98-allowusers.conf
      apply_sshd
    fi
  else
    info "icke-interaktiv körning: testa SSH från en ny session innan du loggar ut"
    info "ångra med: sudo rm -f $SSHD_CONF && sudo systemctl reload ssh"
  fi
fi

# --- 6. fail2ban ------------------------------------------------------------
say "6/9" "fail2ban (skydd mot gissningsförsök)"
if [[ "$LEVEL" != "minimal" && "$FAIL2BAN" == "ja" ]]; then
  BANTIME="1h"; MAXRETRY="4"
  if [[ "$LEVEL" == "hard" ]]; then BANTIME="4h"; MAXRETRY="3"; fi
  IGNORE_IP="127.0.0.1/8 ::1"
  if [[ -n "$ADMIN_NETS" ]]; then IGNORE_IP="$IGNORE_IP $(echo "$ADMIN_NETS" | tr ',' ' ')"; fi
  write_root /etc/fail2ban/jail.d/docker-prep.local 644 <<EOF
[DEFAULT]
bantime  = $BANTIME
findtime = 10m
maxretry = $MAXRETRY
ignoreip = $IGNORE_IP

[sshd]
enabled = true
port    = $SSH_PORT
EOF
  svc enable fail2ban
  svc restart fail2ban
  ok "fail2ban aktiv (sshd: $MAXRETRY försök/10 min, ban $BANTIME)"
  if [[ "$DRY_RUN" != "1" ]]; then info "status: $(fail2ban-client status sshd 2>/dev/null | tail -2 | tr '\n' ' ' || echo 'kontrollera med fail2ban-client status sshd')"; fi
else
  ok "hoppar över fail2ban"
fi

# --- 7. automatiska säkerhetsuppdateringar ----------------------------------
say "7/9" "Automatiska säkerhetsuppdateringar"
if [[ "$LEVEL" != "minimal" && "$AUTO_UPDATES" == "ja" ]]; then
  write_root /etc/apt/apt.conf.d/20auto-upgrades 644 <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  write_root /etc/apt/apt.conf.d/52unattended-local 644 <<EOF
Unattended-Upgrade::Allowed-Origins {
        "\${distro_id}:\${distro_codename}";
        "\${distro_id}:\${distro_codename}-security";
        "\${distro_id}ESMApps:\${distro_codename}-apps-security";
        "\${distro_id}ESM:\${distro_codename}-infra-security";
};
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "false";
EOF
  if [[ "$LEVEL" == "hard" ]]; then
    write_root /etc/apt/apt.conf.d/53unattended-reboot 644 <<EOF
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "$REBOOT_TIME";
EOF
    ok "automatisk omstart $REBOOT_TIME när en uppdatering kräver det"
  else
    ok "ingen automatisk omstart (du meddelas via /var/run/reboot-required)"
  fi
  svc enable unattended-upgrades
  ok "unattended-upgrades aktiverad"
else
  ok "hoppar över automatiska uppdateringar"
fi

# --- 8. logg, swap, sudo, coredumps, tjänster -------------------------------
say "8/9" "Loggning, swap, sudo-policy, coredumps, tjänster"
if [[ "$LEVEL" != "minimal" ]]; then
  mkdir -p /etc/systemd/journald.conf.d
  write_root /etc/systemd/journald.conf.d/99-size.conf 644 <<EOF
[Journal]
SystemMaxUse=$JOURNALD_MAX
SystemMaxFileSize=50M
MaxRetentionSec=90day
EOF
  svc restart systemd-journald
  ok "journald begränsad till $JOURNALD_MAX, 90 dagar"

  if [[ "$SWAP_ENABLE" == "ja" ]]; then
    if [[ -n "$CONTAINER_ENV" ]]; then
      warn "swap hoppas över — servern kör i en container ($CONTAINER_ENV)"
    elif swapon --show 2>/dev/null | grep -q .; then
      ok "swap finns redan: $(swapon --show=NAME,SIZE --noheadings 2>/dev/null | head -1)"
    elif [[ "$DRY_RUN" == "1" ]]; then
      echo "    [dry-run] skapar /swapfile ($SWAP_SIZE), fstab-rad, vm.swappiness=10"
    else
      info "skapar /swapfile ($SWAP_SIZE)"
      if ! fallocate -l "$SWAP_SIZE" /swapfile 2>/dev/null; then
        dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
      fi
      chmod 600 /swapfile
      if mkswap /swapfile >/dev/null 2>&1 && swapon /swapfile 2>/dev/null; then
        ok "swap aktiverad"
        grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
        echo 'vm.swappiness=10' > /etc/sysctl.d/99-swappiness.conf
        sysctl -q -w vm.swappiness=10 || true
      else
        warn "kunde inte aktivera swap — hoppar över (vanligt i containrar utan CAP_SYS_ADMIN)"
        rm -f /swapfile
      fi
    fi
  fi

  if [[ "$SUDO_POLICY" == "ja" ]]; then
    write_root /etc/sudoers.d/90-hardening 440 <<'EOF'
# docker-prep: sudo-härdning
Defaults  use_pty
Defaults  logfile="/var/log/sudo.log"
Defaults  log_input, log_output
Defaults  timestamp_timeout=15
Defaults  passwd_tries=3
Defaults  env_reset
EOF
    if [[ "$DRY_RUN" != "1" ]] && ! visudo -c -q >/dev/null 2>&1; then
      rm -f /etc/sudoers.d/90-hardening
      warn "sudoers-policyn underkändes av visudo — filen togs bort, sudo fungerar som förut"
    else
      ok "sudo-policy: loggning, use_pty, 15 min timeout"
    fi
  fi

  mkdir -p /etc/systemd/coredump.conf.d
  write_root /etc/systemd/coredump.conf.d/99-disable.conf 644 <<'EOF'
[Coredump]
Storage=none
ProcessSizeMax=0
EOF
  ok "coredumps avstängda (inga kraschdumpar med hemligheter på disk)"

  if [[ "$DISABLE_SERVICES" == "ja" ]]; then
    for s in avahi-daemon cups cups-browsed ModemManager bluetooth apport whoopsie; do
      if systemctl is-enabled "$s" &>/dev/null; then svc disable "$s"; ok "inaktiverad: $s"; fi
    done
  fi
else
  ok "hoppar över (nivå minimal)"
fi

# --- 9. banner och sammanfattning -------------------------------------------
say "9/9" "Inloggningsbanner och sammanfattning"
BANNER_TEXT="${BANNER_TEXT:-Endast behörig personal. All aktivitet loggas.}"
printf '%s\n' "$BANNER_TEXT" | write_root /etc/issue.net 644
printf '%s\n' "$BANNER_TEXT" | write_root /etc/issue 644
ok "banner satt"

mkdir -p /var/log
SUMMARY="$(mktemp)"
{
  echo "=== härdning via linux-hardening-docker-prep $(date -Iseconds) ==="
  echo "nivå:              $LEVEL"
  echo "användare:         $ADMIN_USER"
  echo "ssh-port:          $SSH_PORT (lösenordsinloggning: $WANT_PASS, nyckel: $HAS_KEY)"
  echo "ufw:               $(ufw status 2>/dev/null | head -1)"
  echo "fail2ban:          $(systemctl is-active fail2ban 2>/dev/null)"
  echo "unattended:        $(systemctl is-active unattended-upgrades 2>/dev/null)"
  echo "swap:              $(swapon --show=NAME,SIZE --noheadings 2>/dev/null | tr '\n' ' ')"
  echo "sshd-conf:         $SSHD_CONF"
  echo "sshd-backup:       $BACKUP_CONF"
} > "$SUMMARY"
cat "$SUMMARY"
if [[ "$DRY_RUN" != "1" ]]; then mkdir -p /var/log/linux-hardening-docker-prep && cp "$SUMMARY" /var/log/linux-hardening-docker-prep/hardening.log; fi
rm -f "$SUMMARY"

echo
if [[ "$DRY_RUN" == "1" ]]; then
  printf '    \033[33mDRY-RUN klar (nivå %s) — inga ändringar gjorda.\033[0m\n' "$LEVEL"
else
  printf '    \033[32mHärdning klar (nivå %s).\033[0m\n' "$LEVEL"
fi
echo "    Testa alltid från en NY SSH-session innan du loggar ut:"
echo "      ssh -p $SSH_PORT $ADMIN_USER@$(hostname -I 2>/dev/null | awk '{print $1}')"
echo "    Ångra SSH-delen:  sudo rm -f $SSHD_CONF && sudo systemctl reload ssh"
echo "    Brandvägg:        sudo ufw status verbose"
echo "    Logg:             /var/log/linux-hardening-docker-prep/hardening.log"
exit 0
LOCKDOWN_ENGINE_EOF
  chmod 700 "$LOCKDOWN_FILE"
}

# ============================================================================
#  STEG 1 — Härdning av Ubuntu
# ============================================================================
step 1 "Härdning av Ubuntu ($HARDEN_LEVEL)"
if [[ $SKIP_HARDEN -eq 1 ]]; then
  warn "hoppar över härdning (--no-harden)"
else
  write_lockdown_engine
  LOCK_ARGS=(--level "$HARDEN_LEVEL")
  [[ $DRY_RUN -eq 1 ]] && LOCK_ARGS+=(--dry-run)
  info "kör inbäddad härdningsmotor ${LOCK_ARGS[*]}"
  HOSTNAME_NEW="$HOSTNAME_NEW" TZ_NAME="$TZ_NAME" LOCALE_NAME="$LOCALE_NAME" \
  ADMIN_USER="$ADMIN_USER" ADMIN_NETS="$ADMIN_NETS" SSH_PORT="$SSH_PORT" \
  SSH_PASSWORD_AUTH="$SSH_PASSWORD_AUTH" FAIL2BAN="$FAIL2BAN" AUTO_UPDATES="$AUTO_UPDATES" \
  SWAP_SIZE="$SWAP_SIZE" REBOOT_TIME="$REBOOT_TIME" JOURNALD_MAX="$JOURNALD_MAX" \
  NONINTERACTIVE="$([[ $ASSUME_YES -eq 1 ]] && echo 1 || echo 0)" \
    bash "$LOCKDOWN_FILE" "${LOCK_ARGS[@]}" | sed 's/^/    /'
  rm -f "$LOCKDOWN_FILE"; trap - EXIT; trap redact_log EXIT
  ok "härdning klar"
fi

if [[ $DRY_RUN -eq 1 ]]; then
  warn "torrkörning klar — inga ändringar gjorda. Loggfil: $LOG_FILE"
  exit 0
fi

# ============================================================================
#  STEG 2 — Förkontroll
# ============================================================================
step 2 "Förkontroll"
. /etc/os-release
info "OS: ${PRETTY_NAME:-okänt} ($(uname -m)), kernel $(uname -r)"
if [[ "${ID:-}" != "ubuntu" ]]; then warn "skriptet är skrivet för Ubuntu — fortsätter försiktigt"; fi
RAM_MB=$(free -m | awk '/^Mem:/{print $2}')
DISK_GB=$(df -BG --output=avail / | tail -1 | tr -dc '0-9')
VCPU=$(nproc)
info "resurser: ${RAM_MB} MB RAM, ${VCPU} vCPU, ${DISK_GB} GB ledigt på /"
(( RAM_MB >= 1800 )) || warn "mindre än 2 GB RAM — Docker fungerar men flera stackar kan bli trångbodda"
(( DISK_GB >= 15 )) || warn "mindre än 15 GB ledigt — images och volymer tar plats"
if systemctl is-active --quiet ufw 2>/dev/null; then
  ok "brandvägg (ufw) är aktiv"
else
  warn "ufw är inte aktiv — härdningen borde ha satt den; kontrollera själv"
fi
if command -v docker >/dev/null 2>&1; then
  info "befintlig Docker: $(docker --version) — installeras om/uppgraderas inte i onödan"
else
  info "Docker saknas — installeras i steg 3"
fi
free_port() { ! ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1$"; }
if [[ "$PORTAINER" == "ja" ]]; then
  if free_port "$PORTAINER_PORT"; then ok "port $PORTAINER_PORT är ledig"
  else warn "port $PORTAINER_PORT används redan — välj en annan eller stoppa tjänsten"; fi
fi
ok "förkontrollen klar"

# ============================================================================
#  STEG 3 — Docker CE
# ============================================================================
step 3 "Docker CE och compose"
if ! command -v docker >/dev/null 2>&1; then
  info "lägger till Dockers officiella APT-repo..."
  apt-get -y -qq update >/dev/null
  apt-get -y -qq install ca-certificates curl gnupg >/dev/null
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' \
    "$(dpkg --print-architecture)" "$(. /etc/os-release && echo "$VERSION_CODENAME")" \
    > /etc/apt/sources.list.d/docker.list
  apt-get -y -qq update >/dev/null
  apt-get -y -qq install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
  ok "Docker installerat"
else
  ok "Docker finns redan ($(docker --version | cut -d, -f1))"
fi
systemctl enable --now docker >/dev/null 2>&1 || true
docker compose version >/dev/null 2>&1 || die "docker compose-pluginen saknas — installera docker-compose-plugin"

# daemon.json: loggrotation, live-restore och (valfritt) annan datalagring.
mkdir -p /etc/docker
if [[ -f /etc/docker/daemon.json ]] && [[ "${FORCE_DOCKER_DAEMON:-0}" != "1" ]]; then
  ok "behåller befintlig /etc/docker/daemon.json (FORCE_DOCKER_DAEMON=1 skriver om)"
else
  [[ -f /etc/docker/daemon.json ]] && cp -a /etc/docker/daemon.json "/etc/docker/daemon.json.bak-$(date +%Y%m%d-%H%M%S)"
  {
    echo "{"
    echo '  "log-driver": "json-file",'
    echo '  "log-opts": { "max-size": "10m", "max-file": "3" },'
    echo '  "live-restore": true'
    if [[ "$DOCKER_DATA_ROOT" != "/var/lib/docker" ]]; then
      echo "  ,\"data-root\": \"$DOCKER_DATA_ROOT\""
    fi
    echo "}"
  } > /etc/docker/daemon.json
  mkdir -p "$DOCKER_DATA_ROOT"
  systemctl restart docker
  ok "daemon.json: loggrotation 10m×3, live-restore, data-root $DOCKER_DATA_ROOT"
fi
info "$(docker --version | cut -d, -f1), compose $(docker compose version --short)"
if id -nG "$ADMIN_USER" 2>/dev/null | grep -qw docker; then
  ok "$ADMIN_USER är redan i docker-gruppen"
elif [[ "$ADMIN_USER" != "root" ]] && [[ $ASSUME_YES -eq 0 ]]; then
  info "att vara i docker-gruppen är i praktiken root-åtkomst på värden."
  ask_yesno ADD_DOCKER_GROUP "Lägg $ADMIN_USER i docker-gruppen" "nej"
  if [[ "$ADD_DOCKER_GROUP" == "ja" ]]; then
    usermod -aG docker "$ADMIN_USER"; ok "$ADMIN_USER tillagd (logga ut och in för att det ska gälla)"
  else
    note "använd 'sudo docker' i stället"
  fi
fi

# ============================================================================
#  STEG 4 — Kataloger, sysctl och brandvägg
# ============================================================================
step 4 "Kataloger, sysctl och brandvägg"
install -d -m 755 /opt/docker /opt/docker/stacks
ok "/opt/docker/stacks för dina stackar (en katalog per stack)"

# sysctl som Docker behöver men som härdningen medvetet lämnar orörd.
cat > /etc/sysctl.d/60-docker-prep.conf <<'EOF'
# Skapad av linux-hardening-docker-prep.sh
# Docker kräver ip_forward och att bryggtrafik passerar iptables.
net.ipv4.ip_forward=1
-net.bridge.bridge-nf-call-iptables=1
-net.bridge.bridge-nf-call-ip6tables=1
EOF
sysctl -q -p /etc/sysctl.d/60-docker-prep.conf 2>/dev/null || true
ok "sysctl: ip_forward=1, bridge-nf-call=1 (/etc/sysctl.d/60-docker-prep.conf)"

# Docker kringgår ufw: publicerade portar blir nåbara för alla som kan routa
# till värden. Baslinjen lägger DOCKER-USER-regler som bara släpper igenom
# administrativa nät och trafik som värden eller containrarna själva startat.
DOCKER_FW_SCRIPT="/usr/local/sbin/docker-user-baseline.sh"
if [[ "$DOCKER_FW" == "ja" ]]; then
  install -d -m 755 /usr/local/sbin
  cat > "$DOCKER_FW_SCRIPT" <<'EOF'
#!/usr/bin/env bash
# DOCKER-USER-baslinje — skapad av linux-hardening-docker-prep.sh
# Kör om när som helst: /usr/local/sbin/docker-user-baseline.sh
# Regler: släpp igenom loopback, etablerade sessioner, värden själv,
# ADMIN_NETS och container-till-internet. Allt annat som är på väg in till
# en publicerad containerport släpps inte.
set -uo pipefail
ADMIN_NETS="${ADMIN_NETS:-}"
WAN_IF="${WAN_IF:-$(ip -4 route show default 2>/dev/null | awk '/default/{print $5; exit}')}"
log() { command -v logger >/dev/null 2>&1 && logger -t docker-user-baseline "$*"; }

apply() {  # apply <iptables|ip6tables>  — returnerar 1 om kedjan saknas
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || return 0
  if ! "$cmd" -S DOCKER-USER >/dev/null 2>&1; then
    if [[ "$cmd" == "iptables" ]]; then
      echo "DOCKER-USER-kedjan saknas — startar Docker först? (iptables)" >&2
      return 1
    fi
    return 0
  fi
  "$cmd" -F DOCKER-USER
  "$cmd" -A DOCKER-USER -i lo -j RETURN
  "$cmd" -A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
  "$cmd" -A DOCKER-USER -m addrtype --src-type LOCAL -j RETURN
  local n
  for n in ${ADMIN_NETS//,/ }; do
    [[ -z "$n" ]] && continue
    # IPv4-administratnät gäller bara i IPv4-kedjan
    [[ "$cmd" == "ip6tables" && "$n" != *:* ]] && continue
    [[ "$cmd" == "iptables"  && "$n" == *:* ]] && continue
    "$cmd" -A DOCKER-USER -s "$n" -j RETURN
  done
  if [[ -n "$WAN_IF" ]]; then "$cmd" -A DOCKER-USER -o "$WAN_IF" -j RETURN; fi
  "$cmd" -A DOCKER-USER -m limit --limit 6/min -j LOG --log-prefix "docker-user-drop: " --log-level 4
  "$cmd" -A DOCKER-USER -j DROP
}

# Alla administratnät måste vara kända — annars blir regeln för bred åt ena
# hållet eller för snäv åt det andra. Vägra köra tomt.
if [[ -z "${ADMIN_NETS// /}" ]]; then
  echo "ADMIN_NETS är tomt — vägrar sätta en baslinje som stänger ute allt" >&2
  exit 1
fi

RC=0
apply iptables || RC=1
apply ip6tables || RC=1
[[ $RC -eq 0 ]] && log "DOCKER-USER-baslinje satt (admin: $ADMIN_NETS, wan: ${WAN_IF:-okänt})"
exit $RC
EOF
  chmod 700 "$DOCKER_FW_SCRIPT"

  # Kör vid varje Docker-start (Docker tömmer inte DOCKER-USER, men en
  # omstart av nft/iptables eller en uppdatering kan göra det).
  cat > /etc/systemd/system/docker-user-baseline.service <<EOF
[Unit]
Description=DOCKER-USER-baslinje (linux-hardening-docker-prep)
After=docker.service network-online.target
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
Environment=ADMIN_NETS=$ADMIN_NETS
ExecStart=$DOCKER_FW_SCRIPT
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable docker-user-baseline.service >/dev/null 2>&1 || true
  if ADMIN_NETS="$ADMIN_NETS" "$DOCKER_FW_SCRIPT"; then
    ok "DOCKER-USER: endast $ADMIN_NETS, värden själv och container-utgående släpps igenom"
  else
    warn "kunde inte sätta DOCKER-USER-baslinjen — se journalctl -t docker-user-baseline"
  fi
else
  note "brandväggsbaslinje för containers avstängd (DOCKER_FW=nej)"
  [[ -f "$DOCKER_FW_SCRIPT" ]] && note "befintlig $DOCKER_FW_SCRIPT lämnas orörd"
fi

if [[ "$PORTAINER" == "ja" && "$PORTAINER_ADMIN_ONLY" == "ja" ]]; then
  if systemctl is-active --quiet ufw 2>/dev/null; then
    IFS=',' read -ra UINETS <<< "$ADMIN_NETS"
    for n in "${UINETS[@]}"; do
      ufw allow from "$n" to any port "$PORTAINER_PORT" proto tcp comment 'portainer' >/dev/null 2>&1 || true
    done
    ok "port $PORTAINER_PORT öppen endast från $ADMIN_NETS"
  else
    warn "ufw är inte aktiv — porten är öppen för alla som kan nå värden"
  fi
fi

# ============================================================================
#  STEG 5 — Portainer CE
# ============================================================================
step 5 "Portainer CE"
if [[ "$PORTAINER" != "ja" ]]; then
  note "hoppar över Portainer (PORTAINER=nej) — du sköter allt med docker compose"
else
  UI_DIR="/opt/docker/portainer"; install -d -m 700 "$UI_DIR"
  cat > "$UI_DIR/compose.yaml" <<EOF
# Portainer CE — hanterar containers och stackar på den här värden.
# Uppdatera: docker compose pull && docker compose up -d
name: portainer
services:
  portainer:
    image: portainer/portainer-ce:$PORTAINER_VERSION
    container_name: portainer
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    ports:
      - "$PORTAINER_PORT:9443"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - portainer_data:/data
volumes:
  portainer_data:
EOF
  ( cd "$UI_DIR" && docker compose pull --quiet && docker compose up -d ) 2>&1 | sed 's/^/    /'
  sleep 5
  if docker ps --filter "name=portainer" --format '{{.Names}}' | grep -q .; then
    ok "portainer körs"
  else
    die "portainer startade inte — se: cd $UI_DIR && docker compose logs --tail 50"
  fi
fi

# ============================================================================
#  STEG 6 — Verifiering och överlämning
# ============================================================================
step 6 "Verifiering och överlämning"
FAIL=0; V(){ printf '    %-46s %s\n' "$1" "$2"; }
v=$(docker info --format '{{.ServerVersion}}' 2>/dev/null || echo "")
V "Docker-daemon svarar" "${v:-nej}"; [[ -n "$v" ]] || FAIL=1
v=$(docker compose version --short 2>/dev/null || echo "")
V "compose-plugin" "${v:-nej}"; [[ -n "$v" ]] || FAIL=1
v=$(docker info --format '{{.LoggingDriver}} {{index .LogConfig.Config "max-size"}}' 2>/dev/null || echo "")
V "loggdrivrutin" "${v:-okänd}"
v=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || echo "")
V "datalagring" "${v:-okänd}"
v=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "0")
V "net.ipv4.ip_forward" "$v"; [[ "$v" == "1" ]] || FAIL=1
v=$(systemctl is-active ufw 2>/dev/null || echo "okänd")
V "brandvägg (ufw)" "$v"; [[ "$v" == "active" ]] || FAIL=1
if [[ "$DOCKER_FW" == "ja" ]]; then
  v=$(iptables -S DOCKER-USER 2>/dev/null | grep -c '^-A DOCKER-USER' || true)
  V "DOCKER-USER-regler" "${v:-0}"; (( ${v:-0} >= 4 )) || FAIL=1
  v=$(iptables -S DOCKER-USER 2>/dev/null | grep -c 'DROP' || true)
  V "DOCKER-USER avslutas med DROP" "$([[ ${v:-0} -ge 1 ]] && echo ja || echo nej)"
  [[ ${v:-0} -ge 1 ]] || FAIL=1
  v=$(systemctl is-enabled docker-user-baseline.service 2>/dev/null || echo "okänd")
  V "baslinjen aktiverad vid start" "$v"
fi
if [[ "$PORTAINER" == "ja" ]]; then
  code="$(curl -ks -o /dev/null -w '%{http_code}' --max-time 10 "https://127.0.0.1:$PORTAINER_PORT/" || true)"
  V "portainer svarar (HTTPS)" "$code"; [[ "$code" == "200" || "$code" == "302" || "$code" == "401" ]] || FAIL=1
fi
v=$(docker ps -q | wc -l)
V "containrar som kör" "$v"
if [[ "$PORTAINER" == "ja" && "$v" -gt 1 ]]; then
  warn "fler containrar än Portainer kör — skriptet har inte installerat dem"
fi
echo
if [[ $FAIL -eq 0 ]]; then
  echo "    ${G}${B}VÄRDEN ÄR REDO SOM DOCKER-VÄRD${N}"
else
  echo "    ${Y}Någon kontroll föll — läs loggen: $LOG_FILE${N}"
fi

cat <<EOF

${B}Nästa steg${N}
    1. Logga in i Portainer:  https://$HOSTNAME_NEW:$PORTAINER_PORT  (från $ADMIN_NETS)
       Skapa admin-konto vid första besöket — Portainer låser möjligheten efter
       5 minuter, starta då om containern: cd /opt/docker/portainer && docker compose restart
    2. Lägg dina stackar i /opt/docker/stacks/<namn>/compose.yaml
    3. Publicerade containerportar nås bara från $ADMIN_NETS (DOCKER-USER).
       Vill du öppna en port för fler nät: lägg till nätet i ADMIN_NETS och kör
       om skriptet, eller redigera /usr/local/sbin/docker-user-baseline.sh.

${B}Bra att veta${N}
    Logg:      tail -f $LOG_DIR/latest.log
    Härdning:  /var/log/linux-hardening-docker-prep/hardening.log
    Uppdatera: cd /opt/docker/portainer && docker compose pull && docker compose up -d
    Disknytt:  docker system df   (rensa med 'docker system prune' vid behov)

    Loggfil: $LOG_FILE

EOF
echo
