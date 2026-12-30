#!/usr/bin/env bash
# Puts apps, settings, home folders and Docker data back after a normal Ubuntu
# Desktop install with the SAME Ubuntu version and user name as before.
#
#   1. Mount the disk that holds the backup.
#   2. sudo apt install -y rsync
#   3. sudo bash /path/to/ubuntu-backup/restore.sh
#   4. sudo reboot
#   5. sudo bash /path/to/ubuntu-backup/restore.sh --check    # changes nothing
#
# This script never partitions or formats a disk.
set -uo pipefail
B=$(cd "$(dirname "$0")" && pwd)
F=$B/files
SKIP_APPS=() EXTRA_ETC=() EXTRA_VARLIB=() DOCKER_WAITS_FOR=
# shellcheck source=/dev/null
[ ! -f "$B/backup.conf" ] || . "$B/backup.conf"
MARK=/var/lib/ubuntu-restore-done
LOG=/var/log/ubuntu-restore.log
TODO=()

# Kernel and boot loader come from the new install
SKIP=("${SKIP_APPS[@]}" 'linux-generic*' 'linux-image*' 'linux-headers*' 'linux-modules*' 'linux-main-modules*'
      'linux-tools*' 'grub*' 'shim*')

die()  { echo "ERROR: $*" >&2; exit 1; }
say()  { echo; echo "==> $*"; }
note() { TODO+=("$*"); echo "    NOTE: $*"; }
# shellcheck disable=SC2254  # the * in SKIP must work as a wildcard
skipped()   { local s; for s in "${SKIP[@]}"; do case $1 in $s) return 0 ;; esac; done; return 1; }
installed() { [ "$(dpkg-query -W -f '${db:Status-Status}' "$1" 2>/dev/null | head -c 9)" = installed ]; }

[ "$(id -u)" = 0 ] || die "run with sudo"
export LC_ALL=C.UTF-8 SYSTEMD_PAGER=cat PAGER=cat

# ---------- --check: look only ----------
if [ "${1:-}" = --check ]; then
  say "Disks"
  findmnt --real -o TARGET,SOURCE,FSTYPE,USE% | grep -v '/snap/'
  awk '$1 !~ /^#/ && $2 ~ /^\// {print $2}' /etc/fstab | while read -r m; do
    m=$(printf '%b' "$m"); mountpoint -q "$m" || echo "PROBLEM: $m is not mounted"
  done
  if grep -q '^md' /proc/mdstat 2>/dev/null; then grep -A1 '^md' /proc/mdstat; fi
  if command -v lvs >/dev/null; then lvs -o lv_name,vg_name,lv_size,cache_mode 2>/dev/null; fi
  say "Network"
  ip -br addr | grep -vE '^(veth|br-|vnet)'
  getent hosts ubuntu.com || echo "PROBLEM: no DNS"
  say "iSCSI"
  if command -v targetcli >/dev/null; then timeout 20 targetcli ls /iscsi </dev/null; fi
  say "Virtual machines"
  if command -v virsh >/dev/null; then virsh list --all </dev/null; fi
  say "Containers that are not running"
  if command -v docker >/dev/null; then docker ps -a --format '{{.Names}}: {{.Status}}' | grep -v ': Up' || echo none; fi
  say "Services that failed"
  systemctl --failed --no-pager --no-legend
  say "Swap"
  swapon --show
  exit 0
fi

[ -f "$B/COMPLETE" ] || die "no complete backup in $B"
[ ! -e "$MARK" ] || [ "${1:-}" = --again ] ||
  die "already restored here. --again repeats it and puts the OLD Docker and database data back"
command -v rsync >/dev/null || die "first run: sudo apt install rsync"
# keep the PC awake while this runs
if [ -z "${RESTORE_AWAKE:-}" ] && [ -d /run/systemd/system ] && command -v systemd-inhibit >/dev/null; then
  export RESTORE_AWAKE=1
  exec systemd-inhibit --what=sleep:idle --why="Restoring the system" bash "$B/${0##*/}" "$@"
fi
exec > >(tee -a "$LOG") 2>&1
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
. /etc/os-release
OLDVER=$(cat "$B/lists/ubuntu-version.txt")
[ "$VERSION_ID" = "$OLDVER" ] ||
  note "old system was Ubuntu $OLDVER, this is $VERSION_ID; some apps or databases may not carry over"
echo "Backup from: $(cat "$B/COMPLETE")"

# ---------- users ----------
say "Users"
while IFS=: read -r name _ uid _ gecos home shell; do
  [ "$uid" -ge 1000 ] && [ "$uid" -lt 60000 ] || continue
  if ! id "$name" >/dev/null 2>&1; then
    useradd -m -u "$uid" -U -c "$gecos" -d "$home" -s "$shell" "$name" &&
      note "user $name was created; set a password with: sudo passwd $name"
  elif [ "$(id -u "$name")" != "$uid" ]; then
    note "user $name has a different user ID than before ($(id -u "$name") instead of $uid); file ownership was adjusted"
  fi
done <"$F/etc/passwd"

# ---------- software sources ----------
say "Software sources"
mkdir -p /etc/apt/keyrings
# Ubuntu Pro sources only work with a login, which is not in the backup: leave them out
PRO=()
for f in "$F"/etc/apt/sources.list.d/*; do
  if [ -f "$f" ] && grep -q 'esm\.ubuntu\.com' "$f"; then PRO+=("--exclude=/${f##*/}"); fi
done
rsync -a --ignore-existing "${PRO[@]}" "$F/etc/apt/sources.list.d/" /etc/apt/sources.list.d/
for d in keyrings trusted.gpg.d preferences.d; do
  [ ! -d "$F/etc/apt/$d" ] || rsync -a --ignore-existing --exclude='ubuntu-pro-*' "$F/etc/apt/$d/" "/etc/apt/$d/"
done
[ ! -d "$F/usr/share/keyrings" ] || rsync -a --ignore-existing "$F/usr/share/keyrings/" /usr/share/keyrings/
if [ -f "$B/lists/architectures.txt" ]; then     # i386 for Steam and Wine
  while read -r a; do dpkg --add-architecture "$a"; done <"$B/lists/architectures.txt"
fi
apt-get update || note "a software source failed to update, see $LOG"

# apt-get install that never removes another app to make something fit
apt_in() {
  local rc
  apt-get install -y --no-remove -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    "$@" </dev/null 2>&1 | tee "$T/apt.out"
  rc=${PIPESTATUS[0]}
  if [ "$rc" != 0 ] && grep -qE 'esm\.ubuntu\.com.* 401 ' "$T/apt.out" && pro_off; then
    apt_in "$@"; return
  fi
  return "$rc"
}
pro_off() {  # Ubuntu Pro refuses downloads: carry on without it
  local f found=1
  for f in /etc/apt/sources.list.d/*; do
    if [ -f "$f" ] && grep -q 'esm\.ubuntu\.com' "$f"; then
      mkdir -p /root/esm-off && mv "$f" /root/esm-off/ && found=0
    fi
  done
  [ $found = 0 ] || return 1
  note "Ubuntu Pro refused downloads and was switched off; afterwards run: sudo pro detach; sudo pro attach"
  apt-get update
}
# Install a list. If that fails, split it in two until only the bad apps are left.
install_list() {
  local n=$#
  [ "$n" -gt 0 ] || return 0
  if [ "$n" = 1 ]; then echo "    installing $1"; else echo "    installing $n apps"; fi
  if apt_in "$@" >"$T/list.out"; then return 0; fi
  if [ "$n" = 1 ]; then
    note "could not install: $1"; grep -E '^(E|Error):' "$T/list.out" | tail -2 | sed 's/^/        /'
    return 0
  fi
  install_list "${@:1:n/2}"
  install_list "${@:n/2+1}"
}

# ---------- apps ----------
TOOLS=()
if grep -q '^md' "$B/lists/mdstat.txt" 2>/dev/null; then TOOLS+=(mdadm); fi
if [ -s "$B/lists/lvm.txt" ]; then TOOLS+=(lvm2 thin-provisioning-tools); fi
if [ ${#TOOLS[@]} -gt 0 ]; then
  say "Disk tools"
  apt_in "${TOOLS[@]}" >/dev/null || note "could not install: ${TOOLS[*]}"
fi

# First the apps saved as .deb, so that docker-ce is there before anything can pull in Ubuntu's docker.io
declare -A DEBNAME=()
DEBS=(); GOOD=()
shopt -s nullglob
for f in "$B"/debs/*.deb; do
  p=$(dpkg-deb -f "$f" Package) || { note "damaged file: ${f##*/}"; continue; }
  if skipped "$p"; then echo "    skipping $p"; continue; fi
  DEBNAME[$p]=$f
  v=$(dpkg-query -W -f '${Version}' "$p" 2>/dev/null)
  if installed "$p" && dpkg --compare-versions "$v" ge "$(dpkg-deb -f "$f" Version)"; then continue; fi
  DEBS+=("$f")
done
shopt -u nullglob
# Ubuntu's own versions of these cannot be installed next to them
[ -z "${DEBNAME[docker-ce]:-}" ] || SKIP+=(docker.io containerd runc)
[ -z "${DEBNAME[winehq-stable]:-}" ] || SKIP+=(wine wine32 wine64)
if [ ${#DEBS[@]} -gt 0 ]; then
  say "Apps from saved .deb files (${#DEBS[@]})"
  if apt-get install -s --no-remove "${DEBS[@]}" >/dev/null 2>&1; then GOOD=("${DEBS[@]}")
  else
    echo "    they do not all fit together; working out which ones do"
    left=("${DEBS[@]}"); grew=1
    while [ $grew = 1 ] && [ ${#left[@]} -gt 0 ]; do   # again and again: some need a later one first
      grew=0; next=()
      for f in "${left[@]}"; do
        if apt-get install -s --no-remove "${GOOD[@]}" "$f" >/dev/null 2>&1; then GOOD+=("$f"); grew=1
        else next+=("$f"); fi
      done
      left=("${next[@]}")
    done
    # what is left may still work as a group (apps that need each other)
    if [ ${#left[@]} -gt 1 ] && apt-get install -s --no-remove "${GOOD[@]}" "${left[@]}" >/dev/null 2>&1; then
      GOOD+=("${left[@]}"); left=()
    fi
    for f in "${left[@]}"; do note "could not install ${f##*/}"; done
  fi
  if [ ${#GOOD[@]} -gt 0 ] && ! apt_in "${GOOD[@]}"; then
    for f in "${GOOD[@]}"; do echo "    ${f##*/}"; apt_in "$f" >/dev/null || note "could not install ${f##*/}"; done
  fi
fi

say "Apt apps"
# strip ":amd64" and the like BEFORE sorting; comm needs both lists in exactly the same order
sed 's/:.*//' "$B/lists/apt.txt" | sort -u >"$T/old"
while read -r p; do
  if skipped "$p" || [ -n "${DEBNAME[$p]:-}" ]; then continue; fi
  echo "$p"
done <"$T/old" >"$T/want"
apt-cache pkgnames | sort -u >"$T/have"
mapfile -t PK < <(comm -12 "$T/want" "$T/have" | while read -r p; do installed "$p" || echo "$p"; done)
install_list "${PK[@]}"
while read -r p; do installed "$p" || note "not in any software source: $p"; done < <(comm -23 "$T/want" "$T/have")
for f in "${GOOD[@]}"; do
  p=$(dpkg-deb -f "$f" Package); installed "$p" || note "$p is not installed; try: sudo apt install $f"
done

if [ -s "$B/lists/snap.txt" ] && command -v snap >/dev/null; then
  say "Snap apps"
  while read -r name _ _ track _ notes; do
    case $notes in *base*|*snapd*|*core*|*disabled*) continue ;; esac
    if snap list "$name" >/dev/null 2>&1; then continue; fi
    o=(); track=${track%/…}
    [ "$track" = - ] || o+=("--channel=$track")
    case $notes in *classic*) o+=(--classic) ;; esac
    snap install "$name" "${o[@]}" </dev/null || note "could not install snap: $name"
  done < <(tail -n +2 "$B/lists/snap.txt")
fi
if [ -s "$B/lists/flatpak.txt" ] && command -v flatpak >/dev/null; then
  say "Flatpak apps"
  while read -r name _; do
    [ "$name" = flathub ] && flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
  done <"$B/lists/flatpak-remotes.txt"
  while read -r origin app; do
    flatpak install --system -y --noninteractive "$origin" "$app" </dev/null || note "could not install flatpak: $app"
  done <"$B/lists/flatpak.txt"
fi

# iSCSI disks that this PC offers to other machines
ISCSI=
if [ -s "$F/etc/rtslib-fb-target/saveconfig.json" ]; then ISCSI=$F/etc/rtslib-fb-target; fi
[ -z "$ISCSI" ] || installed targetcli-fb || apt_in targetcli-fb >/dev/null || note "could not install targetcli-fb (iSCSI)"

# ---------- ownership ----------
# Service accounts can get other IDs on the new system. Translate old to new by name.
MAP=()
idmap() {  # idmap <file> <getent database>
  local out='' n id new
  while IFS=: read -r n _ id _; do
    new=$(getent "$2" "$n" | cut -d: -f3)
    [ -z "$new" ] || [ "$new" = "$id" ] || out+="$id:$new,"
  done <"$1"
  echo "${out%,}"
}
um=$(idmap "$F/etc/passwd" passwd); gm=$(idmap "$F/etc/group" group)
[ -z "$um" ] || MAP+=("--usermap=$um")
[ -z "$gm" ] || MAP+=("--groupmap=$gm")
put() { local d=$1; shift; mkdir -p "$d"; rsync -aAXHS --numeric-ids "${MAP[@]}" "$@" "$F$d/" "$d/" || note "problem while restoring $d"; }

say "Group memberships"
while IFS=: read -r g _ _ members; do
  getent group "$g" >/dev/null || continue
  for u in ${members//,/ }; do ! id "$u" >/dev/null 2>&1 || usermod -aG "$g" "$u"; done
done <"$F/etc/group"

# ---------- disks ----------
say "Disks"
if grep -q '^md' /proc/mdstat 2>/dev/null; then
  mkdir -p /etc/mdadm
  [ ! -f "$F/etc/mdadm/mdadm.conf" ] || cp "$F/etc/mdadm/mdadm.conf" /etc/mdadm/mdadm.conf
  # keep the other settings, but describe the arrays as they are now
  if scan=$(mdadm --detail --scan) && [ -n "$scan" ]; then
    { grep -v '^ARRAY' /etc/mdadm/mdadm.conf 2>/dev/null; echo "$scan"; } >/etc/mdadm/mdadm.conf.new
    mv /etc/mdadm/mdadm.conf.new /etc/mdadm/mdadm.conf
  fi
fi
[ -e /etc/fstab.before-restore ] || cp /etc/fstab /etc/fstab.before-restore
[ -z "$(tail -c1 /etc/fstab)" ] || echo >>/etc/fstab
in_fstab() { awk -v m="$1" '$1 !~ /^#/ && $2==m {f=1} END {exit !f}' /etc/fstab; }
# Add the old extra mounts. nofail: a missing disk can never block booting.
while read -r dev mp fs opt dump pass; do
  case $dev in ''|\#*) continue ;; esac
  case $mp in /|/boot|/boot/*|/home|/usr|/var|/tmp|none|swap) continue ;; esac
  [ "$fs" != swap ] || continue
  if in_fstab "$mp"; then continue; fi
  case ",$opt," in *,nofail,*) ;; *) opt="$opt,nofail" ;; esac
  echo "$dev $mp $fs $opt ${dump:-0} ${pass:-0}" >>/etc/fstab
  mkdir -p "$(printf '%b' "$mp")"
  echo "    $mp"
done <"$F/etc/fstab"

# ---------- settings and data ----------
SVC=(docker.socket docker containerd snap.docker.dockerd postgresql mysql mariadb mongod redis-server influxdb
     grafana-server plexmediaserver jellyfin smbd nmbd libvirtd fail2ban noip-duc crowdsec crowdsec-firewall-bouncer)
for u in "${SVC[@]}"; do systemctl stop "$u" 2>/dev/null; done

say "System settings"
for d in docker containerd samba ssh cron.d cron.daily cron.hourly cron.weekly cron.monthly \
         NetworkManager/system-connections NetworkManager/conf.d systemd/network \
         wireguard openvpn nginx apache2 php letsencrypt ufw fail2ban crowdsec zabbix exports.d \
         udev/rules.d sysctl.d modules-load.d modprobe.d sudoers.d cups X11/xorg.conf.d libvirt \
         postgresql mysql redis influxdb grafana profile.d "${EXTRA_ETC[@]}"; do
  if [ -d "$F/etc/$d" ]; then echo "    /etc/$d"; put "/etc/$d"; fi
done
# settings files of services such as No-IP; boot loader, crash kernel and language belong to the new install
if [ -d "$F/etc/default" ]; then
  echo "    /etc/default"
  put /etc/default --exclude='/grub*' --exclude=/kdump-tools --exclude=/locale --exclude=/keyboard --exclude=/console-setup
fi
[ ! -d "$F/etc/systemd/system" ] ||
  put /etc/systemd/system --exclude='snap*' --exclude='*.wants/snap*'
for f in hosts hostname exports crontab environment smartd.conf; do
  [ ! -f "$F/etc/$f" ] || cp -a "$F/etc/$f" "/etc/$f"
done
for f in "$F"/etc/netplan/90-NM-*; do [ ! -e "$f" ] || cp -a "$f" /etc/netplan/; done   # Wi-Fi and VPNs

if [ -n "$ISCSI" ]; then
  say "iSCSI"
  mkdir -p /etc/rtslib-fb-target
  cp -a "$ISCSI/." /etc/rtslib-fb-target/ && systemctl enable rtslib-fb-targetctl || note "check iSCSI: sudo targetcli ls"
fi

say "Home folders, /opt, /usr/local, /srv"
for d in /home /root /usr/local /opt /srv; do [ ! -d "$F$d" ] || put "$d"; done

say "Service data"
for d in postgresql mysql mongodb redis influxdb grafana samba plexmediaserver jellyfin libvirt crowdsec "${EXTRA_VARLIB[@]}"; do
  if [ -d "$F/var/lib/$d" ] && [ -d "/var/lib/$d" ]; then echo "    /var/lib/$d"; put "/var/lib/$d" --delete; fi
done
for d in /var/www /var/spool/cron/crontabs; do [ ! -d "$F$d" ] || put "$d"; done
for d in "$F"/var/snap/*/common; do
  [ -d "$d" ] || continue
  s=${d#"$F"/var/snap/}; s=${s%/common}
  if snap list "$s" >/dev/null 2>&1; then snap stop "$s" >/dev/null 2>&1; put "/var/snap/$s/common"; fi
done

say "Docker (this can take a while)"
# Container files keep their exact numeric owners, so no translation here
for d in "$(cat "$B/lists/docker-root.txt")" /var/lib/containerd; do
  if [ -d "$F$d" ]; then
    echo "    $d"; mkdir -p "$d"
    rsync -aAXHS --numeric-ids --delete "$F$d/" "$d/" || note "problem while restoring $d"
  fi
done

# ---------- service fixes ----------
say "Services"
drop() { mkdir -p "/etc/systemd/system/$1.service.d"; printf '[Unit]\n%s\n' "$2" >"/etc/systemd/system/$1.service.d/restore.conf"; }
# without that disk, containers would start with empty data
if [ -n "$DOCKER_WAITS_FOR" ] && { installed docker-ce || installed docker.io; }; then
  drop docker "RequiresMountsFor=$DOCKER_WAITS_FOR"
fi
# fail2ban refuses to start while a log it watches is missing; the web server creates those logs
if installed fail2ban; then drop fail2ban "After=apache2.service nginx.service"; fi

# ---------- final steps: from here on there may be no internet until the reboot ----------
if [ -f "$F/etc/resolv.conf" ] && [ ! -L "$F/etc/resolv.conf" ]; then
  say "DNS"
  w=$F/etc/systemd/system/sysinit.target.wants/systemd-resolved.service
  [ -L "$w" ] || [ -e "$w" ] || systemctl disable --now systemd-resolved 2>/dev/null
  rm -f /etc/resolv.conf; cp -a "$F/etc/resolv.conf" /etc/resolv.conf
  grep '^nameserver' /etc/resolv.conf
fi
systemctl daemon-reload
if command -v update-initramfs >/dev/null; then update-initramfs -u || note "update-initramfs failed: do not reboot, look in $LOG"; fi

say "Checks"
if installed docker-ce && installed docker.io; then note "two Docker versions are installed: docker-ce and docker.io"; fi
if [ -f "$F/usr/bin/dockerd" ] || [ -n "${DEBNAME[docker-ce]:-}" ]; then command -v dockerd >/dev/null || note "Docker is not installed"; fi
[ -z "$(dpkg --audit)" ] || note "some apps are half installed; run: sudo dpkg --configure -a"
if command -v sshd >/dev/null; then sshd -t || note "the SSH settings have an error"; fi
diff -rq --no-dereference "$F/etc" /etc 2>/dev/null | grep -v '^Only in /etc' | grep -vE ' (/etc|.*/files/etc)/(ssl|alternatives|rc.\.d|apt|ld\.so\.cache|.*-$)' >/var/log/ubuntu-restore-etc-differences.txt

touch "$MARK"
say "Finished. Log: $LOG"
if [ ${#TODO[@]} -gt 0 ]; then echo "Look at these yourself:"; printf '  - %s\n' "${TODO[@]}"; else echo "Nothing was missed."; fi
echo "Old settings that differ from the new system: /var/log/ubuntu-restore-etc-differences.txt"
echo "The old files are still in $F/etc."
echo "Now reboot:              sudo reboot"
echo "Then check everything:   sudo bash $B/${0##*/} --check"
