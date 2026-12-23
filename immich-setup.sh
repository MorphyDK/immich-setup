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
GH_LATEST="https://github.com/immich-app/immich/releases/latest"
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
    t=$(curl -fsSL -m 20 "$GH_API" 2>/dev/null | grep -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/.*"([^"]*)"$/\1/')
    # the API has an hourly limit per IP address; the web page redirects to the same tag
    [[ -n "$t" ]] || t=$(curl -fsSLI -m 20 -o /dev/null -w '%{url_effective}' "$GH_LATEST" 2>/dev/null | sed 's|.*/||')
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

    # a new install gets a new password, which an existing database would reject
    if [[ -n "$(ls -A "$DB_DIR" 2>/dev/null)" ]]; then
        err "$DB_DIR is not empty. It may hold the database of an earlier install."
        info "Move that folder away, or choose another database folder in S) Settings."; pause; return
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
    compose pull || { err "Pull failed. Run menu 3 again."; rm -f "$IMMICH_DIR/.env" "$IMMICH_DIR/docker-compose.yml"; pause; return; }
    compose up -d || { err "Start failed. Look at the logs (menu 6), then start again with menu 8."; pause; return; }
    info "Waiting for Immich to answer..."
    wait_immich "$tag" 10 || { pause; return; }
    ok "Immich ${tag} is running. Open:"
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
        info "Database: PostgreSQL $(db_disk_major) in $(db_dir)"
        [[ "$(db_image "$IMMICH_DIR/docker-compose.yml")" == *-upgrade* ]] && \
            warn "The database runs on the temporary '-upgrade' image. Menu 5 can switch it."
        [[ -f "$(update_marker)" ]] && err "An update was interrupted. Choose menu 5."
        compose ps --format "table {{.Name}}\t{{.Status}}"
        echo "     Web: ${W}http://$(vm_ip):2283${N}"
    else
        warn "Immich not installed yet"
    fi
    pause
}

# =============================================================================
# 5) Update Immich (controlled)
#
#  A new Immich release can bring a new PostgreSQL major version (v4 went from
#  14 to 19). PostgreSQL never converts old data by itself, so the update:
#    - compares the database on disk with the database image in the new release
#    - stops Immich and copies the database folder before anything touches it
#    - converts the database with Immich's own "-upgrade" image when needed
#    - reports success only when the new version really answers
#    - can put the files AND the database back if something fails
# =============================================================================
DB_IMAGE_RE='ghcr\.io/immich-app/postgres:'

db_dir() { # database folder as Docker Compose sees it (.env wins over settings)
    local d; d=$(get_env DB_DATA_LOCATION); d="${d:-$DB_DIR}"
    d="${d%\"}"; d="${d#\"}"
    [[ "$d" == /* ]] || d="$IMMICH_DIR/${d#./}"
    echo "${d%/}"
}

db_disk_major() { # PostgreSQL major version of the data on disk ("" = none)
    # PostgreSQL 18+ keeps its data in a subfolder (postgres/19), older versions
    # directly in the database folder. The subfolder is the one in use.
    local d f best=""; d=$(db_dir)
    for f in "$d"/[0-9][0-9]/PG_VERSION; do
        [[ -s "$f" ]] && best=$(<"$f")
    done
    [[ -z "$best" && -s "$d/PG_VERSION" ]] && best=$(<"$d/PG_VERSION")
    echo "$best"
}

db_image() { # db_image FILE -> the Immich database image in a compose file
    grep -E "^[[:space:]]*image:[[:space:]]*[\"']?${DB_IMAGE_RE}" "$1" 2>/dev/null \
        | head -1 | sed -E "s/^[[:space:]]*image:[[:space:]]*//; s/[\"']//g; s/[[:space:]].*//"
}

db_image_major() { db_image "$1" | sed -nE 's/^[^:]*:([0-9]+)-.*/\1/p'; }

plain_db_image()   { sed -E "s#(${DB_IMAGE_RE}[^@[:space:]\"']*)-upgrade(@sha256:[0-9a-f]+)?#\1#" "$1"; }
upgrade_db_image() { sed -E "s#(${DB_IMAGE_RE}[^@[:space:]\"']*)(@sha256:[0-9a-f]+)?#\1-upgrade#" "$1"; }

free_kb() { df -Pk "$1" | awk 'NR==2{print $4}'; }
gib()     { awk -v k="$1" 'BEGIN{printf "%.1f GiB", k/1048576}'; }

crash_looping() { # crash_looping SERVICE MAX -> 0 if it restarted MAX times or more
    local id n; id=$(compose ps -aq "$1" 2>/dev/null | head -1)
    [[ -n "$id" ]] || return 1
    n=$(docker inspect -f '{{.RestartCount}}' "$id" 2>/dev/null)
    [[ "${n:-0}" -ge "$2" ]]
}

wait_db() { # wait_db MAJOR MINUTES -> 0 when that PostgreSQL version answers
    local end=$((SECONDS + $2 * 60)) user db v
    user=$(get_env DB_USERNAME); db=$(get_env DB_DATABASE_NAME)
    while (( SECONDS < end )); do
        v=$(compose exec -T database psql -U "${user:-postgres}" -d "${db:-immich}" -Atc 'show server_version_num' 2>/dev/null </dev/null)
        [[ "$v" =~ ^[0-9]+$ && $((v / 10000)) -eq "$1" ]] && { echo; return 0; }
        crash_looping database 3 && break
        printf '.'; sleep 3
    done
    echo; err "The database did not come up as PostgreSQL $1. Last log lines:"
    compose logs --no-log-prefix --tail=20 database
    return 1
}

wait_immich() { # wait_immich TAG MINUTES -> 0 when the web server answers as TAG
    local end=$((SECONDS + $2 * 60)) addr json v
    while (( SECONDS < end )); do
        addr=$(compose port immich-server 2283 2>/dev/null | head -1 | sed -E 's/^(0\.0\.0\.0|\[::\]):/127.0.0.1:/')
        json=""
        [[ -n "$addr" ]] && json=$(curl -fsS -m 5 --noproxy '*' "http://$addr/api/server/version" 2>/dev/null)
        if [[ -n "$json" ]]; then
            v=$(for k in major minor patch; do
                    grep -oE "\"$k\"[[:space:]]*:[[:space:]]*[0-9]+" <<<"$json" | grep -oE '[0-9]+$'
                done | paste -sd.)
            # a tag like "v4" or "release" has no exact version to compare with
            if [[ "v$v" == "$1" || ! "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then echo; return 0; fi
        fi
        crash_looping immich-server 5 && break
        printf '.'; sleep 3
    done
    echo; err "Immich ${1} did not start correctly. Last log lines:"
    compose logs --no-log-prefix --tail=20 immich-server
    return 1
}

update_marker() { echo "$IMMICH_DIR/.update-in-progress"; }

rollback_update() { # put back the files and database from before the update
    local ts old new d bk
    read -r ts old new < "$(update_marker)" || return 1
    d=$(db_dir); bk="$d-backup-$ts"
    info "Rolling back from ${new} to ${old}..."
    compose down -t 60 || { err "Could not stop the containers. Nothing was rolled back."; return 1; }
    # The database is only ever changed after a complete copy exists, so no
    # copy means it is still untouched.
    if [[ -d "$bk" ]]; then
        if mountpoint -q "$d"; then
            find "$d" -mindepth 1 -maxdepth 1 ! -name lost+found -exec rm -rf {} + && cp -a "$bk/." "$d/"
        else
            mv "$d" "$d-failed-$ts" && mv "$bk" "$d"
        fi || { err "Could not put the database back. The copy is in $bk, do not delete it."; return 1; }
        ok "Database restored to the state before the update."
    else
        rm -rf "$bk.partial"
    fi
    cp "$IMMICH_DIR/.env.bak-$ts" "$IMMICH_DIR/.env" \
        && cp "$IMMICH_DIR/docker-compose.yml.bak-$ts" "$IMMICH_DIR/docker-compose.yml" \
        || { err "Could not restore .env / docker-compose.yml (*.bak-$ts)."; return 1; }
    rm -f "$(update_marker)"
    if compose up -d && wait_immich "$old" 10; then
        ok "Rolled back. Immich ${old} is running again."
    else
        err "The files are back, but Immich ${old} does not answer. Restore the VM backup from PBS."
        return 1
    fi
}

update_failed() {
    echo; err "$1"
    warn "Rolling back restores the files and the database from just before the update."
    if confirm "Roll back now?"; then
        rollback_update
    else
        info "Left as it is. Choose menu 5 again to roll back later."
    fi
    pause
}

finish_db_image() { # the -upgrade image is only for converting; go back to the normal one
    local f="$IMMICH_DIR/docker-compose.yml" major bak
    major=$(db_image_major "$f")
    warn "The database still runs on Immich's temporary '-upgrade' image."
    confirm "Switch to the normal image now (restarts Immich briefly)?" || return 0
    bak="$f.bak-$(date +%Y%m%d-%H%M%S)"
    cp "$f" "$bak" && plain_db_image "$bak" > "$f"
    if compose pull database && compose up -d && wait_db "$major" 5 && wait_immich "$(get_env IMMICH_VERSION)" 10; then
        ok "The database now uses $(db_image "$f")"
    else
        err "That did not work. Putting the previous docker-compose.yml back."
        cp "$bak" "$f"; compose up -d
    fi
}

update_immich() {
    echo
    immich_installed || { err "Immich not installed."; pause; return; }
    if [[ -f "$(update_marker)" ]]; then
        local new; read -r _ _ new < "$(update_marker)"
        info "The previous update (to ${new}) did not finish. Checking whether Immich ${new} works anyway..."
        if [[ "$(db_image "$IMMICH_DIR/docker-compose.yml")" != *-upgrade* ]] && wait_immich "$new" 1; then
            rm -f "$(update_marker)"
            ok "Immich ${new} works, so the update is complete."; pause; return
        fi
        update_failed "The previous update was interrupted and never finished."; return
    fi
    mountpoint -q "$LIB_MOUNT" || { err "$LIB_MOUNT is not mounted. Fix that first (menu 2)."; pause; return; }

    local f="$IMMICH_DIR/docker-compose.yml" cur tag have want
    cur=$(get_env IMMICH_VERSION); tag=$(latest_tag)
    [[ -n "$tag" ]] || { err "Could not reach GitHub."; pause; return; }
    info "Installed: ${W}${cur}${N}    Latest: ${W}${tag}${N}"
    have=$(db_disk_major)
    if [[ "$cur" == "$tag" ]]; then
        want=$(db_image_major "$f")
        if [[ -n "$have" && -n "$want" && "$have" -lt "$want" ]]; then
            warn "Immich is at ${tag}, but the database was never converted (PostgreSQL ${have}, needs ${want})."
        else
            ok "Already up to date."
            [[ "$(db_image "$f")" == *-upgrade* && "$have" == "$want" ]] && finish_db_image
            pause; return
        fi
    elif [[ "$cur" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && "$(printf '%s\n' "$cur" "$tag" | sort -V | tail -1)" == "$cur" ]]; then
        warn "The installed version is newer than the latest release. Nothing to do."; pause; return
    fi

    # --- check everything while Immich is still running ---
    local work; work=$(mktemp -d) || { err "mktemp failed"; pause; return; }
    curl -fsSL -o "$work/new.yml" "$GH_DL/$tag/docker-compose.yml" \
        || { err "Download failed. Nothing changed."; rm -rf "$work"; pause; return; }
    want=$(db_image_major "$work/new.yml")
    if [[ -z "$have" || -z "$want" ]]; then
        err "Could not compare database versions (on disk: '${have:-none found}' in $(db_dir), new release: '${want:-unknown}')."
        err "Nothing changed. Follow Immich's own release notes for this update."
        rm -rf "$work"; pause; return
    fi
    if [[ "$have" -gt "$want" ]]; then
        err "The database is PostgreSQL ${have}, but ${tag} uses ${want}. It cannot be downgraded. Nothing changed."
        rm -rf "$work"; pause; return
    fi
    local convert=0 d; d=$(db_dir)
    if [[ "$have" -lt "$want" ]]; then
        convert=1
        if [[ -n "$(ls -A "$d/$have.bak" 2>/dev/null)" ]]; then
            err "$d/$have.bak is left from an earlier conversion and blocks a new one. Move it away first. Nothing changed."
            rm -rf "$work"; pause; return
        fi
    fi
    # local edits in docker-compose.yml are replaced by the new release's file
    if [[ "$cur" != "$tag" ]] && curl -fsSL -o "$work/old.yml" "$GH_DL/$cur/docker-compose.yml" 2>/dev/null \
        && ! diff -q "$work/old.yml" <(plain_db_image "$f") >/dev/null; then
        echo; warn "docker-compose.yml has been edited. The update replaces it, so these changes are lost:"
        diff "$work/old.yml" <(plain_db_image "$f") | grep '^[<>]' | sed 's/^/     /'
        info "Put your own changes in $IMMICH_DIR/docker-compose.override.yml instead; updates leave that file alone."
    fi

    echo
    warn "Before updating:"
    echo "  ${Y}1.${N} Read the release notes — look for 'breaking changes':"
    echo "     ${C}https://github.com/immich-app/immich/releases${N}"
    echo "     (if you skip several versions, read the notes for each one)"
    [[ "$cur" != "$tag" && "${cur%%.*}" != "${tag%%.*}" ]] && \
    echo "     ${R}This is a major version change (${cur} -> ${tag}).${N}"
    echo "  ${Y}2.${N} Back up this VM in Proxmox/PBS, so you can roll back."
    if [[ $convert -eq 1 ]]; then
        echo
        info "The database will also be converted: ${W}PostgreSQL ${have} -> ${want}${N} (handled automatically)."
    fi
    info "Immich is offline while the database is copied$([[ $convert -eq 1 ]] && echo " and converted")."
    echo
    local a; read -rp "${Y}Type 'update' to continue: ${N}" a
    [[ "$a" == "update" ]] || { info "Cancelled."; rm -rf "$work"; pause; return; }

    # --- download the images while Immich is still running ---
    info "Pulling ${tag}..."
    upgrade_db_image "$work/new.yml" > "$work/upgrade.yml"
    local files=("$work/new.yml") y; [[ $convert -eq 1 ]] && files+=("$work/upgrade.yml")
    for y in "${files[@]}"; do
        (cd "$IMMICH_DIR" && IMMICH_VERSION="$tag" docker compose --project-directory "$IMMICH_DIR" -f "$y" pull) \
            || { err "Pull failed. Nothing changed, Immich ${cur} is still running."; rm -rf "$work"; pause; return; }
    done
    local old_images; old_images=$(compose config --images 2>/dev/null | sort -u)

    local size need p; size=$(du -sk "$d" | awk '{print $1}')
    need=$((size * (1 + convert) + 2097152))   # copy + converted database + 2 GiB spare
    for p in "$d" "$(dirname "$d")"; do
        if [[ $(free_kb "$p") -lt $need ]]; then
            err "Not enough disk space at $p: $(gib "$(free_kb "$p")") free, $(gib "$need") needed. Nothing changed."
            info "Menu 9 can delete old database copies."
            rm -rf "$work"; pause; return
        fi
    done

    # --- from here Immich is offline, and the marker makes a rollback possible ---
    local ts bk; ts=$(date +%Y%m%d-%H%M%S); bk="$d-backup-$ts"
    cp "$IMMICH_DIR/.env" "$IMMICH_DIR/.env.bak-$ts" && cp "$f" "$f.bak-$ts" \
        && echo "$ts $cur $tag" > "$(update_marker)" \
        || { err "Could not back up .env and docker-compose.yml. Nothing changed."; rm -f "$(update_marker)"; rm -rf "$work"; pause; return; }
    ok "Backed up .env and docker-compose.yml (*.bak-$ts)"

    info "Stopping Immich and copying the database ($(gib "$size"))..."
    if ! compose down -t 60 || ! cp -a "$d" "$bk.partial" || ! mv "$bk.partial" "$bk"; then
        rm -rf "$work"; update_failed "Could not stop Immich or copy the database."; return
    fi
    ok "Database copied to $bk"

    set_env IMMICH_VERSION "$tag"
    if [[ $convert -eq 1 ]]; then
        info "Converting the database from PostgreSQL ${have} to ${want}. Do not interrupt this..."
        cp "$work/upgrade.yml" "$f"
        if ! compose up -d database || ! wait_db "$want" 120 || [[ "$(db_disk_major)" != "$want" ]]; then
            rm -rf "$work"; update_failed "The database conversion failed."; return
        fi
        ok "Database converted to PostgreSQL ${want}."
    fi
    cp "$work/new.yml" "$f"; rm -rf "$work"

    info "Starting Immich ${tag} (the first start can take several minutes)..."
    if ! compose up -d || ! wait_db "$want" 10 || ! wait_immich "$tag" 30; then
        update_failed "The update to ${tag} did not work."; return
    fi
    rm -f "$(update_marker)"

    # remove the previous version's images, but nothing else on this machine
    local img new_images; new_images=$(compose config --images 2>/dev/null | sort -u)
    if [[ -n "$new_images" ]]; then
        [[ $convert -eq 1 ]] && old_images+=$'\n'"$(db_image "$f" | sed 's/@.*//')-upgrade"
        while read -r img; do
            [[ -n "$img" ]] && ! grep -qxF "$img" <<<"$new_images" && docker rmi "$img" >/dev/null 2>&1
        done <<<"$old_images"
    fi
    echo
    ok "Updated to ${tag}, and Immich answers. Database: PostgreSQL ${want}."
    compose ps --format "table {{.Name}}\t{{.Status}}"
    info "The old database is kept in $bk"
    info "Check your photos for a few days, then free the space with menu 9."
    pause
}

# =============================================================================
# 9) Delete old database copies
# =============================================================================
cleanup_db_copies() {
    echo
    immich_installed || { err "Immich not installed."; pause; return; }
    [[ -f "$(update_marker)" ]] && { err "An update is unfinished. Choose menu 5 first."; pause; return; }
    local d p a list=(); d=$(db_dir)
    for p in "$d"-backup-[0-9]* "$d"-failed-[0-9]* "$d"/[0-9][0-9].bak; do
        [[ -d "$p" ]] && list+=("$p")
    done
    [[ ${#list[@]} -gt 0 ]] || { ok "No old database copies found."; pause; return; }
    info "Old database copies made by updates:"
    du -sh "${list[@]}" | sed 's/^/     /'
    echo
    info "Checking that Immich works without them..."
    wait_immich "$(get_env IMMICH_VERSION)" 1 || { err "Immich does not answer, so nothing is deleted."; pause; return; }
    warn "This cannot be undone. Open Immich and check your photos first."
    read -rp "${Y}Type 'delete' to delete ALL the folders above: ${N}" a
    if [[ "$a" == "delete" ]]; then
        rm -rf "${list[@]}" && ok "Deleted."
    else
        info "Cancelled."
    fi
    pause
}

# =============================================================================
# 6) Logs / 7) Docker hold toggle / 8) Start-stop
# =============================================================================
logs() { echo; compose logs --tail=60 immich-server; pause; }

docker_hold() {
    echo
    if grep -q '^docker-ce$' < <(apt-mark showhold); then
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
        # a plain 'restart' ignores changes in .env, so recreate the containers
        3) compose up -d --force-recreate ;;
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
        echo "  ${C}9${N}) Delete old database copies"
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
            9) cleanup_db_copies ;;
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
