#!/usr/bin/env bash
# =============================================================================
#  immich-setup.sh — Immich on Debian 13 (VM) with Docker Compose
#  - Docker from Docker's official repo (optionally held, so it only updates
#    when YOU choose)
#  - Photo library on Synology via NFS
#  - Postgres database on the VM's local disk (never on NFS)
#  - Immich version pinned in .env; updates only via this menu
#  Run as root:  su -   (or sudo -i)   then   bash immich-setup.sh
# =============================================================================
set -uo pipefail

# ---------- settings (change them in menu "S) Settings") ----------
# Saved to $CONF and loaded every time the script starts.
CONF="/etc/immich-setup.conf"
NFS_SERVER="192.168.1.10"           # Synology IP (example, change it)
NFS_EXPORT="/volume1/immich"        # NFS share path on the Synology
LIB_MOUNT="/mnt/immich-library"     # where the share is mounted in this VM
IMMICH_DIR="/opt/immich"            # docker-compose.yml + .env live here
DB_DIR="/opt/immich/postgres"       # Postgres database (local disk, never NFS)
TZ_SET="Europe/Copenhagen"
[[ -f "$CONF" ]] && . "$CONF"

save_conf() {
    cat > "$CONF" <<EOF
# immich-setup.sh settings — edit via the script's Settings menu
NFS_SERVER="$NFS_SERVER"
NFS_EXPORT="$NFS_EXPORT"
LIB_MOUNT="$LIB_MOUNT"
IMMICH_DIR="$IMMICH_DIR"
DB_DIR="$DB_DIR"
TZ_SET="$TZ_SET"
EOF
    chmod 600 "$CONF"
}

FSTAB_TAG="# immich-setup: NFS photo library (managed by immich-setup.sh)"
GH_API="https://api.github.com/repos/immich-app/immich/releases/latest"
GH_DL="https://github.com/immich-app/immich/releases/download"

# ---------- colours ----------
R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; W=$'\e[97m'; D=$'\e[90m'; N=$'\e[0m'

ok()   { echo "${G}[ OK ]${N} $*"; }
info() { echo "${C}[INFO]${N} $*"; }
warn() { echo "${Y}[WARN]${N} $*"; }
err()  { echo "${R}[FAIL]${N} $*"; }
pause(){ echo; read -rp "${D}Press Enter to continue...${N}" _; }

ask() { # ask "Question" "default" -> echo answer
    local a; read -rp "${W}$1${N} ${D}[$2]${N}: " a; echo "${a:-$2}"
}
confirm() { # confirm "Question" -> 0 if y
    local a; read -rp "${Y}$1 (y/N): ${N}" a; [[ "${a,,}" == "y" ]]
}

need_root() {
    if [[ $EUID -ne 0 ]]; then
        err "Run as root:  su -   (or sudo -i)   then   bash $0"; exit 1
    fi
}

vm_ip() { hostname -I 2>/dev/null | awk '{print $1}'; }

latest_tag() { # works whether GitHub returns pretty or single-line JSON
    local t
    t=$(curl -fsSL "$GH_API" | grep -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/.*"([^"]*)"$/\1/')
    [[ "$t" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] && echo "$t"   # only accept vX.Y.Z
}

set_env() { # set_env KEY VALUE  (in $IMMICH_DIR/.env, also uncomments "# KEY=")
    local f="$IMMICH_DIR/.env" k="$1" v="$2"
    if grep -qE "^[#[:space:]]*${k}=" "$f"; then
        sed -i -E "s|^[#[:space:]]*${k}=.*|${k}=${v}|" "$f"
    else
        echo "${k}=${v}" >> "$f"
    fi
}

get_env() { grep -E "^$1=" "$IMMICH_DIR/.env" 2>/dev/null | tail -1 | cut -d= -f2-; }

compose() { (cd "$IMMICH_DIR" && docker compose "$@"); }

# =============================================================================
# 1) Base packages + Docker
# =============================================================================
install_docker() {
    echo; info "Installing base packages (curl, nfs-common, qemu-guest-agent)..."
    apt-get update -q || { err "apt-get update failed"; pause; return; }
    apt-get install -y -q ca-certificates curl nfs-common qemu-guest-agent || { err "apt install failed"; pause; return; }
    systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true

    if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
        ok "Docker + Compose plugin already installed: $(docker --version)"
    else
        info "Adding Docker's official Debian repository..."
        install -m 0755 -d /etc/apt/keyrings
        curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
            || { err "Could not download Docker GPG key"; pause; return; }
        chmod a+r /etc/apt/keyrings/docker.asc
        local codename; codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
        echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${codename} stable" \
            > /etc/apt/sources.list.d/docker.list
        apt-get update -q
        apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin \
            || { err "Docker install failed"; pause; return; }
        systemctl enable --now docker
        ok "Installed: $(docker --version)"
    fi

    echo
    info "Holding Docker packages means 'apt upgrade' will NOT update Docker."
    info "You then update Docker only when you choose (menu item 7)."
    if confirm "Hold Docker packages now (recommended)?"; then
        apt-mark hold docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-buildx-plugin >/dev/null
        ok "Docker packages held."
    fi
    pause
}

# =============================================================================
# 2) NFS mount of the photo library
# =============================================================================
immich_installed() { [[ -f "$IMMICH_DIR/.env" ]]; }

valid_path() { [[ "$1" == /* && "$1" != "/" && "$1" != *" "* ]]; }

pick_nfs_export() { # lists the Synology's NFS shares and lets you pick one
    command -v showmount >/dev/null || apt-get install -y -q nfs-common >/dev/null
    info "Asking ${NFS_SERVER} which NFS shares it offers..."
    local list; mapfile -t list < <(showmount -e "$NFS_SERVER" 2>/dev/null | tail -n +2 | awk '{print $1}')
    if [[ ${#list[@]} -eq 0 ]]; then
        warn "No list returned (NFS off, no permission rule for $(vm_ip), or showmount blocked)."
        NFS_EXPORT=$(ask "Type the share path instead" "$NFS_EXPORT")
        return
    fi
    local i=1; for e in "${list[@]}"; do echo "   ${G}$i${N}) $e"; ((i++)); done
    echo "   ${C}m${N}) type it manually"
    local c; read -rp "Choose share: " c
    if [[ "$c" =~ ^[0-9]+$ && $c -ge 1 && $c -le ${#list[@]} ]]; then
        NFS_EXPORT="${list[$((c-1))]}"
    else
        NFS_EXPORT=$(ask "Share path" "$NFS_EXPORT")
    fi
}

settings_menu() {
    local changed=0 old_lib="$LIB_MOUNT"
    while true; do
        clear
        echo "${C}=====================================================${N}"
        echo "${W}  Settings${N}  ${D}(saved in $CONF)${N}"
        echo "${C}=====================================================${N}"
        echo "  ${W}Synology / NFS${N}"
        echo "  ${G}1${N}) Synology IP ............ ${W}${NFS_SERVER}${N}"
        echo "  ${G}2${N}) Share path on Synology . ${W}${NFS_EXPORT}${N}"
        echo "  ${W}This VM${N}"
        echo "  ${G}3${N}) Mount point in VM ...... ${W}${LIB_MOUNT}${N}  ${D}(photos appear here)${N}"
        if immich_installed; then
        echo "  ${D}4) Immich folder .......... ${IMMICH_DIR}  (locked: installed)${N}"
        echo "  ${D}5) Database folder ........ ${DB_DIR}  (locked: installed)${N}"
        else
        echo "  ${G}4${N}) Immich folder .......... ${W}${IMMICH_DIR}${N}"
        echo "  ${G}5${N}) Database folder ........ ${W}${DB_DIR}${N}  ${D}(local disk!)${N}"
        fi
        echo "  ${G}6${N}) Time zone .............. ${W}${TZ_SET}${N}"
        echo "${C}-----------------------------------------------------${N}"
        echo "  ${G}s${N}) Save and back     ${R}q${N}) Back without saving"
        local c v; read -rp "Choice: " c
        case "$c" in
            1) NFS_SERVER=$(ask "Synology IP" "$NFS_SERVER"); changed=1 ;;
            2) pick_nfs_export; changed=1 ;;
            3) v=$(ask "Mount point in VM" "$LIB_MOUNT")
               if valid_path "$v"; then LIB_MOUNT="${v%/}"; changed=1; else warn "Must be an absolute path without spaces"; sleep 2; fi ;;
            4) immich_installed && continue
               v=$(ask "Immich folder" "$IMMICH_DIR")
               if valid_path "$v"; then IMMICH_DIR="${v%/}"; DB_DIR="$IMMICH_DIR/postgres"; changed=1; else warn "Invalid path"; sleep 2; fi ;;
            5) immich_installed && continue
               v=$(ask "Database folder (local disk)" "$DB_DIR")
               if [[ "$v" == "$LIB_MOUNT"* ]]; then warn "The database must NOT be on the NFS share"; sleep 2
               elif valid_path "$v"; then DB_DIR="${v%/}"; changed=1; else warn "Invalid path"; sleep 2; fi ;;
            6) TZ_SET=$(ask "Time zone (e.g. Europe/Copenhagen)" "$TZ_SET"); changed=1 ;;
            s|S)
               save_conf; ok "Saved to $CONF"
               if [[ "$LIB_MOUNT" != "$old_lib" ]] && immich_installed; then
                   set_env UPLOAD_LOCATION "$LIB_MOUNT"
                   warn "Mount point changed: .env updated. Run menu 2 to remount, then restart Immich (menu 8)."
                   warn "Your photos must be on the share now mounted at $LIB_MOUNT."
               elif [[ $changed -eq 1 ]]; then
                   info "Run menu 2 again if you changed Synology IP, share path or mount point."
               fi
               pause; return ;;
            q|Q) [[ -f "$CONF" ]] && . "$CONF"; return ;;
        esac
    done
}

setup_nfs() {
    echo
    info "Synology side (do this first):"
    echo "  ${D}- Create a shared folder, e.g. 'immich'${N}"
    echo "  ${D}- Control Panel > File Services > NFS: enable NFS${N}"
    echo "  ${D}- Shared Folder > Edit > NFS Permissions > Create:${N}"
    echo "  ${D}  Hostname/IP = $(vm_ip), Read/Write, Squash = No mapping${N}"
    echo
    echo "  ${W}Will mount:${N}  ${G}${NFS_SERVER}:${NFS_EXPORT}${N}  ->  ${G}${LIB_MOUNT}${N}"
    echo "  ${D}(change these in S) Settings)${N}"
    echo
    confirm "Continue with these settings?" || { pause; return; }

    command -v mount.nfs >/dev/null || apt-get install -y -q nfs-common
    mkdir -p "$LIB_MOUNT"

    # unmount whatever this script mounted before (old or current mount point)
    local old; old=$(awk -v t="$FSTAB_TAG" 'f{print $2; f=0} $0==t{f=1}' /etc/fstab)
    for m in $old "$LIB_MOUNT"; do
        if mountpoint -q "$m"; then
            warn "$m is mounted: $(findmnt -no SOURCE "$m")"
            umount "$m" || { err "Could not unmount $m (stop Immich first: menu 8)"; pause; return; }
        fi
    done

    info "Test-mounting ${NFS_SERVER}:${NFS_EXPORT} ..."
    if ! mount -t nfs "${NFS_SERVER}:${NFS_EXPORT}" "$LIB_MOUNT"; then
        err "Mount failed. Check NFS is enabled on the Synology, the share path, and the permission rule for $(vm_ip)."
        pause; return
    fi
    if touch "$LIB_MOUNT/.write-test" 2>/dev/null && rm -f "$LIB_MOUNT/.write-test"; then
        ok "Mounted and writable."
    else
        err "Mounted but NOT writable. Set Squash = 'No mapping' and Read/Write on the Synology."
        umount "$LIB_MOUNT"; pause; return
    fi
    umount "$LIB_MOUNT"

    # fstab: replace the line this script added earlier
    cp /etc/fstab "/etc/fstab.bak-$(date +%Y%m%d-%H%M%S)"
    sed -i "\|^${FSTAB_TAG}\$|,+1d" /etc/fstab
    { echo "$FSTAB_TAG"
      echo "${NFS_SERVER}:${NFS_EXPORT} ${LIB_MOUNT} nfs defaults,_netdev,nofail,hard,x-systemd.mount-timeout=30 0 0"
    } >> /etc/fstab
    ok "Added to /etc/fstab (old fstab backed up)"

    # Debian installer writes "allow-hotplug <nic>", which means boot does NOT
    # wait for the network -> the NFS mount fails at boot -> Docker won't start.
    # "auto <nic>" makes networking.service wait for an IP address.
    if [[ -f /etc/network/interfaces ]] && grep -q '^allow-hotplug ' /etc/network/interfaces; then
        cp /etc/network/interfaces "/etc/network/interfaces.bak-$(date +%Y%m%d-%H%M%S)"
        sed -i 's/^allow-hotplug /auto /' /etc/network/interfaces
        ok "Network set to 'auto' so boot waits for the network (needed for NFS at boot)"
    fi

    # Docker must not start before the library is mounted -> Immich never
    # writes photos to the VM's local disk by mistake.
    mkdir -p /etc/systemd/system/docker.service.d
    cat > /etc/systemd/system/docker.service.d/immich-nfs.conf <<EOF
[Unit]
RequiresMountsFor=${LIB_MOUNT}
EOF
    systemctl daemon-reload
    mount "$LIB_MOUNT" && ok "Mounted via fstab: $(findmnt -no SOURCE "$LIB_MOUNT")"
    ok "Docker now waits for ${LIB_MOUNT} at boot."
    pause
}

# =============================================================================
# 3) Install Immich
# =============================================================================
install_immich() {
    echo
    command -v docker >/dev/null || { err "Docker not installed — run menu item 1 first."; pause; return; }
    mountpoint -q "$LIB_MOUNT" || { err "$LIB_MOUNT is not mounted — run menu item 2 first."; pause; return; }

    if [[ -f "$IMMICH_DIR/.env" ]]; then
        warn "Immich already set up in $IMMICH_DIR (version $(get_env IMMICH_VERSION))."
        info "Use menu item 5 to update instead."; pause; return
    fi

    info "Looking up the latest Immich release..."
    local tag; tag=$(latest_tag)
    [[ -n "$tag" ]] || { err "Could not reach GitHub."; pause; return; }
    ok "Latest release: ${W}${tag}${N}"
    echo "  ${W}Photos:${N}   $LIB_MOUNT  ${D}(${NFS_SERVER}:${NFS_EXPORT})${N}"
    echo "  ${W}Database:${N} $DB_DIR  ${D}(local disk)${N}"
    echo "  ${W}Immich:${N}   $IMMICH_DIR    ${W}TZ:${N} $TZ_SET"
    confirm "Install with these settings?" || { pause; return; }

    mkdir -p "$IMMICH_DIR" "$DB_DIR"
    info "Downloading docker-compose.yml and example.env for ${tag}..."
    curl -fsSL -o "$IMMICH_DIR/docker-compose.yml" "$GH_DL/$tag/docker-compose.yml" \
        && curl -fsSL -o "$IMMICH_DIR/.env" "$GH_DL/$tag/example.env" \
        || { err "Download failed"; rm -f "$IMMICH_DIR/.env"; pause; return; }

    local dbpw; dbpw=$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-24)
    set_env UPLOAD_LOCATION  "$LIB_MOUNT"
    set_env DB_DATA_LOCATION "$DB_DIR"
    set_env TZ               "$TZ_SET"
    set_env IMMICH_VERSION   "$tag"
    set_env DB_PASSWORD      "$dbpw"
    chmod 600 "$IMMICH_DIR/.env"
    ok ".env written (version pinned to ${tag}, DB on local disk, photos on NFS)"

    info "Pulling images (this takes a few minutes)..."
    compose pull || { err "Pull failed"; pause; return; }
    compose up -d || { err "Start failed"; pause; return; }
    echo
    ok "Immich is starting. Give it ~1 minute, then open:"
    echo "     ${W}http://$(vm_ip):2283${N}   (first visit = create the admin account)"
    pause
}

# =============================================================================
# 4) Status
# =============================================================================
status() {
    echo
    echo "${W}--- Library mount ---${N}"
    info "Configured: ${NFS_SERVER}:${NFS_EXPORT} -> ${LIB_MOUNT}"
    if mountpoint -q "$LIB_MOUNT"; then
        ok "$(findmnt -no SOURCE "$LIB_MOUNT") on $LIB_MOUNT"
        df -h "$LIB_MOUNT" | tail -1 | awk '{print "       size "$2", used "$3", free "$4" ("$5")"}'
    else
        err "$LIB_MOUNT NOT mounted"
    fi
    echo; echo "${W}--- Docker ---${N}"
    if command -v docker >/dev/null; then
        ok "$(docker --version)"
        local held; held=$(apt-mark showhold | grep -c docker || true)
        [[ $held -gt 0 ]] && info "Docker packages held ($held) — updates only when you choose" \
                          || warn "Docker packages NOT held — 'apt upgrade' will update Docker"
    else
        err "Docker not installed"
    fi
    echo; echo "${W}--- Immich ---${N}"
    if [[ -f "$IMMICH_DIR/.env" ]]; then
        info "Pinned version: ${W}$(get_env IMMICH_VERSION)${N}"
        compose ps --format "table {{.Name}}\t{{.Status}}"
        echo "     Web: ${W}http://$(vm_ip):2283${N}"
    else
        warn "Immich not installed yet"
    fi
    pause
}

# =============================================================================
# 5) Update Immich (controlled)
# =============================================================================
update_immich() {
    echo
    [[ -f "$IMMICH_DIR/.env" ]] || { err "Immich not installed."; pause; return; }
    local cur tag; cur=$(get_env IMMICH_VERSION); tag=$(latest_tag)
    [[ -n "$tag" ]] || { err "Could not reach GitHub."; pause; return; }
    info "Installed: ${W}${cur}${N}    Latest: ${W}${tag}${N}"
    if [[ "$cur" == "$tag" ]]; then ok "Already up to date."; pause; return; fi

    echo
    warn "Before updating:"
    echo "  ${Y}1.${N} Read the release notes — look for 'breaking changes':"
    echo "     ${C}https://github.com/immich-app/immich/releases${N}"
    echo "     (if you skip several versions, read the notes for each one)"
    echo "  ${Y}2.${N} Back up this VM in Proxmox/PBS, so you can roll back."
    echo
    local a; read -rp "${Y}Type 'update' to continue: ${N}" a
    [[ "$a" == "update" ]] || { info "Cancelled."; pause; return; }

    local ts; ts=$(date +%Y%m%d-%H%M%S)
    cp "$IMMICH_DIR/.env" "$IMMICH_DIR/.env.bak-$ts"
    cp "$IMMICH_DIR/docker-compose.yml" "$IMMICH_DIR/docker-compose.yml.bak-$ts"
    ok "Backed up .env and docker-compose.yml (*.bak-$ts)"

    curl -fsSL -o "$IMMICH_DIR/docker-compose.yml.new" "$GH_DL/$tag/docker-compose.yml" \
        || { err "Download failed — nothing changed."; pause; return; }
    mv "$IMMICH_DIR/docker-compose.yml.new" "$IMMICH_DIR/docker-compose.yml"
    set_env IMMICH_VERSION "$tag"

    info "Pulling ${tag}..."
    if compose pull && compose up -d; then
        docker image prune -f >/dev/null
        ok "Updated to ${tag}."
    else
        err "Update failed. Rolling back files to ${cur}..."
        cp "$IMMICH_DIR/.env.bak-$ts" "$IMMICH_DIR/.env"
        cp "$IMMICH_DIR/docker-compose.yml.bak-$ts" "$IMMICH_DIR/docker-compose.yml"
        compose up -d
        warn "If Immich still misbehaves: restore the VM backup from PBS."
    fi
    pause
}

# =============================================================================
# 6) Logs / 7) Docker hold toggle / 8) Start-stop
# =============================================================================
logs() { echo; compose logs --tail=60 immich-server; pause; }

docker_hold() {
    echo
    if apt-mark showhold | grep -q '^docker-ce$'; then
        info "Docker is HELD (not updated by apt upgrade)."
        if confirm "Release hold and update Docker now?"; then
            warn "Back up the VM first if you haven't."
            apt-mark unhold docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-buildx-plugin >/dev/null
            apt-get update -q && apt-get install -y -q --only-upgrade docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-buildx-plugin
            apt-mark hold docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-buildx-plugin >/dev/null
            ok "Docker updated to $(docker --version) and held again."
            compose ps --format "table {{.Name}}\t{{.Status}}"
        fi
    else
        warn "Docker is NOT held."
        confirm "Hold Docker packages now?" && \
            apt-mark hold docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-buildx-plugin >/dev/null && ok "Held."
    fi
    pause
}

startstop() {
    echo
    echo "  ${C}1${N}) Start   ${C}2${N}) Stop   ${C}3${N}) Restart"
    local c; read -rp "Choice: " c
    case "$c" in
        1) compose up -d ;;
        2) compose stop ;;
        3) compose restart ;;
    esac
    pause
}

# =============================================================================
# Menu
# =============================================================================
menu() {
    while true; do
        clear
        echo "${C}=====================================================${N}"
        echo "${W}  Immich setup  ${D}— Debian VM $(hostname) / $(vm_ip)${N}"
        echo "${C}=====================================================${N}"
        local mnt="${R}not mounted${N}"; mountpoint -q "$LIB_MOUNT" && mnt="${G}mounted${N}"
        echo "  ${D}Share:${N} ${NFS_SERVER}:${NFS_EXPORT}"
        echo "  ${D}Mount:${N} ${LIB_MOUNT} (${mnt})"
        echo "  ${D}Immich:${N} ${IMMICH_DIR}   ${D}DB:${N} ${DB_DIR}"
        echo "${C}-----------------------------------------------------${N}"
        echo "  ${Y}S${N}) Settings (Synology IP, share path, mount point...)"
        echo "  ${G}1${N}) Install base packages + Docker"
        echo "  ${G}2${N}) Set up NFS photo library (Synology)"
        echo "  ${G}3${N}) Install Immich"
        echo "  ${C}4${N}) Status"
        echo "  ${C}5${N}) Update Immich (controlled)"
        echo "  ${C}6${N}) Show Immich logs"
        echo "  ${C}7${N}) Docker update hold / update Docker"
        echo "  ${C}8${N}) Start / stop / restart Immich"
        echo "  ${R}0${N}) Exit"
        echo "${C}-----------------------------------------------------${N}"
        local c; read -rp "Choice: " c
        case "$c" in
            s|S) settings_menu ;;
            1) install_docker ;;
            2) setup_nfs ;;
            3) install_immich ;;
            4) status ;;
            5) update_immich ;;
            6) logs ;;
            7) docker_hold ;;
            8) startstop ;;
            0) echo; exit 0 ;;
        esac
    done
}

need_root
if [[ ! -f "$CONF" ]]; then
    clear
    info "First run: check the settings (Synology IP, share path, mount point) before installing."
    pause
    settings_menu
fi
menu
