#!/usr/bin/env bash
# Every EnvoyProxy in envoy-gateway/app/envoy.yaml keeps rakazo's screen
# capability URLs (/novnc/session/...) out of its access log.
#
# Why (jg-extras#41): Envoy Gateway's default access log writes the request
# path (x-envoy-origin-path) to stdout. Under /novnc/session/ that path IS
# the authorization to view and drive a bot's computer, and upstream requires
# it be kept out of every proxy's logs (elie222/rakazo
# docs/self-host-kubernetes.md v0.21.0). Both gateways need it: rakazo is
# served on envoy-internal already, and on envoy-external once a cluster
# turns RAKAZO_EXTERNAL on.
#
# What this asserts, per EnvoyProxy: accessLog is not disabled-by-omission
# (settings present), every setting carries the exclusion expression
# verbatim, and every setting has a stdout File sink. A second setting
# without the match would log the path through the other door, so EVERY
# setting is checked, not "at least one".
#
# NOT asserted: that Envoy evaluates the expression as intended. That was run
# once through egctl v1.7.0 `x translate` (the PR that added this guard) and
# is measured on a cluster by jg-extras#41 acceptance (f); this file only
# keeps the text from drifting.
#
# Usage: scripts/check-envoy-accesslog-novnc.sh [--self-test]
#   exit 0 pass, 1 fail, 2 cannot measure
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REL=kubernetes/apps/base/network/envoy-gateway/app/envoy.yaml
WANT="!request.path.startsWith('/novnc/session/')"
YQ="${YQ:-yq}"

check() {
  local f="$1/$REL" fail=0 names n
  command -v "${YQ%% *}" >/dev/null 2>&1 || { echo "cannot measure: yq not found"; return 2; }
  [[ -r "$f" ]] || { echo "cannot measure: $REL not readable"; return 2; }
  names="$($YQ 'select(.kind == "EnvoyProxy") | .metadata.name' "$f" 2>/dev/null | grep -v '^---$')"
  n="$(grep -c . <<<"$names")"
  # Two today (envoy, envoy-external). Fewer means the reader broke or one was
  # deleted; either way "all pass" would be about fewer proxies than exist.
  [[ "$n" -ge 2 ]] || { echo "cannot measure: read $n EnvoyProxy objects from $REL, expected at least 2"; return 2; }
  local p s settings ms sink
  for p in $names; do
    settings="$(P="$p" $YQ 'select(.kind == "EnvoyProxy" and .metadata.name == strenv(P)) | .spec.telemetry.accessLog.settings | length' "$f")"
    if [[ -z "$settings" || "$settings" == 0 || "$settings" == null ]]; then
      echo "FAIL $p: no accessLog settings, so Envoy Gateway's default logs every path, /novnc/session/ included"; fail=1; continue
    fi
    for ((s = 0; s < settings; s++)); do
      ms="$(P="$p" I="$s" $YQ 'select(.kind == "EnvoyProxy" and .metadata.name == strenv(P)) | .spec.telemetry.accessLog.settings[env(I)].matches[]' "$f")"
      sink="$(P="$p" I="$s" $YQ 'select(.kind == "EnvoyProxy" and .metadata.name == strenv(P)) | .spec.telemetry.accessLog.settings[env(I)].sinks[] | select(.type == "File") | .file.path' "$f")"
      if ! grep -qxF -- "$WANT" <<<"$ms"; then
        echo "FAIL $p setting $s: does not carry the exclusion $WANT (matches: ${ms:-none})"; fail=1
      elif [[ "$(grep -c . <<<"$ms")" -ne 1 ]]; then
        # Matches are OR-ed: any other expression that is true for a
        # /novnc/session/ request logs it anyway.
        echo "FAIL $p setting $s: has other match expressions besides the exclusion; matches are OR-ed, so any of them can log the path"; fail=1
      elif [[ "$sink" != /dev/stdout ]]; then
        echo "FAIL $p setting $s: no File sink to /dev/stdout (got '${sink:-none}')"; fail=1
      fi
    done
  done
  [[ $fail -eq 0 ]] && echo "ok   accesslog: all $n EnvoyProxy objects ($(tr '\n' ' ' <<<"$names" | sed 's/ $//')) exclude /novnc/session/ in every setting"
  return $fail
}

if [[ "${1:-}" != "--self-test" ]]; then check "$ROOT"; exit $?; fi

W="$(mktemp -d "${TMPDIR:-/tmp}/envoy-accesslog.XXXXXX")" || { echo "cannot measure: no temp dir"; exit 2; }
trap 'rm -rf "$W"' EXIT
reset() { mkdir -p "$W/$(dirname "$REL")" && cp "$ROOT/$REL" "$W/$REL"; }
# plant OLD NEW NTH: replace the NTH occurrence (1-based) of OLD; exit 2 if
# it is not there, so a mutation that did not apply cannot read as a guard
# that missed it.
plant() {
  python3 - "$W/$REL" "$1" "$2" "$3" <<'PY' || { echo "cannot measure: mutation did not apply"; exit 2; }
import sys
p, old, new, nth = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
s = open(p).read()
i = -1
for _ in range(nth):
    i = s.find(old, i + 1)
    if i < 0: sys.exit(1)
open(p, "w").write(s[:i] + new + s[i + len(old):])
PY
}
reset; out="$(check "$W")"; rc=$?
if [[ $rc -eq 0 ]]; then echo "PASS  0 unmodified copy passes"; else echo "FAIL  0 unmodified copy: rc=$rc $out"; exit 1; fi

M="            - \"$WANT\""
CASES=(
  "1 envoy-external loses the exclusion|$M|            - \"true\"|2|FAIL envoy-external setting 0: does not carry"
  "2 envoy (internal) loses the exclusion|$M|            - \"true\"|1|FAIL envoy setting 0: does not carry"
  "3 prefix widened to /novnc/|/novnc/session/')\"|/novnc/')\"|2|FAIL envoy-external setting 0: does not carry"
  "4 a second OR-ed match is added|$M|$M
            - \"request.method == 'GET'\"|2|FAIL envoy-external setting 0: has other match expressions"
  "5 sink moved off stdout|path: /dev/stdout|path: /tmp/access.log|1|FAIL envoy setting 0: no File sink"
)
rc=0
for c in "${CASES[@]}"; do
  IFS='|' read -r -d '' name old new nth want <<<"$c"; want="${want%$'\n'}"
  reset; plant "$old" "$new" "$nth"
  out="$(check "$W")"; mrc=$?
  if [[ $mrc -eq 1 ]] && grep -qF -- "$want" <<<"$out"; then echo "PASS  $name  ->  $(grep -F -- "$want" <<<"$out" | head -1)"
  else echo "FAIL  $name: rc=$mrc, wanted 1 with \"$want\""; sed 's/^/        /' <<<"$out"; rc=1; fi
done
# 6: the whole accessLog block deleted from envoy-external.
reset; python3 - "$W/$REL" <<'PY' || { echo "cannot measure: block deletion did not apply"; exit 2; }
import sys, re
p = sys.argv[1]; s = open(p).read()
blk = re.findall(r"    accessLog:\n(?:      .*\n|        .*\n)+", s)
if len(blk) != 2: sys.exit(1)
i = s.rfind(blk[1]); open(p, "w").write(s[:i] + s[i + len(blk[1]):])
PY
out="$(check "$W")"; mrc=$?
if [[ $mrc -eq 1 ]] && grep -qF "FAIL envoy-external: no accessLog settings" <<<"$out"; then echo "PASS  6 envoy-external accessLog block deleted  ->  FAIL envoy-external: no accessLog settings"
else echo "FAIL  6 block deleted: rc=$mrc $out"; rc=1; fi
# 7: no yq is "cannot measure", never a pass.
reset; out="$(YQ=/nonexistent/yq check "$W")"; mrc=$?
if [[ $mrc -eq 2 ]]; then echo "PASS  7 no yq -> 2 (cannot measure)"; else echo "FAIL  7: rc=$mrc $out"; rc=1; fi
[[ $rc -eq 0 ]] && echo "ok — self-test: clean copy passes, 6 planted mistakes each fail for their own reason, missing yq is 2"
exit $rc
