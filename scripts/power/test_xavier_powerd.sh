#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=$DIR/xavier-powerd

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

SYS=$TMP/sys
DBG=$TMP/dbg
PSTAT=$TMP/stat
CONF=$TMP/power.conf

mkdir -p "$SYS/devices/platform/bus@0/17000000.gpu/power" \
         "$SYS/devices/platform/15480000.nvdec/power" \
         "$DBG/emc" "$DBG/bpmp/debug/clk/emc"

echo "suspended" >"$SYS/devices/platform/bus@0/17000000.gpu/power/runtime_status"
echo "suspended" >"$SYS/devices/platform/15480000.nvdec/power/runtime_status"
echo "665600000 1331200000 1600000000" >"$DBG/emc/available_rates"
echo "1331200000" >"$DBG/emc/min_rate"
echo "1331200000" >"$DBG/emc/max_rate"
echo "1331200000" >"$DBG/bpmp/debug/clk/emc/rate"
printf 'cpu  1000 0 200 10000 0 0 0 0 0 0\n' >"$PSTAT"
printf 'EMC_DYNAMIC=0\n' >"$CONF"

pass=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { pass=$((pass + 1)); }

# 1. EMC_DYNAMIC=0 leaves EMC untouched
bash "$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" --proc-stat "$PSTAT" --conf "$CONF" --idle-polls 1 --once -q daemon
[[ $(cat "$DBG/emc/min_rate") == 1331200000 ]] || fail "disabled daemon mutated EMC"
ok

# 2. EMC_DYNAMIC=1 in daemon drops EMC on idle, restores on active NVDEC, restores on exit
printf 'EMC_DYNAMIC=1\n' >"$CONF"
bash "$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" --proc-stat "$PSTAT" --conf "$CONF" \
  --interval 0.1 --idle-polls 1 -q daemon &
dpid=$!
for _ in $(seq 1 30); do
  [[ $(cat "$DBG/emc/min_rate") == 665600000 ]] && break
  sleep 0.1
done
[[ $(cat "$DBG/emc/min_rate") == 665600000 ]] || { kill "$dpid" 2>/dev/null || true; fail "idle EMC did not drop to 665.6 MHz"; }
ok

# Trigger NVDEC activity -> immediate restore to 1331.2 MHz
echo "active" >"$SYS/devices/platform/15480000.nvdec/power/runtime_status"
for _ in $(seq 1 30); do
  [[ $(cat "$DBG/emc/min_rate") == 1331200000 ]] && break
  sleep 0.1
done
[[ $(cat "$DBG/emc/min_rate") == 1331200000 ]] || { kill "$dpid" 2>/dev/null || true; fail "active NVDEC did not restore EMC 1331.2 MHz"; }
ok

# Drop back idle -> 665.6 MHz, then SIGTERM restores 1331.2 MHz via trap
echo "suspended" >"$SYS/devices/platform/15480000.nvdec/power/runtime_status"
for _ in $(seq 1 30); do
  [[ $(cat "$DBG/emc/min_rate") == 665600000 ]] && break
  sleep 0.1
done
[[ $(cat "$DBG/emc/min_rate") == 665600000 ]] || { kill "$dpid" 2>/dev/null || true; fail "second idle did not re-drop EMC"; }
kill -TERM "$dpid"
wait "$dpid" || true
[[ $(cat "$DBG/emc/min_rate") == 1331200000 ]] || fail "SIGTERM trap did not restore EMC 1331.2 MHz"
ok

# 3. status --json reports configuration cleanly
echo "active" >"$SYS/devices/platform/bus@0/17000000.gpu/power/runtime_status"
j=$(bash "$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" --conf "$CONF" status --json)
python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
assert d["emc_dynamic"] == 1 and d["emc_cur_hz"] == 1331200000 and "17000000.gpu" in d["active_engines"], d
' <<<"$j" || fail "status json mismatch: $j"
ok

echo "test_xavier_powerd.sh: $pass/$pass checks PASS"
