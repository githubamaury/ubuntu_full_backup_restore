# ubuntu-backup-restore

Two Bash scripts to move to a clean Ubuntu Desktop install and get your apps, settings and data back.

- **`backup.sh`** runs on your working system and saves everything to another disk.
- **`restore.sh`** runs on the fresh install and puts it back.

It isn't a disk image. You get a clean system, so a failing or messy disk isn't copied along.

## What is saved

- Installed apps: apt, snap, Flatpak, and apps you installed from a downloaded `.deb`
- `/etc`, `/home`, `/root`, `/opt`, `/srv`, `/usr/local` and most of `/var`
- Docker images, containers and volumes

`restore.sh` puts back the apps, the home folders, Docker, and the settings and data of common services: SSH, Samba, Apache, nginx, NetworkManager, cron, PostgreSQL, MySQL, Redis, libvirt, CrowdSec, fail2ban, iSCSI targets and more. It does **not** overwrite all of `/etc` or `/var`. The full old copy stays in the backup.

## What is not saved

- Files on other disks, including Docker folders mounted from there
- VM disks outside the folders above
- The disk layout: partitions, RAID, LVM and encryption

## Use

You need a second disk for the backup, formatted with a Linux file system such as ext4 (not NTFS or exFAT).

**1. Back up**

```bash
sudo apt install rsync dpkg-repack
nano backup.conf          # set TARGET to the mount point of the backup disk
sudo bash backup.sh
```

Docker and databases stop while `/var` is copied, then start again. Run it again whenever you like: only changes are copied, and replaced files are kept in `older-versions`.

**2. Install Ubuntu**

Use the **same Ubuntu version and the same user name**. Disconnect your backup and data disks during the installation if you can.

**3. Restore**

Mount the backup disk, then:

```bash
sudo apt install rsync
sudo bash /path/to/ubuntu-backup/restore.sh
sudo reboot
sudo bash /path/to/ubuntu-backup/restore.sh --check
```

At the end it lists what it couldn't restore. `--check` changes nothing and shows disks, network, containers and failed services.

## Settings

All in `backup.conf`: apps to skip, extra folders to restore, how long to keep old versions, and a disk Docker must wait for.

## Good to know

- **The backup contains passwords, SSH keys and other secrets, and it isn't encrypted.** Only root can open the folder, but anyone who has the disk can read it. Use an encrypted disk.
- Ubuntu Pro has to be attached again after a restore: `sudo pro attach`.
- If a data disk uses RAID or LVM, install `mdadm` or `lvm2` and mount it before you restore.
- `restore.sh` refuses to run twice, because that would put old data back. `--again` overrides this.
- Try a restore on a spare disk or VM before you rely on it.

## Tested

The backup and restore cycle was tested between clean Ubuntu 24.04 systems without a desktop. The version these scripts are based on was used for a real reinstall of Ubuntu Desktop 26.04 with Docker, VMs, iSCSI and software RAID. Your system will differ, and there is no warranty.

Built with the help of Claude (AI).

## License

MIT
