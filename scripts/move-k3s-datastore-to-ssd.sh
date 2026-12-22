#!/usr/bin/env bash
# Moves the k3s SQLite datastore (server/db) from the root RAID (md0, mirrored onto the busy HDDs)
# to the runner SSD, and reduces datastore write volume.
#
# Why: every SQLite fsync on md0 waits for the HDDs that also carry /srv/data. Under CI load kine's
# compaction takes 10+ s, transactions expire and k3s exits with
# "Transaction commit failed: sql: transaction has already been committed or rolled back".
#
# What it does:
#   1. copies server/db to /srv/runner-ssd/k3s-server-db (k3s stopped, files verified by sha256),
#      keeping a backup in /srv/data/backups/;
#   2. bind-mounts that directory over /var/lib/rancher/k3s/server/db via /etc/fstab;
#   3. makes k3s require that mount, so it never starts on an empty datastore if the SSD
#      (mounted with nofail) is missing;
#   4. sets event-ttl=15m (default 1h) and kine compaction every 1m (default 5m), so each
#      compaction is smaller.
# Any failure after k3s is stopped restores the previous configuration and restarts k3s.
#
# Usage (on sputafuoco, from the repository clone):
#   sudo scripts/move-k3s-datastore-to-ssd.sh
#
# Rollback after a successful run (the original files are still under the bind mount):
#   sudo systemctl stop k3s && sudo umount /var/lib/rancher/k3s/server/db
#   remove the k3s-server-db line from /etc/fstab, delete the two files listed below,
#   sudo systemctl daemon-reload && sudo systemctl start k3s
set -euo pipefail

SSD=/srv/runner-ssd
SSD_MARKER=$SSD/.runner-ssd-volume
DB=/var/lib/rancher/k3s/server/db
NEW=$SSD/k3s-server-db
BACKUP=/srv/data/backups/k3s-server-db-$(date -u +%Y%m%dT%H%M%SZ)
DROPIN=/etc/systemd/system/k3s.service.d/10-datastore-ssd.conf
CONFIG=/etc/rancher/k3s/config.yaml.d/10-datastore-writes.yaml
FSTAB_LINE="$NEW $DB none bind,x-systemd.requires-mounts-for=$SSD 0 0"
KUBECTL="k3s kubectl --kubeconfig /etc/rancher/k3s/k3s.yaml"

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "==> $*"; }

[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ "$(hostname)" = sputafuoco ] || die "this script is for sputafuoco, not $(hostname)"

# --- Preflight -------------------------------------------------------------------------------
read -r src fstype < <(findmnt -no SOURCE,FSTYPE --mountpoint "$SSD") || die "$SSD is not mounted"
[ "$src" = /dev/sda3 ] && [ "$fstype" = ext4 ] || die "$SSD is $src ($fstype), expected /dev/sda3 (ext4)"
[ -f "$SSD_MARKER" ] || die "missing SSD marker $SSD_MARKER"

if findmnt --mountpoint "$DB" >/dev/null; then
  die "$DB is already a mount point: the datastore looks migrated already"
fi
[ -f "$DB/state.db" ] || die "no $DB/state.db: unexpected datastore layout"
[ ! -e "$NEW" ] || die "$NEW already exists: inspect it and remove it before running again"
grep -qF " $DB " /etc/fstab && die "/etc/fstab already has an entry for $DB"

db_bytes=$(du -sb "$DB" | cut -f1)
ssd_free=$(df -B1 --output=avail "$SSD" | tail -1)
need=$(( db_bytes * 3 + 5 * 1024 * 1024 * 1024 ))
[ "$ssd_free" -gt "$need" ] || die "not enough space on $SSD: $ssd_free free, $need needed"
log "datastore size: $(du -sh "$DB" | cut -f1); free on SSD: $(df -h --output=avail "$SSD" | tail -1 | tr -d ' ')"

# --- Rollback on failure ---------------------------------------------------------------------
# EXIT, not ERR: die() exits explicitly and must roll back too.
stopped=0
finished=0
rollback() {
  local rc=$?
  { [ "$stopped" -eq 1 ] && [ "$finished" -eq 0 ]; } || exit "$rc"
  [ "$rc" -ne 0 ] || rc=1
  echo "!!! failure (exit $rc): restoring previous configuration" >&2
  findmnt --mountpoint "$DB" >/dev/null && umount "$DB" || true
  sed -i "\|^$NEW $DB |d" /etc/fstab
  rm -f "$DROPIN" "$CONFIG"
  systemctl daemon-reload
  systemctl start k3s || true
  echo "!!! k3s restarted on the original datastore in $DB. Backup (if made): $BACKUP" >&2
  exit "$rc"
}
trap rollback EXIT

# --- Stop k3s --------------------------------------------------------------------------------
# KillMode=process: running pods keep running; only the API server/kine go away, as on the
# restarts k3s already does on its own.
log "stopping k3s"
stopped=1
systemctl stop k3s
for _ in $(seq 60); do
  [ "$(systemctl show -p MainPID --value k3s)" = 0 ] && break
  sleep 1
done
[ "$(systemctl show -p MainPID --value k3s)" = 0 ] || die "k3s did not stop"

# --- Copy and verify -------------------------------------------------------------------------
log "backup to $BACKUP"
mkdir -p "$(dirname "$BACKUP")"
cp -a "$DB" "$BACKUP"
log "copy to $NEW"
cp -a "$DB" "$NEW"
chmod 700 "$NEW"

sums() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }
orig=$(sums "$DB")
[ "$orig" = "$(sums "$BACKUP")" ] || die "backup differs from the original"
[ "$orig" = "$(sums "$NEW")" ] || die "SSD copy differs from the original"
log "copies verified ($(echo "$orig" | wc -l) files)"

# --- Bind mount ------------------------------------------------------------------------------
log "adding bind mount to /etc/fstab"
echo "$FSTAB_LINE" >> /etc/fstab
systemctl daemon-reload
mount "$DB"
read -r src < <(findmnt -no SOURCE --mountpoint "$DB")
case "$src" in /dev/sda3*) ;; *) die "$DB is mounted from $src, expected /dev/sda3";; esac
[ "$orig" = "$(sums "$DB")" ] || die "mounted datastore differs from the original"

# --- k3s configuration -----------------------------------------------------------------------
log "writing $DROPIN and $CONFIG"
mkdir -p "$(dirname "$DROPIN")" "$(dirname "$CONFIG")"
cat > "$DROPIN" <<EOF
# Datastore on the runner SSD (bind mount in /etc/fstab). Never start k3s without it: an empty
# server/db would bootstrap a brand-new cluster. Managed by sputafuoco-infra.
[Unit]
RequiresMountsFor=$DB

[Service]
# Compact kine's revision history every minute instead of every 5, so each compaction is small.
Environment=KINE_COMPACT_INTERVAL=1m
EOF
cat > "$CONFIG" <<'EOF'
# Fewer datastore writes: Events expire after 15 minutes instead of 1 hour.
# Managed by sputafuoco-infra.
kube-apiserver-arg:
  - event-ttl=15m
EOF
systemctl daemon-reload

# --- Start and verify ------------------------------------------------------------------------
log "starting k3s"
systemctl start k3s
for _ in $(seq 90); do
  $KUBECTL get --raw /readyz >/dev/null 2>&1 && break
  sleep 2
done
$KUBECTL get --raw /readyz >/dev/null || die "API server not ready after 3 minutes"
$KUBECTL wait --for=condition=Ready node/sputafuoco --timeout=120s >/dev/null || die "node not Ready"
finished=1

log "done"
findmnt "$DB"
$KUBECTL get nodes
echo
echo "Backup of the original datastore: $BACKUP (delete it once k3s has been stable for a while)."
echo "The original files also remain under the bind mount in $DB on the root filesystem."
