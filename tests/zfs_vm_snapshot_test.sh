#!/bin/bash
# Reproduces #13 on real ZFS, for a throwaway Linux VM. NEVER run this on Unraid.
#
# Builds three small file-backed ZFS pools named disk1..disk3, mounted under $ROOT the way Unraid mounts
# ZFS array disks (the pool's root dataset at $ROOT/diskN, the share a child dataset). disk1 is ~75% full,
# the others nearly empty. Then:
#   1. snapshots disk1 (recursive), as a snapshot tool would
#   2. runs a real rebalance: files move off disk1, but the snapshot keeps their blocks, so disk1's
#      "used" (which counts snapshot space) barely drops
#   3. runs a dry run again: disk1 still looks over target, so the engine plans more moves off it
#   4. destroys the snapshot: only then is the moved data's space freed on disk1
# The checks pass when #13 reproduces, and when the engine warns about disk1/movies' snapshots before it moves anything.
#
# Usage (Ubuntu 24.04 VM):  sudo apt install -y zfsutils-linux rsync
#                           sudo bash tests/zfs_vm_snapshot_test.sh [--keep]
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
ENGINE=$REPO/source/usr/local/emhttp/plugins/rebalance/scripts/rebalance.sh
ROOT=/rbsnap                # stands in for /mnt
IMG=/var/tmp/rbsnap-img     # pool backing files
W=/var/tmp/rbsnap-work      # engine run dir, log, config, job history
KEEP=0
while (( $# )); do case $1 in --keep) KEEP=1;; *) echo "unknown option $1" >&2; exit 2;; esac; shift; done

[[ -e /etc/unraid-version ]] && { echo "REFUSING: this is an Unraid box. Run this only in a throwaway VM." >&2; exit 1; }
(( EUID == 0 )) || { echo "run as root (sudo)" >&2; exit 1; }
command -v zpool >/dev/null && command -v rsync >/dev/null || { echo "needs: apt install zfsutils-linux rsync" >&2; exit 1; }
for d in disk1 disk2 disk3; do
  zpool list -H "$d" >/dev/null 2>&1 && { echo "REFUSING: a pool named $d already exists" >&2; exit 1; }
done

FAILS=0
pass() { printf '  ok    %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }
st() { sed -n "s/^$1=//p" "$W/run/status" 2>/dev/null; }
meta() { sed -n "s/^$1=//p" "$W/hist/$(st last_id)/meta" 2>/dev/null; }   # a finished real run is archived to the job history
mib() { echo $(( $(zfs list -Hp -o "$1" "$2") / 1048576 )); }
settle() { sync; zpool sync; sleep 3; }   # ZFS frees deleted blocks asynchronously
cleanup() {
  (( KEEP )) && { echo "kept: pools disk1..disk3 under $ROOT (zpool destroy diskN; rm -rf $IMG $W)"; return; }
  for d in disk1 disk2 disk3; do zpool destroy -f "$d" 2>/dev/null; done
  rm -rf "$IMG" "$W"; rmdir "$ROOT"/disk[0-9]* "$ROOT" 2>/dev/null   # zpool destroy leaves the empty mount folders
}
trap cleanup EXIT

echo "== building pools"
mkdir -p "$IMG" "$W/cfg/shares" "$ROOT"
declare -A ITEMS=([disk1]=20 [disk2]=2 [disk3]=2)   # 32 MiB items in 1 GiB pools (~860 MiB usable)
for d in disk1 disk2 disk3; do
  truncate -s 1G "$IMG/$d.img"
  zpool create -f -o ashift=12 -O mountpoint="$ROOT/$d" -O compression=off -O atime=off "$d" "$IMG/$d.img" || exit 1
  zfs create "$d/movies"   # the share exists on every disk: no dataset needs creating (that is #14)
  for (( i = 1; i <= ITEMS[$d]; i++ )); do
    mkdir -p "$ROOT/$d/movies/$d Movie $i"
    dd if=/dev/urandom of="$ROOT/$d/movies/$d Movie $i/movie.mkv" bs=1M count=32 status=none
  done
done
find "$ROOT" -exec touch -h -d '2 hours ago' {} +
settle

printf 'mdState="STARTED"\nmdResyncPos="0"\nmd_write_method="0"\n' > "$W/var.ini"
printf 'shareUserInclude=""\nshareUserExclude=""\n' > "$W/cfg/share.cfg"
printf 'TOLERANCE_PCT="2"\nMIN_FREE_GB="0"\nNOTIFY="false"\nTURBO_WRITE="false"\nSKIP_OPEN_FILES="false"\n' > "$W/rb.cfg"
export RB_MNT=$ROOT RB_RUN=$W/run RB_LOG=$W/rb.log RB_HIST=$W/hist RB_VAR_INI=$W/var.ini RB_SHARE_CFG=$W/cfg RB_CFG=$W/rb.cfg RB_NOTIFY_BIN=/bin/true

echo; echo "== snapshot disk1 (recursive)"
zfs snapshot -r disk1@rbtest
u0=$(mib used disk1)
echo "  disk1 used before the run: $u0 MiB"

echo; echo "== real run"
bash "$ENGINE" run; rc=$?
settle
moved=$(( $(meta done_kib) / 1024 )); u1=$(mib used disk1); freed=$(( u0 - u1 ))
snap=$(zfs list -Hp -r -o usedbysnapshots disk1 | awk '{s+=$1} END {print int(s/1048576)}')
echo "  moved off disk1: $moved MiB   disk1 used after: $u1 MiB (freed $freed MiB)   held by snapshots: $snap MiB"
check "the run warns that disk1/movies has snapshots, not the root dataset" 'grep -q "WARNING: disk1/movies has [0-9]* ZFS snapshot" "$W/hist/$(st last_id)/rebalance.log" && ! grep -q "WARNING: disk[123] has" "$W/hist/$(st last_id)/rebalance.log"'
check "the run moved data off disk1" '[[ $rc == 0 && $(st last_result) == success ]] && (( moved > 100 ))'
check "#13: moving it freed almost nothing on disk1 (< 10% of $moved MiB)" '(( freed * 10 < moved ))'
check "#13: the moved data's space is now held by the snapshot" '(( snap * 10 >= moved * 9 ))'

echo; echo "== dry run again"
bash "$ENGINE" plan; rc=$?
n=$(cut -f3 "$W/run/plan.tsv" 2>/dev/null | grep -cx disk1)
echo "  moves planned off disk1: $n"
check "#13: disk1 still looks over target, so more of its data is planned to move" '[[ $rc == 0 ]] && (( n > 0 ))'
check "the dry-run summary notes the snapshots" '[[ $(st msg) == *"; disk1/movies has ZFS snapshots - moved files keep using space there"* ]]'

echo; echo "== destroy the snapshot"
zfs destroy -r disk1@rbtest
settle
u2=$(mib used disk1)
echo "  disk1 used after destroying it: $u2 MiB (freed $(( u1 - u2 )) MiB)"
check "only now is the moved data's space freed on disk1 (>= 90% of $moved MiB)" '(( (u1 - u2) * 10 >= moved * 9 ))'

echo
if (( FAILS )); then echo "$FAILS check(s) failed - log: $W/rb.log"; KEEP=1; exit 1; fi
echo "all checks passed: #13 reproduces on real ZFS"
