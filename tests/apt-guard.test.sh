#!/usr/bin/env bash
# files/pacemaker-apt-guard against stub crm_mon, crm_node, crm_attribute, systemctl and logger: maintenance before
# one stop of pacemaker and corosync together, refusals (quorum lost, another node in maintenance, self offline),
# non-cluster packages untouched, post restores the units and clears maintenance. Needs no cluster and no root.
set -uo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
GUARD=${GUARD:-$REPO/files/pacemaker-apt-guard}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/bin"
export PATH="$WORK/bin:$PATH" STUB="$WORK" PACEMAKER_APT_GUARD_CONF="$WORK/conf" PACEMAKER_APT_GUARD_STATE="$WORK/state"
printf "PATTERNS='corosync pacemaker sbd libqb'\nTIMEOUT=3\nPOLL=1\n" >"$WORK/conf"
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2], want [$3]" >&2; fails=$((fails + 1)); fi; }

# Cluster state lives in files: quorum, maint-<node>, online-<node>; every call is logged to $STUB/calls
cat >"$WORK/bin/crm_mon" <<'EOF'
#!/bin/sh
q=$(cat "$STUB/quorum"); echo "<current_dc present=\"true\" with_quorum=\"$q\"/>"
for n in hv-a hv-b hv-c; do
  echo "<node name=\"$n\" id=\"1\" online=\"$(cat "$STUB/online-$n")\" standby=\"false\" maintenance=\"$(cat "$STUB/maint-$n")\"/>"
done
EOF
cat >"$WORK/bin/crm_node" <<'EOF'
#!/bin/sh
echo hv-a
EOF
cat >"$WORK/bin/crm_attribute" <<'EOF'
#!/bin/sh
echo "crm_attribute $*" >>"$STUB/calls"
case "$*" in
  "--node hv-a --name maintenance --update true") echo true >"$STUB/maint-hv-a" ;;
  "--node hv-a --name maintenance --delete") echo false >"$STUB/maint-hv-a" ;;
  "--type crm_config --name shutdown-lock --query --quiet") sed -i '$d' "$STUB/calls"; [ -e "$STUB/lock" ] && cat "$STUB/lock" ;;
  "--type crm_config --name shutdown-lock --update true") echo true >"$STUB/lock" ;;
  "--type crm_config --name shutdown-lock --delete") rm -f "$STUB/lock" ;;
  *) exit 2 ;;
esac
EOF
cat >"$WORK/bin/systemctl" <<'EOF'
#!/bin/sh
[ "$1" = -q ] && shift
case $1 in
  is-active) [ -e "$STUB/active-$2" ] ;;
  stop) echo "systemctl $*" >>"$STUB/calls"; grep -q true "$STUB/maint-hv-a" && grep -q true "$STUB/lock" || echo "UNSAFE-STOP" >>"$STUB/calls"
        shift; for u in "$@"; do rm -f "$STUB/active-$u"; done; rm -f "$STUB/active-sbd" ;;
  start) echo "systemctl $*" >>"$STUB/calls"; shift; for u in "$@" corosync sbd; do touch "$STUB/active-$u"; done ;;
esac
EOF
printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/logger"
chmod +x "$WORK"/bin/*

reset() { # quorum maint-b maint-c online-a
  echo "$1" >"$WORK/quorum"; echo false >"$WORK/maint-hv-a"; echo "$2" >"$WORK/maint-hv-b"; echo "$3" >"$WORK/maint-hv-c"
  echo "$4" >"$WORK/online-hv-a"; echo true >"$WORK/online-hv-b"; echo true >"$WORK/online-hv-c"
  rm -f "$WORK/calls" "$WORK/state" "$WORK/lock" "$WORK"/active-*; touch "$WORK/active-corosync" "$WORK/active-pacemaker" "$WORK/active-sbd"
  : >"$WORK/calls"
}
DEBS=$'/var/cache/apt/archives/pacemaker_3.0.1-1_amd64.deb\n/var/cache/apt/archives/openssl_3.5.1-1_amd64.deb'
OTHER=$'/var/cache/apt/archives/openssl_3.5.1-1_amd64.deb\n/var/cache/apt/archives/zlib1g_1.3_amd64.deb'

reset true false false true
"$GUARD" pre <<<"$OTHER" 2>/dev/null; rc=$?
check "no cluster package: exit 0, nothing done" "$rc $(wc -l <"$WORK/calls")" "0 0"

reset true false false true
"$GUARD" pre <<<"$DEBS" 2>/dev/null; rc=$?
check "cluster package: exit 0" "$rc" 0
check "shutdown-lock and maintenance first, then pacemaker and corosync in one stop" "$(tr '\n' '|' <"$WORK/calls")" \
  "crm_attribute --type crm_config --name shutdown-lock --update true|crm_attribute --node hv-a --name maintenance --update true|systemctl stop pacemaker corosync|"
check "never pacemaker alone" "$(grep -cx 'systemctl stop pacemaker' "$WORK/calls")" 0
check "state records the units that ran" "$(tr '\n' ' ' <"$WORK/state")" "hv-a lock=unset corosync pacemaker sbd "
"$GUARD" pre <<<"$DEBS" 2>/dev/null; rc=$?
check "a second step with the stack already stopped: exit 0, no new call" "$rc $(wc -l <"$WORK/calls")" "0 3"

: >"$WORK/calls"
"$GUARD" post 2>/dev/null; rc=$?
check "post: exit 0" "$rc" 0
check "post: start, then maintenance cleared" "$(tr '\n' '|' <"$WORK/calls")" \
  "systemctl start pacemaker|crm_attribute --node hv-a --name maintenance --delete|crm_attribute --type crm_config --name shutdown-lock --delete|"
check "post: state removed, maintenance off, lock gone" "$([ -e "$WORK/state" ] && echo kept || echo gone) $(cat "$WORK/maint-hv-a") $([ -e "$WORK/lock" ] && echo lock || echo nolock)" "gone false nolock"

reset true false false true; echo true >"$WORK/lock"
"$GUARD" pre <<<"$DEBS" 2>/dev/null; : >"$WORK/calls"; "$GUARD" post 2>/dev/null
check "a shutdown-lock set before stays set" "$(grep -c shutdown-lock "$WORK/calls") $(cat "$WORK/lock")" "0 true"
: >"$WORK/calls"; "$GUARD" post 2>/dev/null; rc=$?
check "post without state: exit 0, nothing done" "$rc $(wc -l <"$WORK/calls")" "0 0"

for c in "quorum lost:false false false true" "another node in maintenance:true true false true" \
         "a third node in maintenance:true false true true" "this node offline:true false false false"; do
  # shellcheck disable=SC2086
  reset ${c#*:}
  "$GUARD" pre <<<"$DEBS" 2>/dev/null; rc=$?
  check "${c%%:*}: refused (exit 1), nothing done" "$rc $(wc -l <"$WORK/calls") $(cat "$WORK/maint-hv-a")" "1 0 false"
done

if ((fails)); then echo "$fails failed" >&2; exit 1; fi
echo "all passed"
