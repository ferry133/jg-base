#!/usr/bin/env bash
# Assert what daily-check's Longhorn volume-backup row (row 34) emits, per
# cluster state.
#
# ferry133/jg-base#299: row 6 reads the `daily-backup` CronJob's last success,
# and Longhorn's recurring job exits 0 when every volume fails. On jg-jiahd the
# backup target was a dead NAS from 2026-10-30; the nightly job logged
# `Failed to run volume job` for every volume, ended `Complete`, and row 6
# printed ✅ for about seven weeks with no Longhorn backup at all.
#
# The cases that must not regress:
#   * target unavailable -> fail (the jg-jiahd night), checked again below as a
#     cross-case assertion, because per-case expectations can all be edited to
#     match a broken row in one pass;
#   * an attached covered volume with no completed backup -> fail, naming
#     namespace/PVC;
#   * no Longhorn, or no target -> never fail.
#
# Like the sibling row guards it sources the real block out of the ConfigMap,
# so a copy here cannot drift from what the cluster runs. jq is the real jq,
# not a stub: the row's logic lives in a jq program, and stubbing it would
# test nothing.
#
# Usage: scripts/check-longhorn-backup-row.sh
#   exit 0 every case matches, 1 one did not, 2 cannot measure here
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CM="$ROOT/kubernetes/apps/base/monitoring/daily-check/app/configmap.yaml"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/lh-row.XXXXXX")" || { echo "cannot measure: mktemp failed"; exit 2; }
trap 'rm -rf "$WORK"' EXIT

command -v jq >/dev/null      || { echo "cannot measure: jq is missing"; exit 2; }
command -v python3 >/dev/null || { echo "cannot measure: python3 is missing"; exit 2; }
# The row parses timestamps with jq's fromdateiso8601; a jq without it would
# make every case read "unparseable" and this guard would report that as a
# row defect. Gate the instrument first.
[[ "$(jq -n '"2026-01-01T00:00:00Z" | fromdateiso8601')" == "1767225600" ]] \
  || { echo "cannot measure: this jq has no working fromdateiso8601"; exit 2; }

python3 - "$CM" "$WORK" <<'PY' || exit 2
import sys
from pathlib import Path
src = Path(sys.argv[1]).read_text().splitlines(True)
work = Path(sys.argv[2])
out, on, indent = [], False, None
for ln in src:
    if not on:
        if ln.strip().startswith("run-check.sh:") and ln.rstrip().endswith("|"):
            on = True
        continue
    if ln.strip() == "":
        out.append("\n"); continue
    cur = len(ln) - len(ln.lstrip())
    if indent is None:
        indent = cur
    if cur < indent:
        break
    out.append(ln[indent:])
s = "".join(out)
if not s:
    sys.exit("cannot measure: could not extract run-check.sh from the ConfigMap")
try:
    start = s.index("# 34. Longhorn volume backups")
    end = s.index("if [[ $FAIL_COUNT -gt 0 ]]; then", start)
except ValueError:
    sys.exit("cannot measure: could not locate row 34 in run-check.sh — markers moved")
blk = s[start:end]
for must in ("backuptargets.longhorn.io", "status.available", "backups.longhorn.io"):
    if must not in blk:
        sys.exit(f"located a block that never mentions {must} — wrong slice")
(work / "run-check.sh").write_text(s)
(work / "block.sh").write_text(blk)
PY

bash -n "$WORK/run-check.sh" || { echo "cannot measure: run-check.sh does not parse"; exit 2; }

NOW=1767225600            # 2026-01-01T00:00:00Z
H6="2025-12-31T18:00:00Z"
H6_FRAC="2025-12-31T18:00:00.123456Z"
H30="2025-12-30T18:00:00Z"
H70="2025-12-29T02:00:00Z"
H10="2025-12-31T14:00:00Z"
URL="nfs://10.0.0.1:/volume1/backup1/longhorn"
FAILED=0
declare -A GOT=()

# ── fixture builders ────────────────────────────────────────────────────────
# $1=url ("" for none)  $2=available (true|false|null)  $3=Unavailable message
bt() {
  local cond='[]'
  [[ "$2" != "true" ]] && cond="[{\"type\":\"Unavailable\",\"status\":\"True\",\"message\":\"$3\"}]"
  printf '{"items":[{"metadata":{"name":"default"},"spec":{"backupTargetURL":"%s"},"status":{"available":%s,"conditions":%s}}]}' "$1" "$2" "$cond"
}
# $1=name $2=task $3=groups JSON
rj() { printf '{"metadata":{"name":"%s"},"spec":{"task":"%s","groups":%s}}' "$1" "$2" "$3"; }
# $1=volume name $2=state $3=ns $4=pvc $5=labels JSON
# $6=creationTimestamp (optional; omitted = the field is absent)
vol() {
  local born=""
  [[ -n "${6:-}" ]] && born=",\"creationTimestamp\":\"$6\""
  printf '{"metadata":{"name":"%s","labels":%s%s},"status":{"state":"%s","kubernetesStatus":{"namespace":"%s","pvcName":"%s"}}}' "$1" "$5" "$born" "$2" "$3" "$4"
}
# $1=volume name $2=state $3=backupCreatedAt
bk() { printf '{"metadata":{"name":"backup-%s-%s","labels":{"backup-volume":"%s"}},"status":{"volumeName":"%s","state":"%s","backupCreatedAt":"%s"}}' "$1" "$RANDOM" "$1" "$1" "$2" "$3"; }
items() { local IFS=,; printf '{"items":[%s]}' "$*"; }

DEF='{"recurring-job-group.longhorn.io/default":"enabled"}'
JOB_DEFAULT="$(rj daily-backup backup '["default"]')"

# $1=label; env BT RJ VOL BK hold the four list bodies, or "ERR", or "NOCRD"
# $2=expected rows, one per line
run() {
  local label="$1" want="$2"
  ROWS=()
  record() { ROWS+=("[$1] $2${3:+ — $3}"); }
  date() { if [[ "$*" == "-u +%s" ]]; then echo "$NOW"; else command date "$@"; fi; }
  kubectl() {
    local res="" a
    for a in "$@"; do case "$a" in *.longhorn.io) res="$a" ;; esac; done
    local body
    case "$res" in
      backuptargets.longhorn.io) body="$BT" ;;
      recurringjobs.longhorn.io) body="$RJ" ;;
      volumes.longhorn.io)       body="$VOL" ;;
      backups.longhorn.io)       body="$BK" ;;
      *) echo "unexpected kubectl call: $*" >&2; return 1 ;;
    esac
    case "$body" in
      NOCRD) echo "error: the server doesn't have a resource type \"${res%%.*}\"" >&2; return 1 ;;
      ERR)   echo "Error from server (Forbidden): ${res%%.*}.longhorn.io is forbidden" >&2; return 1 ;;
      *)     printf '%s\n' "$body" ;;
    esac
  }

  # shellcheck disable=SC1091
  source "$WORK/block.sh"
  unset -f kubectl date record 2>/dev/null || true

  local got; got="$(printf '%s\n' "${ROWS[@]:-<no row>}")"
  GOT["$label"]="$got"
  if [[ "$got" == "$want" ]]; then
    printf 'PASS  %-22s -> %s\n' "$label" "$(echo "$got" | head -1 | cut -c1-90)"
  else
    printf 'FAIL  %-22s\n  got:\n%s\n  want:\n%s\n' "$label" "$got" "$want"
    FAILED=$((FAILED + 1))
  fi
}

# ── 0. the ordinary night, jg-jiahd's shape after e914843 ───────────────────
BT="$(bt "$URL" true)"; RJ="$(items "$JOB_DEFAULT")"
VOL="$(items "$(vol pvc-a attached db postgres-data "$DEF")" "$(vol pvc-b attached rakazo rakazo-data "$DEF")" "$(vol pvc-c detached linebot synophoto-sessions-local "$DEF")")"
BK="$(items "$(bk pvc-a Completed "$H30")" "$(bk pvc-a Completed "$H6")" "$(bk pvc-b Completed "$H6_FRAC")")"
run healthy \
"[ok] Longhorn volume backups — 2 of 2 attached volumes have a completed backup, oldest 6h ago (target $URL) | detached, so not backed up and not counted: linebot/synophoto-sessions-local"

# ── 1. THE case for #299: the target is gone ───────────────────────────────
# Volumes and backups are deliberately the healthy ones: whatever they say, an
# unavailable target is red.
BT="$(bt "nfs://10.9.2.13:/volume3/backup1/longhorn" false "error listing backup volume names: cannot mount nfs")"
run target-unavailable \
"[fail] Longhorn volume backups — backup target nfs://10.9.2.13:/volume3/backup1/longhorn is unavailable (status.available=false: error listing backup volume names: cannot mount nfs) — no volume backup can succeed, whatever the daily-backup CronJob reports"

BT='{"items":[{"metadata":{"name":"default"},"spec":{"backupTargetURL":"'"$URL"'"},"status":{}}]}'
run target-status-unset \
"[fail] Longhorn volume backups — backup target $URL is unavailable (status.available=unset) — no volume backup can succeed, whatever the daily-backup CronJob reports"

# ── 2. nothing to measure: never red ───────────────────────────────────────
BT=NOCRD
run no-longhorn \
"[skip] Longhorn volume backups — Longhorn is not installed on this cluster (no backuptargets.longhorn.io resource)"

BT="$(bt "" true)"
run no-target \
"[skip] Longhorn volume backups — no backup target is configured (BackupTarget default has no URL), so no volume backup was asked for — this is not a statement that volumes are protected"

BT='{"items":[]}'
run no-default-object \
"[skip] Longhorn volume backups — no backup target is configured (BackupTarget default has no URL), so no volume backup was asked for — this is not a statement that volumes are protected"

BT="$(bt "$URL" true)"; RJ='{"items":[]}'
run target-but-no-job \
"[skip] Longhorn volume backups — target $URL is available but no backup RecurringJob exists, so nothing schedules volume backups — the off state storage/longhorn/backup-ks.yaml describes; this row has nothing to measure"

# A snapshot job is not a backup job.
RJ="$(items "$(rj daily-snap snapshot '["default"]')")"
run snapshot-job-only \
"[skip] Longhorn volume backups — target $URL is available but no backup RecurringJob exists, so nothing schedules volume backups — the off state storage/longhorn/backup-ks.yaml describes; this row has nothing to measure"

RJ="$(items "$JOB_DEFAULT")"
VOL="$(items "$(vol pvc-c detached linebot synophoto-sessions-local "$DEF")")"
run all-detached \
"[skip] Longhorn volume backups — no attached volume is covered by a backup RecurringJob, so this row measured nothing | detached, so not backed up and not counted: linebot/synophoto-sessions-local"

# ── 3. could not look: warn, never skip and never ok ───────────────────────
BT=ERR
run rbac-lost-target \
"[warn] Longhorn volume backups — could not read backuptargets.longhorn.io (Error from server (Forbidden): backuptargets.longhorn.io is forbidden) — this row measured nothing"

BT="$(bt "$URL" true)"; BK=ERR
VOL="$(items "$(vol pvc-a attached db postgres-data "$DEF")")"
run rbac-lost-backups \
"[warn] Longhorn volume backups — target $URL is available, but could not list longhorn.io backups (RBAC or API error) — this row measured nothing about the volumes"

# ── 4. per-volume freshness ─────────────────────────────────────────────────
VOL="$(items "$(vol pvc-a attached db postgres-data "$DEF")" "$(vol pvc-b attached rakazo rakazo-data "$DEF")")"
BK="$(items "$(bk pvc-a Completed "$H6")" "$(bk pvc-b Error "$H6")")"
run no-completed-backup \
"[fail] Longhorn volume backups — rakazo/rakazo-data has no completed backup (1 of 2 attached volumes fresh; target $URL)"

BK="$(items "$(bk pvc-a Completed "$H6")" "$(bk pvc-b Completed "$H70")")"
run stale \
"[fail] Longhorn volume backups — rakazo/rakazo-data last backup 70h ago (1 of 2 attached volumes fresh; target $URL)"

BK="$(items "$(bk pvc-a Completed "$H6")" "$(bk pvc-b Completed "$H30")")"
run late \
"[warn] Longhorn volume backups — rakazo/rakazo-data last backup 30h ago (1 of 2 attached volumes fresh; target $URL)"

BK="$(items "$(bk pvc-a Completed "$H6")" "$(bk pvc-b Completed "yesterday")")"
run unparseable \
"[warn] Longhorn volume backups — rakazo/rakazo-data backup time unparseable (yesterday) (1 of 2 attached volumes fresh; target $URL)"

BK="$(items "$(bk pvc-a Completed "$H70")" "$(bk pvc-b Completed "$H30")")"
run fail-and-warn \
"[fail] Longhorn volume backups — db/postgres-data last backup 70h ago | also: rakazo/rakazo-data last backup 30h ago (0 of 2 attached volumes fresh; target $URL)"

# ── 5. group membership is Longhorn's rule, not "every volume" ─────────────
# No recurring-job label at all -> group default. Own group "other" -> not in a
# job that only names "default". A direct job label -> in that job.
VOL="$(items \
  "$(vol pvc-a attached db postgres-data '{}')" \
  "$(vol pvc-b attached rakazo rakazo-data '{"recurring-job-group.longhorn.io/other":"enabled"}')" \
  "$(vol pvc-d attached mqtt mosquitto-data-local '{"recurring-job.longhorn.io/daily-backup":"enabled"}')")"
BK="$(items "$(bk pvc-a Completed "$H6")" "$(bk pvc-d Completed "$H6")")"
run membership \
"[ok] Longhorn volume backups — 2 of 2 attached volumes have a completed backup, oldest 6h ago (target $URL) | in no backup RecurringJob: rakazo/rakazo-data"

# ── 6. #301: a volume created after the last nightly run ───────────────────
# No backup and created 10h ago: the job has not reached it yet -> warn. The
# same volume created 30h ago has missed a run -> fail. Without a creation
# time the row cannot tell, so it stays fail (the #299 behaviour).
VOL="$(items "$(vol pvc-a attached db postgres-data "$DEF")" "$(vol pvc-n attached rakazo rakazo-new "$DEF" "$H10")")"
BK="$(items "$(bk pvc-a Completed "$H6")")"
run new-volume \
"[warn] Longhorn volume backups — rakazo/rakazo-new has no backup yet (volume created 10h ago, before its first nightly run) (1 of 2 attached volumes fresh; target $URL)"

VOL="$(items "$(vol pvc-a attached db postgres-data "$DEF")" "$(vol pvc-n attached rakazo rakazo-new "$DEF" "$H30")")"
run old-volume-no-backup \
"[fail] Longhorn volume backups — rakazo/rakazo-new has no completed backup (1 of 2 attached volumes fresh; target $URL)"

# ── 7. #301: the cause survives the 200-char cut ────────────────────────────
# Shape of jg-jiahd's captured message (FO2 [8d6861], 2026-12-17): a long
# engine-binary path first, then ONE `mount.nfs4:` line per NFS version tried
# (4.2, 4.1, 4.0). The first line is "Protocol not supported" because that NAS
# has no 4.2; the cause is in the other two. A row that takes the first line
# names the wrong cause — 19ff823 did, and a one-line fixture could not see it.
P="/var/lib/longhorn/engine-binaries/longhornio-longhorn-engine-v1.12.0/longhorn"
M="/var/lib/longhorn-backupstore-mounts/10_9_2_13/volume3/backup1/longhorn"
LONG="failed to list backup volumes: failed to execute: $P [$P backup ls --volume-only nfs://10.9.2.13:/volume3/backup1/longhorn], output Cannot mount using NFSv4\\nOutput: mount.nfs4: Protocol not supported for 10.9.2.13:/volume3/backup1/longhorn on $M\\nOutput: mount.nfs4: Operation not permitted for 10.9.2.13:/volume3/backup1/longhorn on $M\\nOutput: mount.nfs4: Operation not permitted for 10.9.2.13:/volume3/backup1/longhorn on $M\\n, error exit status 1"
BT="$(bt "nfs://10.9.2.13:/volume3/backup1/longhorn" false "$LONG")"
run cause-kept \
"[fail] Longhorn volume backups — backup target nfs://10.9.2.13:/volume3/backup1/longhorn is unavailable (status.available=false: mount.nfs: Operation not permitted; Protocol not supported) — no volume backup can succeed, whatever the daily-backup CronJob reports"

# A message with no mount.nfs in it is passed through (then cut at 200).
BT="$(bt "$URL" false "dial tcp 10.0.0.1:2049: i/o timeout")"
run cause-other \
"[fail] Longhorn volume backups — backup target $URL is unavailable (status.available=false: dial tcp 10.0.0.1:2049: i/o timeout) — no volume backup can succeed, whatever the daily-backup CronJob reports"

# ── cross-case: the two that must never be green ────────────────────────────
for c in target-unavailable no-completed-backup stale; do
  [[ "${GOT[$c]:-}" == "[fail]"* ]] || { echo "CROSS-CHECK FAIL: case $c is not [fail] — #299 is back"; FAILED=$((FAILED + 1)); }
done
for c in no-longhorn no-target no-default-object target-but-no-job; do
  [[ "${GOT[$c]:-}" != "[fail]"* ]] || { echo "CROSS-CHECK FAIL: case $c is red on a cluster with nothing to back up"; FAILED=$((FAILED + 1)); }
done

if (( FAILED > 0 )); then
  echo "$FAILED case(s) failed"
  exit 1
fi
echo "all cases match"
