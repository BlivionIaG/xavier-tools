#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Off-board fixture test suite for xavier-power.sh (never touches /sys or any board).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=$HERE/xavier-power.sh

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

SYS=$TMP/sys
DBG=$TMP/debug
mkdir -p \
  "$SYS/class/hwmon/hwmon2" "$SYS/class/hwmon/hwmon3" "$SYS/class/hwmon/hwmon1" \
  "$SYS/class/thermal/thermal_zone0" "$SYS/class/thermal/cooling_device0" \
  "$SYS/devices/system/cpu/cpu0/cpufreq" "$SYS/devices/system/cpu/cpu2/cpufreq" \
  "$SYS/devices/system/cpu/cpu4/cpufreq" "$SYS/devices/system/cpu/cpu6/cpufreq" \
  "$SYS/class/devfreq/17000000.gpu/device/power" \
  "$SYS/module/pcie_aspm/parameters" \
  "$DBG/bpmp/debug/clk/emc"

for i in 1 2 3 4 5 6 7; do
  mkdir -p "$SYS/devices/system/cpu/cpu$i"
  echo 1 >"$SYS/devices/system/cpu/cpu$i/online"
done
echo "0-7" >"$SYS/devices/system/cpu/online"

# hwmon2: GPU, CPU, SOC
echo ina3221 >"$SYS/class/hwmon/hwmon2/name"
echo GPU >"$SYS/class/hwmon/hwmon2/in1_label"; echo 20120 >"$SYS/class/hwmon/hwmon2/in1_input"; echo 0 >"$SYS/class/hwmon/hwmon2/curr1_input"
echo CPU >"$SYS/class/hwmon/hwmon2/in2_label"; echo 20120 >"$SYS/class/hwmon/hwmon2/in2_input"; echo 40 >"$SYS/class/hwmon/hwmon2/curr2_input"
echo SOC >"$SYS/class/hwmon/hwmon2/in3_label"; echo 20120 >"$SYS/class/hwmon/hwmon2/in3_input"; echo 104 >"$SYS/class/hwmon/hwmon2/curr3_input"

# hwmon3: CV, VDDRQ, SYS5V
echo ina3221 >"$SYS/class/hwmon/hwmon3/name"
echo CV >"$SYS/class/hwmon/hwmon3/in1_label"; echo 20128 >"$SYS/class/hwmon/hwmon3/in1_input"; echo 0 >"$SYS/class/hwmon/hwmon3/curr1_input"
echo VDDRQ >"$SYS/class/hwmon/hwmon3/in2_label"; echo 20120 >"$SYS/class/hwmon/hwmon3/in2_input"; echo 16 >"$SYS/class/hwmon/hwmon3/curr2_input"
echo SYS5V >"$SYS/class/hwmon/hwmon3/in3_label"; echo 5008 >"$SYS/class/hwmon/hwmon3/in3_input"; echo 392 >"$SYS/class/hwmon/hwmon3/curr3_input"

# fan & thermal
echo pwmfan >"$SYS/class/hwmon/hwmon1/name"; echo 0 >"$SYS/class/hwmon/hwmon1/pwm1"; echo 1 >"$SYS/class/hwmon/hwmon1/pwm1_enable"
echo CPU-therm >"$SYS/class/thermal/thermal_zone0/type"; echo 45000 >"$SYS/class/thermal/thermal_zone0/temp"
echo pwm-fan >"$SYS/class/thermal/cooling_device0/type"; echo 0 >"$SYS/class/thermal/cooling_device0/cur_state"; echo 3 >"$SYS/class/thermal/cooling_device0/max_state"

# cpufreq
for c in 0 2 4 6; do
  cp="$SYS/devices/system/cpu/cpu$c/cpufreq"
  echo schedutil >"$cp/scaling_governor"
  echo 115200 >"$cp/scaling_min_freq"
  echo 192000 >"$cp/scaling_cur_freq"
  echo 2265600 >"$cp/scaling_max_freq"
  echo "115200 1190400 1420800 1804800 2112000 2188800 2265600" >"$cp/scaling_available_frequencies"
done

# gpu devfreq + power
df="$SYS/class/devfreq/17000000.gpu"
echo nvhost_podgov >"$df/governor"
echo 318750000 >"$df/min_freq"
echo 318750000 >"$df/cur_freq"
echo 1377000000 >"$df/max_freq"
echo "114750000 318750000 522750000 675750000 905250000 1377000000" >"$df/available_frequencies"
echo 0 >"$df/device/railgate_enable"
echo 0 >"$df/device/elpg_enable"
echo 1 >"$df/device/slcg_enable"
echo 1 >"$df/device/blcg_enable"
echo 1 >"$df/device/elcg_enable"
echo on >"$df/device/power/control"
echo active >"$df/device/power/runtime_status"

echo 1331200000 >"$DBG/bpmp/debug/clk/emc/rate"
echo "[default] performance powersave powersupersave" >"$SYS/module/pcie_aspm/parameters/policy"

pass=0
ok() { pass=$((pass + 1)); }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. status text
out=$(bash "$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" status)
grep -q "TOTAL    sum" <<<"$out" || fail "status missing TOTAL"
grep -q "5182 mW (5.18 W)" <<<"$out" || fail "status wrong sum: $out"
grep -q "cpuidle states : 0" <<<"$out" || fail "status missing cpuidle 0 note"
ok

# 2. status --json
jout=$(bash "$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" status --json)
python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
assert d["total_power_mw"] == 5182, d["total_power_mw"]
assert len(d["rails"]) == 6
assert d["gpu"]["max_hz"] == 1377000000
' <<<"$jout" || fail "json parse/values failed: $jout"
ok

# 3. list
lout=$(bash "$SCRIPT" list)
grep -q "MODE_15W_DESKTOP" <<<"$lout" || fail "list missing MODE_15W_DESKTOP"
grep -q "MODE_10W" <<<"$lout" || fail "list missing MODE_10W"
ok

# 4. watch (1s, 1s interval)
wout=$(bash "$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" watch 1 1)
grep -q "TOTAL    min=5.18 W" <<<"$wout" || fail "watch output unexpected: $wout"
ok

# 5. MAXN refusal without --allow-maxn
if bash "$SCRIPT" --sysfs-root "$SYS" profile MAXN >/dev/null 2>&1; then
  fail "MAXN should be refused without --allow-maxn"
fi
ok

# 6. profile --dry-run leaves fixture untouched
bash "$SCRIPT" --sysfs-root "$SYS" profile MODE_15W_DESKTOP --dry-run >/dev/null
[[ $(cat "$SYS/devices/system/cpu/cpu4/online") == 1 ]] || fail "dry-run mutated cpu4"
[[ $(cat "$df/max_freq") == 1377000000 ]] || fail "dry-run mutated gpu max_freq"
ok

# 7. apply MODE_15W_DESKTOP against fixture
bash "$SCRIPT" --sysfs-root "$SYS" profile MODE_15W_DESKTOP --aspm powersave >/dev/null
[[ $(cat "$SYS/devices/system/cpu/cpu3/online") == 1 ]] || fail "cpu3 should be online"
[[ $(cat "$SYS/devices/system/cpu/cpu4/online") == 0 ]] || fail "cpu4 should be offline"
[[ $(cat "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_max_freq") == 2188800 ]] || fail "cpu0 max_freq mismatch"
[[ $(cat "$df/min_freq") == 318750000 ]] || fail "gpu min_freq mismatch"
[[ $(cat "$df/max_freq") == 675750000 ]] || fail "gpu max_freq mismatch"
[[ $(cat "$df/device/power/control") == auto ]] || fail "gpu power/control mismatch"
[[ $(cat "$df/device/railgate_enable") == 1 ]] || fail "railgate_enable mismatch"
[[ $(cat "$df/device/elpg_enable") == 1 ]] || fail "elpg_enable mismatch"
[[ $(cat "$SYS/module/pcie_aspm/parameters/policy") == powersave ]] || fail "aspm policy mismatch"
ok

# 8. apply MAXN with --allow-maxn restores 8 cores + 1377 MHz
bash "$SCRIPT" --sysfs-root "$SYS" profile 0 --allow-maxn >/dev/null
[[ $(cat "$SYS/devices/system/cpu/cpu7/online") == 1 ]] || fail "cpu7 should be online under MAXN"
[[ $(cat "$df/max_freq") == 1377000000 ]] || fail "gpu max_freq should be 1377 MHz under MAXN"
ok

# 9. cpuidle state0 + state1 readout in text and --json
mkdir -p "$SYS/devices/system/cpu/cpu0/cpuidle/state0" "$SYS/devices/system/cpu/cpu0/cpuidle/state1"
echo "WFI" >"$SYS/devices/system/cpu/cpu0/cpuidle/state0/name"
echo 120 >"$SYS/devices/system/cpu/cpu0/cpuidle/state0/usage"
echo 25000 >"$SYS/devices/system/cpu/cpu0/cpuidle/state0/time"
echo "c7" >"$SYS/devices/system/cpu/cpu0/cpuidle/state1/name"
echo 45 >"$SYS/devices/system/cpu/cpu0/cpuidle/state1/usage"
echo 1500000 >"$SYS/devices/system/cpu/cpu0/cpuidle/state1/time"

idle_out=$(bash "$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" status)
grep -q "cpuidle states : 2" <<<"$idle_out" || fail "status missing cpuidle states : 2: $idle_out"
grep -q "state0   WFI" <<<"$idle_out" || fail "status missing state0 WFI: $idle_out"
grep -q "time=25.00 ms" <<<"$idle_out" || fail "status missing state0 ms: $idle_out"
grep -q "state1   c7" <<<"$idle_out" || fail "status missing state1 c7: $idle_out"
grep -q "time=1500.00 ms" <<<"$idle_out" || fail "status missing state1 ms: $idle_out"

idle_json=$(bash "$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" status --json)
python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
assert d["cpu"]["cpuidle_states"] == 2
ci = d["cpu"]["cpuidle"]
assert len(ci) == 2
assert ci[0] == {"state": "state0", "name": "WFI", "usage": 120, "time_us": 25000}, ci[0]
assert ci[1] == {"state": "state1", "name": "c7", "usage": 45, "time_us": 1500000}, ci[1]
' <<<"$idle_json" || fail "cpuidle json failed: $idle_json"
ok

# 10. eco convenience alias (maps to MODE_10W + ASPM powersave + media low)
echo default >"$SYS/module/pcie_aspm/parameters/policy"
bash "$SCRIPT" --sysfs-root "$SYS" eco >/dev/null
[[ $(cat "$SYS/devices/system/cpu/cpu1/online") == 1 ]] || fail "eco: cpu1 should be online"
[[ $(cat "$SYS/devices/system/cpu/cpu2/online") == 0 ]] || fail "eco: cpu2 should be offline"
[[ $(cat "$df/max_freq") == 522750000 ]] || fail "eco: gpu max_freq mismatch"
[[ $(cat "$SYS/module/pcie_aspm/parameters/policy") == powersave ]] || fail "eco: aspm should default to powersave"
ok

# 11. media devfreq telemetry & scaling + 15w-perf / 15w-stock + --persist / apply-saved
for eng in 15480000.nvdec 154c0000.nvenc 15340000.vic; do
  mdf="$SYS/class/devfreq/$eng"
  mdev="$SYS/devices/platform/17000000.gpu/../$eng"
  mkdir -p "$mdf/userspace" "$SYS/devices/platform/$eng/power"
  ln -s "$SYS/devices/platform/$eng" "$mdf/device"
  echo "userspace" >"$mdf/governor"
  echo "userspace simple_ondemand" >"$mdf/available_governors"
  echo "115200000 537600000 1075200000" >"$mdf/available_frequencies"
  echo 115200000 >"$mdf/min_freq"
  echo 1075200000 >"$mdf/max_freq"
  echo 1075200000 >"$mdf/cur_freq"
  echo 1075200000 >"$mdf/userspace/set_freq"
  echo "auto" >"$SYS/devices/platform/$eng/power/control"
  echo "suspended" >"$SYS/devices/platform/$eng/power/runtime_status"
done

mjson=$(bash "$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" status --json)
python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
assert len(d["media"]) == 3, d["media"]
assert d["media"][0]["engine"] == "15480000.nvdec"
assert d["media"][0]["runtime_status"] == "suspended"
' <<<"$mjson" || fail "media json failed: $mjson"

CONF="$TMP/power.conf"
bash "$SCRIPT" --sysfs-root "$SYS" --conf "$CONF" -q profile 15w-perf --persist
[[ $(cat "$SYS/devices/system/cpu/cpu7/online") == 1 ]] || fail "15w-perf: cpu7 should be online"
[[ $(cat "$df/max_freq") == 675750000 ]] || fail "15w-perf: gpu max_freq should stay 675.75 MHz"
[[ $(cat "$SYS/class/devfreq/15480000.nvdec/max_freq") == 1075200000 ]] || fail "15w-perf: media max mismatch"
grep -q '^POWER_PROFILE=MODE_15W_PERF$' "$CONF" || fail "persist missing POWER_PROFILE"

bash "$SCRIPT" --sysfs-root "$SYS" profile 15w-stock -q
[[ $(cat "$SYS/devices/system/cpu/cpu4/online") == 0 ]] || fail "15w-stock: cpu4 should be offline"
bash "$SCRIPT" --sysfs-root "$SYS" --conf "$CONF" -q apply-saved
[[ $(cat "$SYS/devices/system/cpu/cpu7/online") == 1 ]] || fail "apply-saved did not restore MODE_15W_PERF"
ok

# 12. >15W profile refused without --allow-maxn & direct platform/17000000.gpu fallback
if bash "$SCRIPT" --sysfs-root "$SYS" profile MODE_30W_ALL >/dev/null 2>&1; then
  fail "MODE_30W_ALL should be refused without --allow-maxn"
fi
mv "$df/device" "$SYS/devices/platform/17000000.gpu"
fjson=$(bash "$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" status --json)
python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
assert d["gpu"]["railgate"] == "1" and d["gpu"]["power_control"] == "auto", d["gpu"]
' <<<"$fjson" || fail "platform/17000000.gpu fallback failed"
ok

echo "test_xavier_power.sh: $pass/$pass checks PASS"
