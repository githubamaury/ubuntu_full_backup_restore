#!/usr/bin/env bash
# Run on the working system:   sudo bash backup.sh
# Saves app lists, settings, home folders and Docker data to another disk.
# Set the disk in backup.conf, next to this script.
# Can be run again; only changes are copied.
# Docker and databases are stopped for part of the copy, then started again.
# NOT included: files on other disks, VM disks outside the folders below, and iSCSI disks.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
TARGET=
KEEP_DAYS=90
KEEP_MIN=3
# shellcheck source=/dev/null
[ ! -f "$here/backup.conf" ] || . "$here/backup.conf"
B=$TARGET/ubuntu-backup

die()  { echo "ERROR: $*" >&2; exit 1; }
say()  { echo; echo "==> $*"; }
warn() { WARN+=("$*"); echo "    WARNING: $*"; }
WARN=()

[ "$(id -u)" = 0 ] || die "run with sudo"
[ -n "$TARGET" ] || die "set TARGET in $here/backup.conf first"
mountpoint -q "$TARGET" || die "$TARGET is not a mounted disk"
command -v rsync >/dev/null || die "first run: sudo apt install rsync"
# keep the PC awake while this runs
if [ -z "${BACKUP_AWAKE:-}" ] && [ -d /run/systemd/system ] && command -v systemd-inhibit >/dev/null; then
  export BACKUP_AWAKE=1
  exec systemd-inhibit --what=sleep:idle --why="Backup is running" bash "$0" "$@"
fi
export SYSTEMD_PAGER=cat PAGER=cat
mkdir -p "$B/lists" "$B/debs" "$B/files" && chmod 700 "$B" || die "cannot write to $B"
STAMP=$(date +%Y%m%d-%H%M%S)
ERR=$B/errors-$STAMP.log; : >"$ERR"
BAD=0
rm -f "$B/COMPLETE"
if grep -qE '\[[U_]*_[U_]*\]' /proc/mdstat 2>/dev/null; then warn "a RAID disk is missing or failed, see: cat /proc/mdstat"; fi

copy() {  # copy /some/dir [rsync options]
  local d=$1 rc; shift
  [ -d "$d" ] || return 0
  echo "    $d"
  mkdir -p "$B/files$d"
  # replaced or deleted files go to older-versions/ instead of being lost
  rsync -aAXHSx --numeric-ids --delete --backup --backup-dir="$B/older-versions/$STAMP$d" \
        "$@" "$d/" "$B/files$d/" 2>>"$ERR"
  rc=$?
  case $rc in
    0|24) ;;
    23) BAD=1 ;;
    *) tail -3 "$ERR" >&2; die "copying $d failed (rsync code $rc). Is $TARGET full?" ;;
  esac
}

say "Lists of installed apps"
apt-mark showmanual | sort >"$B/lists/apt.txt"
dpkg --print-foreign-architectures >"$B/lists/architectures.txt"
. /etc/os-release; echo "$VERSION_ID" >"$B/lists/ubuntu-version.txt"
if command -v snap >/dev/null; then snap list 2>/dev/null >"$B/lists/snap.txt"; fi
if command -v flatpak >/dev/null; then
  flatpak remotes --system --columns=name,url >"$B/lists/flatpak-remotes.txt" 2>/dev/null
  flatpak list --system --app --columns=origin,application >"$B/lists/flatpak.txt" 2>/dev/null
fi
cat /proc/mdstat >"$B/lists/mdstat.txt" 2>/dev/null
mdadm --detail --scan >"$B/lists/mdadm.txt" 2>/dev/null
lsblk -o NAME,SIZE,TYPE,FSTYPE,UUID,MOUNTPOINTS,MODEL >"$B/lists/disks.txt" 2>/dev/null
if command -v lvs >/dev/null; then
  { pvs; vgs; lvs -a -o lv_name,vg_name,lv_size,segtype,devices,cache_mode; } >"$B/lists/lvm.txt" 2>/dev/null
fi
# write the running iSCSI setup to /etc first, so that it is part of the copy
if command -v targetcli >/dev/null && [ -s /etc/rtslib-fb-target/saveconfig.json ]; then
  timeout 30 targetcli saveconfig </dev/null >/dev/null 2>>"$ERR" || warn "could not save the current iSCSI settings; the last saved ones are used"
fi

say "Settings and home folders"
copy /etc
copy /usr/share/keyrings
copy /home
copy /root
copy /usr/local
copy /opt
copy /srv

# Apps installed from a downloaded .deb are in no repository: rebuild the .deb
apt list '?obsolete' 2>/dev/null | sed -n 's|/.*||p' | grep -Ev '^linux-' >"$B/lists/local-debs.txt"
if [ -s "$B/lists/local-debs.txt" ]; then
  say "Apps installed from downloaded .deb files"
  if command -v dpkg-repack >/dev/null; then
    if compgen -G "$B/debs/*.deb" >/dev/null; then
      mkdir -p "$B/older-versions/$STAMP/debs"; mv "$B"/debs/*.deb "$B/older-versions/$STAMP/debs/"
    fi
    while read -r p; do
      echo "    $p"
      (cd "$B/debs" && dpkg-repack "$p" >/dev/null 2>>"$ERR" </dev/null) || warn "could not save the app $p"
    done <"$B/lists/local-debs.txt"
  else
    warn "dpkg-repack is not installed (sudo apt install dpkg-repack), so these were not saved again:"
    sed 's/^/      /' "$B/lists/local-debs.txt"
  fi
fi

STOPPED=(); RUNNING=()
start_again() {
  local c s
  [ ${#STOPPED[@]} -gt 0 ] || return 0
  systemctl start "${STOPPED[@]}"; STOPPED=()
  [ ${#RUNNING[@]} -gt 0 ] || return 0
  # containers without a restart setting do not come back by themselves
  sleep 15
  for c in "${RUNNING[@]}"; do
    s=$(timeout 20 docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)
    if [ "$s" = false ]; then
      echo "    starting container $c"
      timeout 120 docker start "$c" >/dev/null 2>>"$ERR" || warn "container $c did not start again"
    fi
  done
  RUNNING=()
}
trap start_again EXIT
trap 'exit 130' INT TERM

if command -v docker >/dev/null; then
  DOCKER_ROOT=$(timeout 20 docker info -f '{{.DockerRootDir}}' 2>/dev/null)
  docker ps -a >"$B/lists/docker-containers.txt" 2>/dev/null
  mapfile -t RUNNING < <(timeout 20 docker ps --format '{{.Names}}' 2>/dev/null)
fi
echo "${DOCKER_ROOT:-/var/lib/docker}" >"$B/lists/docker-root.txt"

say "Docker, databases and other service data (services stop for a moment)"
for u in docker.socket docker.service containerd.service snap.docker.dockerd.service postgresql.service \
         mysql.service mariadb.service mongod.service redis-server.service influxdb.service \
         grafana-server.service plexmediaserver.service jellyfin.service smbd.service; do
  if systemctl is-active --quiet "$u" 2>/dev/null; then STOPPED+=("$u"); fi
done
[ ${#STOPPED[@]} -eq 0 ] || systemctl stop "${STOPPED[@]}"
copy /var --exclude=/cache --exclude=/log --exclude=/tmp --exclude=/crash \
          --exclude=/lib/snapd --exclude=/lib/flatpak --exclude=/lib/apt --exclude=/lib/systemd/coredump
case ${DOCKER_ROOT:-/var/lib/docker} in
  /var/*) ;;
  "$TARGET"/*) echo "    Docker data is already on $TARGET" ;;
  *) copy "$DOCKER_ROOT" ;;
esac
say "Starting services again"
start_again

if [ -f "$here/restore.sh" ]; then
  if [ "$here" != "$B" ]; then cp "$here/restore.sh" "$here/backup.conf" "$B/"; fi
elif [ ! -f "$B/restore.sh" ]; then warn "restore.sh is missing; copy it to $B yourself"; fi
sync; date >"$B/COMPLETE"

# Clean up old versions, but only after a complete copy. Folder names start with the date.
limit=$(date -d "-$KEEP_DAYS days" +%Y%m%d)
mapfile -t OLD < <(find "$B/older-versions" -mindepth 1 -maxdepth 1 -type d -name '20[0-9]*-[0-9]*' -printf '%f\n' 2>/dev/null | sort)
for ((i = 0; i < ${#OLD[@]} - KEEP_MIN; i++)); do
  if [[ ${OLD[i]%%-*} < $limit ]]; then echo "    removing old versions from ${OLD[i]}"; rm -rf --one-file-system "$B/older-versions/${OLD[i]:?}"; fi
done

say "Done: $(du -sh "$B" | cut -f1) in $B"
[ ${#WARN[@]} -eq 0 ] || printf 'WARNING: %s\n' "${WARN[@]}"
if [ $BAD = 1 ]; then
  echo "WARNING: some files could not be copied:"; head -20 "$ERR"
  echo "Full list: $ERR. Run this again."
  exit 1
fi
[ -s "$ERR" ] || rm -f "$ERR"
