#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=$DIR/xavier-fancontrol

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

SYS=$TMP/sys
CONF=$TMP/power.conf
STATE=$TMP/fan.state
mkdir -p "$SYS/class/hwmon/hwmon1" \
         "$SYS/class/thermal/thermal_zone0" \
         "$SYS/class/thermal/thermal_zone1" \
         "$SYS/class/thermal/thermal_zone2"

echo "pwmfan" >"$SYS/class/hwmon/hwmon1/name"
echo "0" >"$SYS/class/hwmon/hwmon1/pwm1"
echo "2" >"$SYS/class/hwmon/hwmon1/pwm1_enable"
echo "CPU-therm" >"$SYS/class/thermal/thermal_zone0/type"
echo "42000" >"$SYS/class/thermal/thermal_zone0/temp"
echo "GPU-therm" >"$SYS/class/thermal/thermal_zone1/type"
echo "41000" >"$SYS/class/thermal/thermal_zone1/temp"
echo "AUX-therm" >"$SYS/class/thermal/thermal_zone2/type"
echo "39000" >"$SYS/class/thermal/thermal_zone2/temp"

pass=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { pass=$((pass + 1)); }

# 1. status & --json
j=$(bash "$SCRIPT" --sysfs-root "$SYS" --conf "$CONF" status --json)
python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
assert d["pwm1_enable"] == 2 and d["max_temp_mc"] == 42000 and d["max_sensor"] == "CPU-therm", d
' <<<"$j" || fail "status json: $j"
ok

# 2. balanced step-up (46C -> 80) & 3C hysteresis hold (43C keeps 80, 42C drops to 0)
echo "46000" >"$SYS/class/thermal/thermal_zone0/temp"
bash "$SCRIPT" --sysfs-root "$SYS" --conf "$CONF" --state-file "$STATE" -q balanced
[[ $(cat "$SYS/class/hwmon/hwmon1/pwm1_enable") == 1 ]] || fail "balanced did not set manual pwm1_enable=1"
[[ $(cat "$SYS/class/hwmon/hwmon1/pwm1") == 80 ]] || fail "balanced 46C expected pwm 80"

echo "43000" >"$SYS/class/thermal/thermal_zone0/temp"
bash "$SCRIPT" --sysfs-root "$SYS" --conf "$CONF" --state-file "$STATE" -q balanced
[[ $(cat "$SYS/class/hwmon/hwmon1/pwm1") == 80 ]] || fail "43C should hold pwm 80 via 3C hysteresis"

echo "42000" >"$SYS/class/thermal/thermal_zone0/temp"
bash "$SCRIPT" --sysfs-root "$SYS" --conf "$CONF" --state-file "$STATE" -q balanced
[[ $(cat "$SYS/class/hwmon/hwmon1/pwm1") == 0 ]] || fail "42C should step down to pwm 0"
ok

# 3. failsafe at >= 82000 mC forces pwm1=255 even in auto/quiet
echo "82000" >"$SYS/class/thermal/thermal_zone1/temp"
bash "$SCRIPT" --sysfs-root "$SYS" --conf "$CONF" --state-file "$STATE" -q quiet
[[ $(cat "$SYS/class/hwmon/hwmon1/pwm1") == 255 ]] || fail "82C failsafe did not force pwm1=255"
bash "$SCRIPT" --sysfs-root "$SYS" --conf "$CONF" --state-file "$STATE" -q auto
[[ $(cat "$SYS/class/hwmon/hwmon1/pwm1") == 255 && $(cat "$SYS/class/hwmon/hwmon1/pwm1_enable") == 1 ]] || fail "auto should respect 82C failsafe"
ok

# 4. auto restores pwm1_enable=2 when below failsafe
echo "42000" >"$SYS/class/thermal/thermal_zone1/temp"
bash "$SCRIPT" --sysfs-root "$SYS" --conf "$CONF" --state-file "$STATE" -q auto
[[ $(cat "$SYS/class/hwmon/hwmon1/pwm1_enable") == 2 ]] || fail "auto did not restore pwm1_enable=2"
ok

# 5. persist writes FAN_MODE & daemon restores pwm1_enable=2 on exit
bash "$SCRIPT" --sysfs-root "$SYS" --conf "$CONF" --state-file "$STATE" -q cool --persist
[[ $(cat "$SYS/class/hwmon/hwmon1/pwm1") == 120 ]] || fail "cool 42C expected pwm 120"
grep -q '^FAN_MODE=cool$' "$CONF" || fail "persist missing FAN_MODE=cool"

bash "$SCRIPT" --sysfs-root "$SYS" --conf "$CONF" --state-file "$STATE" -q daemon --mode cool --once
[[ $(cat "$SYS/class/hwmon/hwmon1/pwm1_enable") == 2 ]] || fail "daemon exit did not restore pwm1_enable=2"
ok

echo "test_xavier_fancontrol.sh: $pass/$pass checks PASS"
