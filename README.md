![immich-setup](banner.svg)

# immich-setup

An interactive, menu-driven Bash script that installs and maintains
[Immich](https://immich.app) (self-hosted photo and video backup) with Docker
Compose on a Debian 13 VM, with the photo library on a Synology NAS over NFS.

The goal is a setup that is boring to run: nothing updates unless you choose
to, and Immich can never accidentally write photos to the VM's local disk.

## What it does

- **Docker from Docker's official apt repository**, with the option to *hold*
  the packages so `apt upgrade` never updates Docker behind your back.
- **Photo library on Synology via NFS**, mounted through `/etc/fstab`
  (`_netdev,nofail,hard`). A test mount and write test run before anything is
  written to fstab, and fstab is backed up first.
- **Docker waits for the library** (`RequiresMountsFor=` systemd drop-in), so
  containers never start on an empty mount point.
- **Boot waits for the network**: Debian's installer writes
  `allow-hotplug <nic>`, which lets boot continue before the network is up and
  makes the NFS mount fail. The script switches it to `auto <nic>` (backup kept).
- **Postgres on the VM's local disk**, never on NFS.
- **Immich version pinned** in `.env` (`IMMICH_VERSION=vX.Y.Z`), with a random
  database password generated at install.
- **Controlled updates** from the menu: shows installed vs. latest version,
  reminds you to read the release notes and take a VM backup, backs up `.env`
  and `docker-compose.yml`, and rolls the files back if the update fails.

## Requirements

- A **Debian 13 (trixie)** VM, e.g. on Proxmox VE (the script also installs
  `qemu-guest-agent`). Run the script as **root**.
- A **Synology NAS** (or any NFS server) with:
  - a shared folder for the library, e.g. `immich`
  - NFS enabled: *Control Panel > File Services > NFS*
  - an NFS permission rule on the shared folder: *Hostname/IP = the VM's IP,
    Read/Write, Squash = **No mapping***
- Internet access to `download.docker.com`, `github.com`, `ghcr.io` and
  `hf.co` / `huggingface.co` (see Troubleshooting).

## Quick start

```bash
su -        # or: sudo -i
curl -fsSLO https://raw.githubusercontent.com/MorphyDK/immich-setup/main/immich-setup.sh
bash immich-setup.sh
```

On first run the Settings menu opens. Set your Synology IP and share path
(the script can list the NFS shares the NAS offers), then run menu items
**1 → 2 → 3** in order. Afterwards open `http://<vm-ip>:2283` and create the
admin account.

Settings are saved to `/etc/immich-setup.conf`.

## Menu

| Key | Action |
|-----|--------|
| S | Settings: Synology IP, share path, mount point, Immich/DB folders, time zone |
| 1 | Install base packages + Docker (optionally hold Docker packages) |
| 2 | Set up the NFS photo library (test mount, fstab, network fix, Docker dependency) |
| 3 | Install Immich (latest release, version pinned) |
| 4 | Status: mount, Docker hold state, pinned version, containers |
| 5 | Update Immich (controlled, with backup and rollback of config files) |
| 6 | Show Immich server logs |
| 7 | Docker hold on/off, or update Docker now and hold it again |
| 8 | Start / stop / restart Immich |
| 0 | Exit |

Default paths:

| What | Path |
|------|------|
| Library mount | `/mnt/immich-library` |
| Compose + `.env` | `/opt/immich` |
| Postgres data | `/opt/immich/postgres` |

## Troubleshooting

### Smart Search / face models fail to download ("Connection refused")

Immich's machine-learning container downloads models from Hugging Face. If you
use **Pi-hole, AdGuard Home or another DNS blocker**, the CDN host (e.g.
`us.aws.cdn.hf.co`) may be blocked, and the download fails with
`Connection refused`.

Fix: allow `hf.co` including subdomains. In Pi-hole, add a regex allow rule:

```
(^|\.)hf\.co$
```

Optionally, if downloads still fail, disable Hugging Face's Xet transfer
backend by adding this to `/opt/immich/.env` and restarting Immich (menu 8):

```
HF_HUB_DISABLE_XET=1
```

### NFS mount fails or is read-only

- Check that NFS is enabled on the Synology and the share path is correct
  (menu S → 2 lists the available shares).
- The NFS permission rule must match the VM's IP, be Read/Write, and use
  **Squash = No mapping**.

### Immich doesn't start after a reboot

Check `findmnt /mnt/immich-library`. Docker deliberately won't start until
the library is mounted. Run menu 4 for an overview.

## Backups

A VM backup (e.g. Proxmox Backup Server) covers the VM disk: the Immich
config and the Postgres database. **It does not cover your photos**, which
live on the NAS. Back up the Synology shared folder separately (e.g. Hyper
Backup, Snapshot Replication, or an off-site copy). Immich's own database
dumps are written to `<library>/backups`, i.e. also on the NAS.

Always take a VM backup before updating Immich or Docker.

## Disclaimer

Use at your own risk. Read the script before running it as root.

## License

[MIT](LICENSE)
