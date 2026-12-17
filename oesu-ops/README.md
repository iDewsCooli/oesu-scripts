# oesu-ops: the OESU Linux ops server, built from scratch

An unattended Ubuntu Server 24.04 LTS install that turns a bare machine into the OESU ops host: Docker, the OESU Vault backup worker, firewall, SSH keys only, automatic security updates, and the QNAP mount. JeffStation stays the standby (see `../oesu-vault/gws-backup/Install-VaultStandby.ps1`).

Status: the seed builds and passes Canonical's autoinstall schema check, and both scripts pass a syntax check. It has **not yet been installed on hardware**, so the first install is the real test.

## What you need

- The target machine. **Its largest disk is wiped.** The backup working copy goes on the QNAP or a second disk, not the OS disk.
- A USB stick with the stock **Ubuntu Server 24.04 LTS** ISO, written with Rufus or balenaEtcher. Download it from ubuntu.com/download/server and check the SHA256 against the page.
- A second small USB stick formatted **FAT32 with the volume label `CIDATA`**. This is the seed.
- A DHCP reservation for the new server on the central office FortiGate. Note the address.
- Your SSH public key from JeffStation (`type %USERPROFILE%\.ssh\id_ed25519.pub`; create one with `ssh-keygen -t ed25519` if it doesn't exist).

## 1. Build the seed (on JeffStation, in WSL or Git Bash)

```bash
cd oesu-ops/autoinstall
cp settings.example.env settings.env
openssl passwd -6            # type the console password; paste the $6$... result into settings.env
nano settings.env            # SSH key, tech subnet, QNAP export
./build-seed.sh
```

Copy `out/cidata/user-data` and `out/cidata/meta-data` to the root of the CIDATA stick. Delete `out/` afterward, because it holds the password hash. Put the plain console password in IT Glue.

## 2. Install

1. Plug in both sticks and boot from the Ubuntu stick (F12, F11 or Esc at power-on, depending on the vendor).
2. The installer finds the CIDATA seed and asks **"Continue with autoinstall?"**. Type `yes`. This is the last chance to back out before the disk is wiped.
3. It installs, applies updates and reboots, which takes about 15 to 30 minutes. Remove both sticks when it reboots.
4. On first boot, the bootstrap installs Docker, sets the firewall and SSH, mounts the QNAP, clones this repo and builds the backup image. Watch it with `sudo tail -f /var/log/oesu-ops-bootstrap.log`.

## 3. After first boot

```bash
ssh oesuadmin@<server-ip>
sudo cat /var/log/oesu-ops-bootstrap.log | tail -20     # health summary at the end
```

- If the repo clone failed because the repo is private, clone it with a read-only GitHub token, then rerun `sudo /usr/local/sbin/oesu-ops-bootstrap.sh`. The script is safe to rerun at any time.
- Copy the secrets into `/srv/oesu-vault/secrets` (owner 10001, mode 600) and fill in `/opt/oesu-vault/oesu-vault/gws-backup/config.yaml`.
- Continue with the OESU Vault README from step 3 (Backblaze bucket, kopia repository, pilot run). The nightly timer is installed but **off** until you turn it on after the pilot.

## QNAP NFS export (TS-832X)

In Control Panel, Shared Folders, create `oesu-vault`. Turn on NFS v4 and grant read/write access to the server's IP only, and to JeffStation's IP for the standby, with **squash: no**. The containers write as UID 10001.

Turn off myQNAPcloud, UPnP and any port forwards on the QNAP. Disable the default `admin` account.

## What the host looks like

| Item | Setting |
|---|---|
| OS | Ubuntu Server 24.04 LTS minimal, LVM on the whole OS disk |
| Login | `oesuadmin`: SSH keys only, no root SSH, console password in IT Glue |
| Firewall | ufw denies all inbound except SSH from `TECH_SUBNETS` |
| Updates | daily security updates, **no automatic reboot** (a backup may be running); reboot by hand in a quiet window |
| Docker | Docker's own repo, log rotation, live-restore; the admin is not in the `docker` group, so use `sudo docker` |
| Paths | code `/opt/oesu-vault`, data `/srv/oesu-vault` (QNAP NFS at `/srv/oesu-vault/data`) |
| Later | `keepalived` is installed but off, ready for the shared n8n address when n8n moves here |
