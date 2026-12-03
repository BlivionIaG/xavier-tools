#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Off-board fixture test suite for xavier-smi (never touches /sys, /proc, or any board).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=$HERE/xavier-smi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

SYS=$TMP/sys
DBG=$TMP/debug
PROC=$TMP/proc
CUDA=$TMP/cuda

mkdir -p \
  "$SYS/class/hwmon/hwmon1" "$SYS/class/hwmon/hwmon2" "$SYS/class/hwmon/hwmon3" \
  "$SYS/class/thermal/thermal_zone0" "$SYS/class/thermal/thermal_zone1" "$SYS/class/thermal/thermal_zone2" \
  "$SYS/class/thermal/cooling_device0" \
  "$SYS/class/devfreq/17000000.gpu/device/power" \
  "$DBG/bpmp/debug/clk/emc" \
  "$PROC/sys/kernel" \
  "$PROC/1234/fd" \
  "$PROC/5678/fd" \
  "$CUDA"

echo "7.3.6-xavier1-gpu" >"$PROC/sys/kernel/osrelease"
cat >"$PROC/meminfo" <<'EOF'
MemTotal:       32768000 kB
MemFree:        24000000 kB
MemAvailable:   28672000 kB
CmaTotal:         524288 kB
CmaFree:          409600 kB
EOF

# CUDA version.json fixture
cat >"$CUDA/version.json" <<'EOF'
{
  "cuda": {
    "name": "CUDA SDK",
    "version": "12.2.2"
  }
}
EOF

# INA3221 rails (total = 0 + 805 + 2092 + 0 + 322 + 1963 = 5182 mW -> 5.18 W)
echo ina3221 >"$SYS/class/hwmon/hwmon2/name"
echo GPU >"$SYS/class/hwmon/hwmon2/in1_label"; echo 20120 >"$SYS/class/hwmon/hwmon2/in1_input"; echo 0 >"$SYS/class/hwmon/hwmon2/curr1_input"
echo CPU >"$SYS/class/hwmon/hwmon2/in2_label"; echo 20120 >"$SYS/class/hwmon/hwmon2/in2_input"; echo 40 >"$SYS/class/hwmon/hwmon2/curr2_input"
echo SOC >"$SYS/class/hwmon/hwmon2/in3_label"; echo 20120 >"$SYS/class/hwmon/hwmon2/in3_input"; echo 104 >"$SYS/class/hwmon/hwmon2/curr3_input"

echo ina3221 >"$SYS/class/hwmon/hwmon3/name"
echo CV >"$SYS/class/hwmon/hwmon3/in1_label"; echo 20128 >"$SYS/class/hwmon/hwmon3/in1_input"; echo 0 >"$SYS/class/hwmon/hwmon3/curr1_input"
echo VDDRQ >"$SYS/class/hwmon/hwmon3/in2_label"; echo 20120 >"$SYS/class/hwmon/hwmon3/in2_input"; echo 16 >"$SYS/class/hwmon/hwmon3/curr2_input"
echo SYS5V >"$SYS/class/hwmon/hwmon3/in3_label"; echo 5008 >"$SYS/class/hwmon/hwmon3/in3_input"; echo 392 >"$SYS/class/hwmon/hwmon3/curr3_input"

# Thermals & fan
echo CPU-therm >"$SYS/class/thermal/thermal_zone0/type"; echo 45000 >"$SYS/class/thermal/thermal_zone0/temp"
echo GPU-therm >"$SYS/class/thermal/thermal_zone1/type"; echo 44500 >"$SYS/class/thermal/thermal_zone1/temp"
echo AUX-therm >"$SYS/class/thermal/thermal_zone2/type"; echo 41000 >"$SYS/class/thermal/thermal_zone2/temp"

echo pwmfan >"$SYS/class/hwmon/hwmon1/name"; echo 128 >"$SYS/class/hwmon/hwmon1/pwm1"; echo 1 >"$SYS/class/hwmon/hwmon1/pwm1_enable"
echo pwm-fan >"$SYS/class/thermal/cooling_device0/type"; echo 2 >"$SYS/class/thermal/cooling_device0/cur_state"; echo 4 >"$SYS/class/thermal/cooling_device0/max_state"

# GPU devfreq + power + load
df="$SYS/class/devfreq/17000000.gpu"
echo nvhost_podgov >"$df/governor"
echo 318750000 >"$df/min_freq"
echo 675750000 >"$df/cur_freq"
echo 1377000000 >"$df/max_freq"
echo 1 >"$df/device/railgate_enable"
echo 1 >"$df/device/elpg_enable"
echo auto >"$df/device/power/control"
echo active >"$df/device/power/runtime_status"
echo 450 >"$df/device/load"

echo 1331200000 >"$DBG/bpmp/debug/clk/emc/rate"

# Mock processes: pid 1234 holds /dev/nvmap and /dev/nvgpu/igpu0/ctrl; pid 5678 holds only /dev/null
echo "llama-server" >"$PROC/1234/comm"
cat >"$PROC/1234/status" <<'EOF'
Name:	llama-server
Uid:	0	0	0	0
VmRSS:	  262144 kB
EOF
ln -s /dev/nvmap "$PROC/1234/fd/3"
ln -s /dev/nvgpu/igpu0/ctrl "$PROC/1234/fd/4"

echo "bash" >"$PROC/5678/comm"
cat >"$PROC/5678/status" <<'EOF'
Name:	bash
Uid:	0	0	0	0
VmRSS:	    4096 kB
EOF
ln -s /dev/null "$PROC/5678/fd/0"

pass=0
ok() { pass=$((pass + 1)); }
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. bash -n syntax check
bash -n "$SCRIPT" || fail "bash -n failed"
ok

# 2. default table output
out=$("$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" --proc-root "$PROC" --cuda-root "$CUDA")
grep -q "Tegra194 / GV11B, sm_72" <<<"$out" || fail "missing SoC in table: $out"
grep -q "7.3.6-xavier1-gpu" <<<"$out" || fail "missing kernel in table: $out"
grep -q "CUDA Version: 12.2.2" <<<"$out" || fail "missing CUDA version in table: $out"
grep -q "cur=675.75 MHz" <<<"$out" || fail "missing GPU cur clock in table: $out"
grep -q "TOTAL:   5.18 W" <<<"$out" || fail "missing TOTAL W in table: $out"
grep -q "GPU-therm" <<<"$out" || fail "missing GPU-therm in table: $out"
grep -q "pwm1=128 (50%)" <<<"$out" || fail "missing fan pwm1 in table: $out"
grep -q "CMA: 400 / 512 MiB free" <<<"$out" || fail "missing CMA in table: $out"
grep -q "llama-server" <<<"$out" || fail "missing GPU proc llama-server in table: $out"
if grep -q "bash" <<<"$out"; then fail "non-GPU proc bash should not appear: $out"; fi
ok

# 3. --json output
jout=$("$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" --proc-root "$PROC" --cuda-root "$CUDA" --json)
python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
assert d["soc"] == "NVIDIA Jetson AGX Xavier (Tegra194 / GV11B, sm_72)"
assert d["kernel"] == "7.3.6-xavier1-gpu"
assert d["cuda_version"] == "12.2.2"
assert d["gpu"]["cur_mhz"] == 675.75
assert d["gpu"]["max_mhz"] == 1377
assert d["gpu"]["runtime_status"] == "active"
assert d["gpu"]["utilization"] == "45"
assert d["emc"]["rate_mhz"] == 1331.2
assert d["power"]["total_mw"] == 5182
assert d["power"]["total_w"] == 5.18
assert len(d["power"]["rails"]) == 6
assert len(d["thermals"]) == 3
assert d["fan"]["pwm1"] == 128
assert d["fan"]["cur_state"] == 2 and d["fan"]["max_state"] == 4
assert d["memory"]["mem_total_mib"] == 32000
assert d["memory"]["cma_free_mib"] == 400
assert len(d["processes"]) == 1
p = d["processes"][0]
assert p["pid"] == 1234 and p["user"] == "root" and p["comm"] == "llama-server"
assert p["rss_mib"] == 256
assert "/dev/nvmap" in p["fds"] and "/dev/nvgpu/igpu0/ctrl" in p["fds"]
' <<<"$jout" || fail "json validation failed: $jout"
ok

# 4. --query-gpu default human csv & --format=csv,noheader,nounits & --format=csv
q_clean=$("$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" --proc-root "$PROC" --cuda-root "$CUDA" \
  --query-gpu=name,clocks.gr,clocks.max.gr,clocks.mem,power.draw,power.gpu_mw,temperature.gpu,fan.speed,memory.total,memory.free,cma.free,utilization.gpu_active \
  --format=csv,noheader,nounits)
expected="NVIDIA Jetson AGX Xavier (GV11B), 675.75, 1377, 1331.2, 5.18, 0, 44.5, 50, 32000, 28000, 400, 45"
[[ $q_clean == "$expected" ]] || fail "query-gpu clean mismatch: got '$q_clean' want '$expected'"

q_default=$("$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" --proc-root "$PROC" --cuda-root "$CUDA" \
  --query-gpu=clocks.gr,power.draw,cma.free)
[[ $q_default == "675.75, 5.18, 400" ]] || fail "query-gpu default mismatch: got '$q_default'"

q_hdr=$("$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" --proc-root "$PROC" --cuda-root "$CUDA" \
  --query-gpu=clocks.gr,temperature.gpu --format=csv)
[[ $(wc -l <<<"$q_hdr") -eq 2 ]] || fail "query-gpu csv header line count mismatch: $q_hdr"
grep -q "clocks.gr, temperature.gpu" <<<"$q_hdr" || fail "query-gpu csv missing header: $q_hdr"
grep -q "675.75 MHz, 44.5 C" <<<"$q_hdr" || fail "query-gpu csv missing units: $q_hdr"
ok

# 5. --watch 1 --count 2
wout=$("$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" --proc-root "$PROC" --cuda-root "$CUDA" --watch 1 --count 2)
cnt=$(grep -c "XAVIER-SMI" <<<"$wout")
[[ $cnt -eq 2 ]] || fail "watch --count 2 expected 2 frames, got $cnt"
ok

# 6. fallback when load file absent & no GPU processes
rm -f "$df/device/load" "$PROC/1234/fd/3" "$PROC/1234/fd/4"
q_act=$("$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" --proc-root "$PROC" --cuda-root "$CUDA" \
  --query-gpu=utilization.gpu_active --format=csv,noheader,nounits)
[[ $q_act == "active" ]] || fail "expected runtime_status fallback 'active', got '$q_act'"
out_empty=$("$SCRIPT" --sysfs-root "$SYS" --debugfs-root "$DBG" --proc-root "$PROC" --cuda-root "$CUDA")
grep -q "(no active GPU processes)" <<<"$out_empty" || fail "expected empty GPU processes note"
ok

echo "test_xavier_smi.sh: $pass/$pass checks PASS"
