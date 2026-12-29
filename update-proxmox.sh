#!/bin/bash
#
# update-proxmox.sh : met à jour le nœud Proxmox VE, ses conteneurs LXC et,
#                     en option, ses VMs Linux par SSH (clé).
#                     Envoie un rapport par email et/ou Telegram.
# Auteur      : rto54
# Dépendances : curl ; jq et un accès SSH par clé si UPDATE_VMS="yes"
# Config      : /etc/update-proxmox.conf (root, chmod 600)
#
# Usage : update-proxmox.sh [--dry-run | --test-notif | --help]
# Code retour : 0 = tout est bon, 1 = au moins un échec, 2 = erreur de lancement

set -uo pipefail
# cron ne fournit que /usr/bin:/bin, or pct et qm sont dans /usr/sbin
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077

# === VALEURS PAR DÉFAUT (à surcharger dans le fichier de config) ===
CONFIG="${UPDATE_PROXMOX_CONF:-/etc/update-proxmox.conf}"
UPDATE_NODE="yes"
UPDATE_VMS="no"
IGNORED_CONTAINERS=()
IGNORED_VMS=()
VM_SSH_USER="root"
VM_SSH_PORT=22
VM_SSH_KEY="/root/.ssh/id_ed25519"
LOG_DIR="/var/log/proxmox-update"
LOG_RETENTION_DAYS=30
SMTP_SERVER=""; SMTP_PORT=587; SMTP_USER=""; SMTP_PASS=""
EMAIL_FROM=""; EMAIL_TO=""
TELEGRAM_TOKEN=""; TELEGRAM_CHAT_ID=""

die() { echo "ERREUR : $*" >&2; exit 2; }

# === OPTIONS ===
MODE="run"
case "${1:-}" in
    "") ;;
    --dry-run)    MODE="dry" ;;
    --test-notif) MODE="notif" ;;
    -h|--help)    sed -n '3,12s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) die "option inconnue : $1 (voir --help)" ;;
esac

[[ $EUID -eq 0 ]] || die "à lancer en root."

# === CONFIG ===
if [[ -f $CONFIG ]]; then
    # Le fichier est exécuté en root et contient des secrets
    [[ $(stat -c %u "$CONFIG") == 0 ]] || die "$CONFIG doit appartenir à root."
    [[ $(stat -c %a "$CONFIG") =~ 00$ ]] || die "droits trop ouverts : chmod 600 $CONFIG"
    # shellcheck source=/dev/null
    source "$CONFIG" || die "$CONFIG est invalide."
else
    echo "Avertissement : $CONFIG absent, valeurs par défaut utilisées." >&2
fi

# === VERROU, LOGS ===
exec 9>/run/lock/update-proxmox.lock || die "verrou impossible à créer."
flock -n 9 || die "une autre exécution est déjà en cours."

mkdir -p "$LOG_DIR" || die "impossible de créer $LOG_DIR."
LOGFILE="$LOG_DIR/update-$(date +%Y%m%d-%H%M%S).log"
touch "$LOGFILE" || die "impossible d'écrire dans $LOG_DIR."
find "$LOG_DIR" -maxdepth 1 -type f -name 'update-*.log' -mtime +"$LOG_RETENTION_DAYS" -delete

TMP=$(mktemp -d) || die "mktemp a échoué."
trap 'rm -rf "$TMP"' EXIT

log() { echo "[$(date '+%F %T')] $*" | tee -a "$LOGFILE"; }

# === SUIVI ===
OK=(); FAILED=(); SKIPPED=(); REBOOT=()
ok()   { OK+=("$1");         log "OK      $1"; }
fail() { FAILED+=("$1 : $2"); log "ÉCHEC   $1 : $2"; }
skip() { SKIPPED+=("$1 : $2"); log "IGNORÉ  $1 : $2"; }

in_list() {
    local needle=$1 item; shift
    for item in "$@"; do [[ $item == "$needle" ]] && return 0; done
    return 1
}

# Étiquette d'un invité : "CT 102 (nom, 192.168.1.10)", sans l'IP si elle est inconnue
label() {
    local kind_id=$1 name=$2 ip=$3 info
    info="$name${name:+${ip:+, }}$ip"
    printf '%s' "$kind_id${info:+ ($info)}"
}

# IPv4 fixe déclarée dans une config Proxmox (net0 d'un CT, ipconfig0 d'une VM cloud-init)
config_ip() { grep -E '^(net|ipconfig)[0-9]+:' | grep -oE '\bip=[0-9]+(\.[0-9]+){3}' | head -n 1 | cut -d= -f2; }

# === SCRIPT EXÉCUTÉ DANS LES CONTENEURS ET LES VMs (sh POSIX) ===
# Codes : 90 = gestionnaire de paquets non géré
GUEST_SCRIPT=$(cat <<'GUEST'
{
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive LC_ALL=C
if command -v apt-get >/dev/null 2>&1; then
    action="upgrade --with-new-pkgs"
    # Proxmox Backup Server et Mail Gateway exigent dist-upgrade
    if [ -d /etc/proxmox-backup ] || [ -d /etc/pmg ]; then action="dist-upgrade"; fi
    apt-get -o DPkg::Lock::Timeout=300 -o APT::Update::Error-Mode=any update &&
    apt-get -y -o DPkg::Lock::Timeout=300 -o Dpkg::Use-Pty=0 \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold $action
elif command -v apk >/dev/null 2>&1; then
    apk update && apk upgrade
elif command -v dnf >/dev/null 2>&1; then
    dnf -y upgrade
else
    exit 90
fi
rc=$?
if [ -e /var/run/reboot-required ]; then echo "@@REBOOT@@"; fi
exit $rc
} </dev/null
GUEST
)

# Exploite le code retour et la sortie d'une mise à jour d'invité
guest_result() {
    local name=$1 rc=$2 out=$3
    cat "$out" >> "$LOGFILE"
    case $rc in
        0)  ok "$name" ;;
        90) skip "$name" "gestionnaire de paquets non géré" ;;
        *)  fail "$name" "code $rc" ;;
    esac
    if grep -q '^@@REBOOT@@' "$out"; then REBOOT+=("$name"); fi
}

# === NŒUD ===
update_node() {
    local name running newest
    name="Nœud $(hostname -s)"
    if [[ $UPDATE_NODE != yes ]]; then skip "$name" "désactivé (UPDATE_NODE)"; return; fi
    if [[ $MODE == dry ]]; then log "SIMUL   $name serait mis à jour"; return; fi

    log "Mise à jour : $name"
    # dist-upgrade est requis sur Proxmox VE, jamais "upgrade"
    if DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 \
            -o APT::Update::Error-Mode=any update </dev/null >> "$LOGFILE" 2>&1 &&
       DEBIAN_FRONTEND=noninteractive apt-get -y -o DPkg::Lock::Timeout=300 -o Dpkg::Use-Pty=0 \
            -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
            dist-upgrade </dev/null >> "$LOGFILE" 2>&1
    then ok "$name"
    else fail "$name" "apt a échoué"
    fi

    running=$(uname -r)
    newest=$(find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' 2>/dev/null |
             sed 's/^vmlinuz-//' | sort -V | tail -n 1)
    if [[ -n $newest && $newest != "$running" ]]; then
        REBOOT+=("$name (noyau $running, installé $newest)")
    fi
}

# === CONTENEURS ===
# Lit l'IPv4 dans l'espace réseau du conteneur avec la commande ip du nœud :
# indépendant de la distribution. Repli sur l'IP fixe de la config.
ct_ip() {
    local pid ip=""
    pid=$(lxc-info -n "$1" -pH 2>/dev/null)
    if [[ $pid =~ ^[0-9]+$ ]]; then
        ip=$(nsenter -t "$pid" -n ip -4 -o addr show scope global 2>/dev/null |
             awk '$2 !~ /^(docker|br-|veth|virbr|tun|wg|tailscale)/ && !n++ {sub("/.*", "", $4); print $4}')
    fi
    [[ -n $ip ]] || ip=$(pct config "$1" 2>/dev/null | config_ip)
    printf '%s' "$ip"
}

update_containers() {
    local list ctid name rc
    if ! list=$(pct list 2>>"$LOGFILE"); then fail "Conteneurs" "pct list a échoué"; return; fi
    for ctid in $(awk 'NR>1 {print $1}' <<< "$list"); do
        # Le nom est la dernière colonne : la colonne Lock est souvent vide
        name=$(label "CT $ctid" "$(awk -v id="$ctid" '$1 == id {print $NF}' <<< "$list")" "$(ct_ip "$ctid")")
        if in_list "$ctid" "${IGNORED_CONTAINERS[@]}"; then skip "$name" "exclu"; continue; fi
        if [[ $(pct status "$ctid" 2>>"$LOGFILE") != *running* ]]; then skip "$name" "arrêté"; continue; fi
        if [[ $MODE == dry ]]; then log "SIMUL   $name serait mis à jour"; continue; fi
        log "Mise à jour : $name"
        pct exec "$ctid" -- sh -c "$GUEST_SCRIPT" > "$TMP/out" 2>&1 </dev/null
        rc=$?
        guest_result "$name" "$rc" "$TMP/out"
    done
}

# === VMs ===
vm_ip() {
    qm guest cmd "$1" network-get-interfaces 2>/dev/null | jq -r '
        [ .[] | select(.name | test("^(lo|docker|br-|veth|virbr|tun|wg|tailscale)") | not)
          | ."ip-addresses"[]? | select(."ip-address-type" == "ipv4") | ."ip-address"
          | select(test("^(127|169\\.254)\\.") | not) ] | first // empty' 2>/dev/null
}

update_vms() {
    local list vmid name ip rc remote ostype config running ssh_cmd
    if [[ $UPDATE_VMS == yes ]]; then
        command -v jq >/dev/null || { fail "VMs" "jq n'est pas installé"; return; }
        [[ -r $VM_SSH_KEY ]] || { fail "VMs" "clé SSH introuvable : $VM_SSH_KEY"; return; }
    fi
    if ! list=$(qm list 2>>"$LOGFILE"); then fail "VMs" "qm list a échoué"; return; fi

    remote="sh -s"
    [[ $VM_SSH_USER == root ]] || remote="sudo -n sh -s"

    for vmid in $(awk 'NR>1 {print $1}' <<< "$list"); do
        running=no; ip=""
        [[ $(qm status "$vmid" 2>>"$LOGFILE") != *running* ]] || running=yes
        config=$(qm config "$vmid" 2>>"$LOGFILE")
        [[ $running == no ]] || ip=$(vm_ip "$vmid")
        name=$(label "VM $vmid" "$(awk -v id="$vmid" '$1 == id {print $2}' <<< "$list")" \
                     "${ip:-$(config_ip <<< "$config")}")
        if [[ $UPDATE_VMS != yes ]]; then skip "$name" "mise à jour des VMs désactivée"; continue; fi
        if in_list "$vmid" "${IGNORED_VMS[@]}"; then skip "$name" "exclue"; continue; fi
        if [[ $running == no ]]; then skip "$name" "arrêtée"; continue; fi
        ostype=$(awk '/^ostype:/ {print $2}' <<< "$config")
        if [[ $ostype == w* ]]; then skip "$name" "Windows"; continue; fi
        if [[ -z $ip ]]; then skip "$name" "IP inconnue (agent QEMU absent ?)"; continue; fi

        # HostKeyAlias : la clé d'hôte est liée au VMID, pas à une IP qui peut changer
        ssh_cmd=(ssh -i "$VM_SSH_KEY" -p "$VM_SSH_PORT" -o BatchMode=yes -o ConnectTimeout=10
                 -o ServerAliveInterval=30 -o ServerAliveCountMax=10
                 -o StrictHostKeyChecking=accept-new -o HostKeyAlias="pve-vm-$vmid"
                 "$VM_SSH_USER@$ip")

        if ! "${ssh_cmd[@]}" "${remote/sh -s/true}" </dev/null >> "$LOGFILE" 2>&1; then
            fail "$name" "SSH ou sudo refusé ($VM_SSH_USER@$ip)"; continue
        fi
        if [[ $MODE == dry ]]; then log "SIMUL   $name serait mise à jour, SSH OK"; continue; fi

        log "Mise à jour : $name"
        "${ssh_cmd[@]}" "$remote" <<< "$GUEST_SCRIPT" > "$TMP/out" 2>&1
        rc=$?
        guest_result "$name" "$rc" "$TMP/out"
    done
}

# === NOTIFICATIONS ===
# Les secrets passent par stdin (curl -K -) : ils n'apparaissent pas dans "ps"
curl_quote() { local s=${1//\\/\\\\}; printf '"%s"' "${s//\"/\\\"}"; }

send_email() {
    local subject=$1 scheme="smtp" to rcpt=()
    [[ -n $SMTP_SERVER && -n $EMAIL_TO ]] || { log "Email non configuré."; return 0; }
    [[ $SMTP_PORT == 465 ]] && scheme="smtps"
    for to in ${EMAIL_TO//,/ }; do rcpt+=(--mail-rcpt "$to"); done
    if printf 'user = %s\n' "$(curl_quote "$SMTP_USER:$SMTP_PASS")" |
        curl -sS -K - --max-time 60 --ssl-reqd --url "$scheme://$SMTP_SERVER:$SMTP_PORT" \
            --mail-from "${EMAIL_FROM:-$SMTP_USER}" "${rcpt[@]}" \
            -H "From: ${EMAIL_FROM:-$SMTP_USER}" -H "To: $EMAIL_TO" \
            -H "Date: $(LC_ALL=C date -R)" \
            -H "Subject: =?UTF-8?B?$(printf '%s' "$subject" | base64 -w0)?=" \
            -F "=<$TMP/summary;type=text/plain; charset=utf-8;encoder=base64" \
            -F "log=@$LOGFILE;type=text/plain; charset=utf-8;encoder=base64" >> "$LOGFILE" 2>&1
    then log "Email envoyé."
    else log "ÉCHEC de l'envoi de l'email."; return 1
    fi
}

send_telegram() {
    [[ -n $TELEGRAM_TOKEN && -n $TELEGRAM_CHAT_ID ]] || { log "Telegram non configuré."; return 0; }
    # Un message Telegram est limité à 4096 caractères
    local text; text=$(<"$TMP/summary"); printf '%s' "${text:0:3500}" > "$TMP/telegram"
    if printf 'url = %s\n' "$(curl_quote "https://api.telegram.org/bot$TELEGRAM_TOKEN/sendMessage")" |
        curl -sS -K - --max-time 30 --fail -o /dev/null \
            --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" \
            --data-urlencode "text@$TMP/telegram" >> "$LOGFILE" 2>&1
    then log "Notification Telegram envoyée."
    else log "ÉCHEC de l'envoi Telegram."; return 1
    fi
}

section() {
    local title=$1; shift
    [[ $# -gt 0 ]] || return 0
    printf '\n%s (%d) :\n' "$title" "$#"
    printf -- '- %s\n' "$@"
}

# === EXÉCUTION ===
if [[ $MODE == notif ]]; then
    echo "Test de notification depuis $(hostname -s)." > "$TMP/summary"
    log "Test des notifications."
    rc=0; send_email "Test update-proxmox" || rc=1; send_telegram || rc=1
    exit $rc
fi

log "Début ($(. /etc/os-release; echo "$PRETTY_NAME"))"
update_node
update_containers
update_vms

STATUS="OK"; [[ ${#FAILED[@]} -eq 0 ]] || STATUS="ÉCHEC"
{
    echo "Mise à jour Proxmox $(hostname -s) : $STATUS"
    section "Échecs" "${FAILED[@]}"
    section "Redémarrage nécessaire" "${REBOOT[@]}"
    section "Mis à jour" "${OK[@]}"
    section "Ignorés" "${SKIPPED[@]}"
} > "$TMP/summary"
tee -a "$LOGFILE" < "$TMP/summary"

RC=0; [[ $STATUS == OK ]] || RC=1
if [[ $MODE == dry ]]; then
    log "Simulation terminée : rien n'a été modifié, aucune notification envoyée."
    exit $RC
fi
send_email "Proxmox $(hostname -s) : mise à jour $STATUS" || RC=1
send_telegram || RC=1
log "Fin (code $RC)."
exit $RC
