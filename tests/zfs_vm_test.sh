#!/bin/bash
# Real-ZFS check of the engine and status endpoint, for a throwaway Linux VM. NEVER run this on Unraid.
#
# Builds five small file-backed ZFS pools named disk1..disk5, mounted under $ROOT the way Unraid mounts
# ZFS array disks: the pool's root dataset at $ROOT/diskN, each share a child dataset ($ROOT/diskN/<share>).
# Fills them like the reported array (three disks ~90%, one ~45%, one nearly empty), then:
#   1. shows what df reports (the bug: ~0 used, size = free space)
#   2. optionally runs an older engine (--old <rebalance.sh>) to show its empty plan
#   3. runs this repo's engine: dry run, then a real run, and checks the result against zfs list
#   4. checks status.php (if php is installed), the child-dataset skip, and that a share missing from a
#      receiving disk (disk4 has no movies) is created there as a dataset
#
# Usage (Ubuntu 24.04 VM):  sudo apt install -y zfsutils-linux rsync php-cli
#                           sudo bash tests/zfs_vm_test.sh [--old /path/to/old/rebalance.sh] [--keep]
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
PLUG=$REPO/source/usr/local/emhttp/plugins/rebalance
ENGINE=$PLUG/scripts/rebalance.sh
STATUS=$PLUG/include/status.php
ROOT=/rbzfs                 # stands in for /mnt
IMG=/var/tmp/rbzfs-img      # pool backing files
W=/var/tmp/rbzfs-work       # engine run dir, log, config
OLD=""; KEEP=0
while (( $# )); do case $1 in --old) OLD=$2; shift;; --keep) KEEP=1;; *) echo "unknown option $1" >&2; exit 2;; esac; shift; done

[[ -e /etc/unraid-version ]] && { echo "REFUSING: this is an Unraid box. Run this only in a throwaway VM." >&2; exit 1; }
(( EUID == 0 )) || { echo "run as root (sudo)" >&2; exit 1; }
command -v zpool >/dev/null && command -v rsync >/dev/null || { echo "needs: apt install zfsutils-linux rsync" >&2; exit 1; }
for d in disk1 disk2 disk3 disk4 disk5; do
  zpool list -H "$d" >/dev/null 2>&1 && { echo "REFUSING: a pool named $d already exists" >&2; exit 1; }
done

FAILS=0
pass() { printf '  ok    %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }
st() { sed -n "s/^$1=//p" "$W/run/status" 2>/dev/null; }
meta() { sed -n "s/^$1=//p" "$W/hist/$(st last_id)/meta" 2>/dev/null; }   # a finished real run is archived to the job history
cleanup() {
  (( KEEP )) && { echo "kept: pools disk1..disk5 under $ROOT (zpool destroy diskN; rm -rf $IMG $W)"; return; }
  for d in disk1 disk2 disk3 disk4 disk5; do zpool destroy -f "$d" 2>/dev/null; done
  rm -rf "$IMG" "$W"; rmdir "$ROOT"/disk[0-9]* "$ROOT" 2>/dev/null   # zpool destroy leaves the empty mount folders
}
trap cleanup EXIT

echo "== building pools"
mkdir -p "$IMG" "$W/cfg/shares" "$ROOT"
declare -A ITEMS=([disk1]=22 [disk2]=22 [disk3]=11 [disk4]=1 [disk5]=22)   # 32 MiB items in 1 GiB pools (~860 MiB usable)
for d in disk1 disk2 disk3 disk4 disk5; do
  truncate -s 1G "$IMG/$d.img"
  zpool create -f -o ashift=12 -O mountpoint="$ROOT/$d" -O compression=off -O atime=off "$d" "$IMG/$d.img" || exit 1
  # each share is a child dataset, but not every share is on every disk: disk4 has tv only, so moving
  # movies items onto it must create disk4/movies
  share=movies; [[ $d == disk4 ]] && share=tv
  zfs create "$d/$share"
  for (( i = 1; i <= ITEMS[$d]; i++ )); do
    mkdir -p "$ROOT/$d/$share/$d Movie $i"
    dd if=/dev/urandom of="$ROOT/$d/$share/$d Movie $i/movie.mkv" bs=1M count=32 status=none
  done
done
zfs create disk1/movies/NestedDS   # an item that is its own dataset: must be left out, never moved. The largest item on disk1,
# so the planner (largest first) always reaches it before disk1 is back at target
dd if=/dev/urandom of="$ROOT/disk1/movies/NestedDS/data.bin" bs=1M count=40 status=none
find "$ROOT" -exec touch -h -d '2 hours ago' {} +
sync; zpool sync

printf 'mdState="STARTED"\nmdResyncPos="0"\nmd_write_method="0"\n' > "$W/var.ini"
printf 'shareUserInclude=""\nshareUserExclude=""\n' > "$W/cfg/share.cfg"
printf 'TOLERANCE_PCT="2"\nMIN_FREE_GB="0"\nNOTIFY="false"\nTURBO_WRITE="false"\nSKIP_OPEN_FILES="false"\n' > "$W/rb.cfg"
export RB_MNT=$ROOT RB_RUN=$W/run RB_LOG=$W/rb.log RB_HIST=$W/hist RB_VAR_INI=$W/var.ini RB_SHARE_CFG=$W/cfg RB_CFG=$W/rb.cfg RB_NOTIFY_BIN=/bin/true

echo; echo "== what df sees (the bug)"
df -k --output=source,size,used,avail "$ROOT"/disk[1-5] "$ROOT/disk1/movies"
echo; echo "== what zfs sees"
zfs list -o name,used,avail,refer,mountpoint -d 1 disk1 disk2 disk3 disk4 disk5
check "df shows the ZFS shape: disk1 root dataset ~empty" '(( $(df -k --output=used "$ROOT/disk1" | tail -1) < 1024 ))'

if [[ -n $OLD ]]; then
  echo; echo "== old engine ($OLD): dry run"
  bash "$OLD" plan; sed -n '/BEFORE/,/^\[/p;/Plan:/p' "$W/rb.log"
  check "old engine plans nothing (reproduces the report)" '[[ $(st plan_count) == 0 ]]'
fi

echo; echo "== this engine: dry run"
bash "$ENGINE" plan; rc=$?
sed -n '/BEFORE/,/Plan:/{/PLAN [0-9]/d;p}' "$W/rb.log"
grep -E 'PLAN-SKIP|WARNING' "$W/rb.log"
zused() { echo $(( $(zfs list -Hp -o used "$1") / 1024 )); }
check "dry run exits 0 with a non-empty plan" '[[ $rc == 0 && $(st state) == planned && $(st plan_count) -gt 0 ]]'
check "disk1 used comes from zfs (within 1%)" 'awk -F"\t" -v z=$(zused disk1) "\$1==\"disk1\" { exit !(\$3 > z*0.99 && \$3 < z*1.01) }" "$W/run/start.tsv"'
tp=$(( $(st target_ppm) / 10000 ))
check "target fill is in the expected band (40-70%, got $tp%)" '(( tp >= 40 && tp <= 70 ))'
check "only disks above target give (disk1, disk2, disk5)" '! cut -f3 "$W/run/plan.tsv" | grep -qvE "^disk[125]$"'
check "disk4 receives" 'cut -f4 "$W/run/plan.tsv" | grep -qx disk4'
check "dry run announces the new disk4/movies dataset and creates nothing" 'grep -q "the run creates disk4/movies" "$W/rb.log" && ! zfs list disk4/movies >/dev/null 2>&1 && grep -qx "zfs create disk4/movies" "$W/run/moves.sh"'
check "the nested child dataset is left out" 'grep -q "PLAN-SKIP.*NestedDS  (ZFS dataset or mount point)" "$W/rb.log" && ! grep -q NestedDS "$W/run/plan.tsv"'
if command -v php >/dev/null; then
  check "status.php reports disk1 used from zfs" \
    'php "$STATUS" | php -r "\$d=json_decode(stream_get_contents(STDIN),true)[\"disks\"][0]; exit(\$d[\"name\"]===\"disk1\" && \$d[\"used\"] > $(zused disk1)*0.99 ? 0 : 1);"'
else echo "  skip  status.php (no php)"; fi

echo; echo "== this engine: real run"
bash "$ENGINE" run; rc=$?
sync; zpool sync; sleep 2   # ZFS frees deleted blocks asynchronously: let "used" settle before checking it
sed -n '/^\[.*\] AFTER/,$p' "$W/rb.log"
check "run finishes with every planned move done" '[[ $rc == 0 && $(st last_result) == success && $(meta done_count) == $(meta plan_count) && $(meta skipped) == 0 ]]'
check "the run created disk4/movies as a mounted dataset" '[[ $(zfs list -H -o mounted,mountpoint disk4/movies 2>/dev/null) == "yes	$ROOT/disk4/movies" ]]'
check "it inherits the pool's properties" '[[ $(zfs get -H -o source compression disk4/movies) == inherited* ]]'
check "moved data landed inside that dataset, not the root dataset" '(( $(zfs list -Hp -o used disk4/movies) > 150*1024*1024 && $(zfs list -Hp -o refer disk4) < 1024*1024 ))'
check "the nested dataset is untouched" '[[ -f $ROOT/disk1/movies/NestedDS/data.bin ]]'
spread=$(for d in disk1 disk2 disk3 disk4 disk5; do zfs list -Hp -o used,avail $d; done | awk '{p=$1*100/($1+$2); if(NR==1||p<lo)lo=p; if(NR==1||p>hi)hi=p} END{printf "%d", hi-lo}')
check "disks end within 15 points of each other (spread $spread)" '(( spread <= 15 ))'
zfs list -o name,used,avail -d 0 disk1 disk2 disk3 disk4 disk5

echo
if (( FAILS )); then echo "$FAILS check(s) failed - log: $W/rb.log"; KEEP=1; exit 1; fi
echo "all checks passed"
