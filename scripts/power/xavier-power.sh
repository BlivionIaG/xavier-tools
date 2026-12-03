#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# xavier-power.sh - Mainline power telemetry (INA3221/hwmon/thermal/CPU/GPU/EMC/ASPM)
# and T194 power-profile manager (mirroring nvpmodel_t194.conf) for Jetson AGX Xavier.
#
# Usage:
#   xavier-power.sh [--sysfs-root DIR] [--debugfs-root DIR] [--conf FILE] [-q|--quiet] status [--json]
#   xavier-power.sh [--sysfs-root DIR] [--debugfs-root DIR] [-q|--quiet] watch [SECONDS] [INTERVAL]
#   xavier-power.sh list
#   xavier-power.sh [--sysfs-root DIR] [--conf FILE] [-q|--quiet] profile <NAME|ID|eco|15w-perf|15w-stock> [--dry-run] [--allow-maxn] [--aspm POLICY] [-m|--media max|mid|low|ondemand|keep] [--persist]
#   xavier-power.sh [--sysfs-root DIR] [--conf FILE] [-q|--quiet] eco [--dry-run] [--aspm POLICY] [-m|--media ...] [--persist]
#   xavier-power.sh [--sysfs-root DIR] [--conf FILE] [-q|--quiet] apply-saved [--dry-run]
set -euo pipefail

export PATH="$PATH:/usr/local/sbin:/usr/local/bin"

PROG=$(basename "$0")
SYSFS_ROOT=/sys
DEBUGFS_ROOT=
POWER_CONF=${XAVIER_POWER_CONF:-/etc/xavier/power.conf}
QUIET=0

MEDIA_ENGINES=(
  15140000.nvdec
  15480000.nvdec
  154c0000.nvenc
  15a80000.nvenc
  15340000.vic
  15380000.nvjpg
)

die() { echo "$PROG: $*" >&2; exit 1; }
say() { ((QUIET)) || echo "$PROG: $*"; }

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
}

# Parse global options before subcommand
while (($#)); do
  case $1 in
    --sysfs-root) (($# >= 2)) || die "--sysfs-root needs a path"; SYSFS_ROOT=${2%/}; shift 2 ;;
    --debugfs-root) (($# >= 2)) || die "--debugfs-root needs a path"; DEBUGFS_ROOT=${2%/}; shift 2 ;;
    --conf) (($# >= 2)) || die "--conf needs a path"; POWER_CONF=$2; shift 2 ;;
    -q | --quiet) QUIET=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) break ;;
  esac
done

[[ -n $DEBUGFS_ROOT ]] || DEBUGFS_ROOT=$SYSFS_ROOT/kernel/debug

cmd=${1:-status}
(($#)) && shift || true

rd() { cat "$1" 2>/dev/null || true; }

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  printf '%s' "$s"
}

find_gpu_devfreq() {
  local d
  if [[ -d $SYSFS_ROOT/class/devfreq/17000000.gpu ]]; then
    echo "$SYSFS_ROOT/class/devfreq/17000000.gpu"
    return 0
  fi
  for d in "$SYSFS_ROOT"/class/devfreq/*gpu*; do
    [[ -d $d ]] && { echo "$d"; return 0; }
  done
  return 1
}

find_gpu_device_dir() {
  local df=$1
  if [[ -n $df && -d $df/device ]]; then
    echo "$df/device"
    return 0
  fi
  if [[ -d $SYSFS_ROOT/devices/platform/bus@0/17000000.gpu ]]; then
    echo "$SYSFS_ROOT/devices/platform/bus@0/17000000.gpu"
    return 0
  fi
  if [[ -d $SYSFS_ROOT/devices/platform/17000000.gpu ]]; then
    echo "$SYSFS_ROOT/devices/platform/17000000.gpu"
    return 0
  fi
  return 1
}

find_media_device_dir() {
  local eng=$1 df="$SYSFS_ROOT/class/devfreq/$1"
  if [[ -d $df/device ]]; then
    echo "$df/device"
    return 0
  fi
  if [[ -d $SYSFS_ROOT/devices/platform/bus@0/$eng ]]; then
    echo "$SYSFS_ROOT/devices/platform/bus@0/$eng"
    return 0
  fi
  if [[ -d $SYSFS_ROOT/devices/platform/$eng ]]; then
    echo "$SYSFS_ROOT/devices/platform/$eng"
    return 0
  fi
  return 1
}

collect_media_engines() {
  local eng df dev gov cur mn mx pctrl pstat
  for eng in "${MEDIA_ENGINES[@]}"; do
    df="$SYSFS_ROOT/class/devfreq/$eng"
    [[ -d $df ]] || continue
    gov=$(rd "$df/governor")
    cur=$(rd "$df/cur_freq")
    mn=$(rd "$df/min_freq")
    mx=$(rd "$df/max_freq")
    pctrl="unknown"; pstat="unknown"
    if dev=$(find_media_device_dir "$eng"); then
      [[ -r $dev/power/control ]] && pctrl=$(rd "$dev/power/control")
      [[ -r $dev/power/runtime_status ]] && pstat=$(rd "$dev/power/runtime_status")
    fi
    printf '%s|%s|%s|%s|%s|%s|%s\n' \
      "$eng" "${gov:-?}" "${cur:-0}" "${mn:-0}" "${mx:-0}" "${pctrl:-?}" "${pstat:-?}"
  done
}

# Collect INA3221 rails as lines: "<hwmon>|<label>|<mv>|<ma>|<mw>"
collect_ina_rails() {
  local h name ch lbl mv ma mw
  for h in "$SYSFS_ROOT"/class/hwmon/hwmon*; do
    [[ -d $h ]] || continue
    name=$(rd "$h/name")
    [[ $name == ina3221 ]] || continue
    for ch in 1 2 3; do
      [[ -r $h/in${ch}_input && -r $h/curr${ch}_input ]] || continue
      lbl=$(rd "$h/in${ch}_label")
      [[ -n $lbl ]] || lbl="ch${ch}"
      mv=$(rd "$h/in${ch}_input")
      ma=$(rd "$h/curr${ch}_input")
      [[ $mv =~ ^-?[0-9]+$ && $ma =~ ^-?[0-9]+$ ]] || continue
      mw=$(awk -v v="$mv" -v c="$ma" 'BEGIN { printf "%.0f", (v * c) / 1000.0 }')
      printf '%s|%s|%s|%s|%s\n' "$(basename "$h")" "$lbl" "$mv" "$ma" "$mw"
    done
  done
}

emc_rate_str() {
  local r
  r=$(rd "$DEBUGFS_ROOT/bpmp/debug/clk/emc/rate")
  if [[ $r =~ ^[0-9]+$ ]]; then
    awk -v hz="$r" 'BEGIN { printf "%.1f MHz (%s Hz)", hz/1e6, hz }'
    return 0
  fi
  r=$(rd "$DEBUGFS_ROOT/emc/min_rate")
  if [[ $r =~ ^[0-9]+$ ]]; then
    awk -v hz="$r" 'BEGIN { printf "%.1f MHz (emc/min_rate %s Hz)", hz/1e6, hz }'
    return 0
  fi
  echo "unreadable (needs root)"
}

aspm_policy_str() {
  local p=$SYSFS_ROOT/module/pcie_aspm/parameters/policy
  [[ -r $p ]] && rd "$p" || echo "unavailable"
}

cpuidle_count() {
  local cnt=0 s
  for s in "$SYSFS_ROOT"/devices/system/cpu/cpu0/cpuidle/state*; do
    [[ -d $s ]] && cnt=$((cnt + 1))
  done
  echo "$cnt"
}

cmd_status() {
  local json=0
  while (($#)); do
    case $1 in
      --json) json=1; shift ;;
      *) die "status: unknown option '$1'" ;;
    esac
  done

  local rails=() line total_mw=0
  while IFS= read -r line; do
    [[ -n $line ]] && rails+=("$line")
  done < <(collect_ina_rails)

  local total_w="0.00"
  if ((${#rails[@]})); then
    for line in "${rails[@]}"; do
      total_mw=$((total_mw + ${line##*|}))
    done
    total_w=$(awk -v m="$total_mw" 'BEGIN { printf "%.2f", m/1000.0 }')
  fi

  local online idle_cnt aspm emc
  online=$(rd "$SYSFS_ROOT/devices/system/cpu/online")
  [[ -n $online ]] || online="unknown"
  idle_cnt=$(cpuidle_count)
  aspm=$(aspm_policy_str)
  emc=$(emc_rate_str)

  local gpu_df="" gpu_dev="" gpu_gov="unavailable" gpu_cur="" gpu_min="" gpu_max=""
  local rg="" elpg="" slcg="" blcg="" elcg="" pctrl="" pstat=""
  if gpu_df=$(find_gpu_devfreq); then
    gpu_gov=$(rd "$gpu_df/governor")
    gpu_cur=$(rd "$gpu_df/cur_freq")
    gpu_min=$(rd "$gpu_df/min_freq")
    gpu_max=$(rd "$gpu_df/max_freq")
  fi
  if gpu_dev=$(find_gpu_device_dir "$gpu_df"); then
    rg=$(rd "$gpu_dev/railgate_enable")
    elpg=$(rd "$gpu_dev/elpg_enable")
    slcg=$(rd "$gpu_dev/slcg_enable")
    blcg=$(rd "$gpu_dev/blcg_enable")
    elcg=$(rd "$gpu_dev/elcg_enable")
    pctrl=$(rd "$gpu_dev/power/control")
    pstat=$(rd "$gpu_dev/power/runtime_status")
  fi

  if ((json)); then
    printf '{'
    printf '"total_power_mw":%s,"total_power_w":%s,' "$total_mw" "$total_w"
    printf '"rails":['
    local i=0 hm lbl mv ma mw
    for line in "${rails[@]}"; do
      IFS='|' read -r hm lbl mv ma mw <<<"$line"
      ((i++)) && printf ','
      printf '{"hwmon":"%s","label":"%s","mv":%s,"ma":%s,"mw":%s}' \
        "$(json_escape "$hm")" "$(json_escape "$lbl")" "$mv" "$ma" "$mw"
    done
    printf '],'
    printf '"cpu":{"online":"%s","cpuidle_states":%s,"cpuidle":[' "$(json_escape "$online")" "$idle_cnt"
    local sd sdi=0 sname susage stime
    for sd in "$SYSFS_ROOT"/devices/system/cpu/cpu0/cpuidle/state*; do
      [[ -d $sd ]] || continue
      sname=$(rd "$sd/name")
      susage=$(rd "$sd/usage")
      stime=$(rd "$sd/time")
      ((sdi++)) && printf ','
      printf '{"state":"%s","name":"%s","usage":%s,"time_us":%s}' \
        "$(json_escape "$(basename "$sd")")" "$(json_escape "${sname:-unknown}")" "${susage:-0}" "${stime:-0}"
    done
    printf '],"clusters":['
    local c ci=0 gov cmin ccur cmax
    for c in 0 2 4 6; do
      local cp="$SYSFS_ROOT/devices/system/cpu/cpu${c}/cpufreq"
      [[ -d $cp ]] || continue
      gov=$(rd "$cp/scaling_governor")
      cmin=$(rd "$cp/scaling_min_freq")
      ccur=$(rd "$cp/scaling_cur_freq")
      cmax=$(rd "$cp/scaling_max_freq")
      ((ci++)) && printf ','
      printf '{"cpu":%s,"governor":"%s","min_khz":%s,"cur_khz":%s,"max_khz":%s}' \
        "$c" "$(json_escape "$gov")" "${cmin:-0}" "${ccur:-0}" "${cmax:-0}"
    done
    printf ']},'
    printf '"gpu":{"governor":"%s","cur_hz":%s,"min_hz":%s,"max_hz":%s,"railgate":"%s","elpg":"%s","slcg":"%s","blcg":"%s","elcg":"%s","power_control":"%s","runtime_status":"%s"},' \
      "$(json_escape "$gpu_gov")" "${gpu_cur:-0}" "${gpu_min:-0}" "${gpu_max:-0}" \
      "$(json_escape "$rg")" "$(json_escape "$elpg")" "$(json_escape "$slcg")" \
      "$(json_escape "$blcg")" "$(json_escape "$elcg")" "$(json_escape "$pctrl")" "$(json_escape "$pstat")"
    printf '"emc":"%s","pcie_aspm":"%s",' "$(json_escape "$emc")" "$(json_escape "$aspm")"
    printf '"thermal_zones":['
    local tz ti=0 tt tv
    for tz in "$SYSFS_ROOT"/class/thermal/thermal_zone*; do
      [[ -d $tz ]] || continue
      tt=$(rd "$tz/type"); tv=$(rd "$tz/temp")
      [[ $tv =~ ^-?[0-9]+$ ]] || continue
      ((ti++)) && printf ','
      printf '{"zone":"%s","type":"%s","mc":%s}' "$(basename "$tz")" "$(json_escape "$tt")" "$tv"
    done
    printf '],"media":['
    local mi=0 mline meng mgov mcur mmin mmax mpctrl mpstat
    while IFS= read -r mline; do
      [[ -n $mline ]] || continue
      IFS='|' read -r meng mgov mcur mmin mmax mpctrl mpstat <<<"$mline"
      ((mi++)) && printf ','
      printf '{"engine":"%s","governor":"%s","cur_hz":%s,"min_hz":%s,"max_hz":%s,"power_control":"%s","runtime_status":"%s"}' \
        "$(json_escape "$meng")" "$(json_escape "$mgov")" "$mcur" "$mmin" "$mmax" \
        "$(json_escape "$mpctrl")" "$(json_escape "$mpstat")"
    done < <(collect_media_engines)
    printf ']}\n'
    return 0
  fi

  echo "=== INA3221 Power Rails ==="
  if ((${#rails[@]})); then
    local hm lbl mv ma mw
    for line in "${rails[@]}"; do
      IFS='|' read -r hm lbl mv ma mw <<<"$line"
      printf '  %-8s %-8s %6d mV  %5d mA  %6d mW\n' "$hm" "$lbl" "$mv" "$ma" "$mw"
    done
    printf '  TOTAL    %-8s %25d mW (%s W)\n' "sum" "$total_mw" "$total_w"
  else
    echo "  (no ina3221 hwmon sensors found)"
  fi

  echo "=== CPU ==="
  echo "  online         : $online"
  if ((idle_cnt == 0)); then
    echo "  cpuidle states : 0 (absent — no idle-states in DT)"
  else
    echo "  cpuidle states : $idle_cnt"
    local sd sname susage stime stime_ms
    for sd in "$SYSFS_ROOT"/devices/system/cpu/cpu0/cpuidle/state*; do
      [[ -d $sd ]] || continue
      sname=$(rd "$sd/name")
      susage=$(rd "$sd/usage")
      stime=$(rd "$sd/time")
      stime_ms=$(awk -v t="${stime:-0}" 'BEGIN { printf "%.2f", t / 1000.0 }')
      printf '    %-8s %-12s usage=%-10s time=%s ms\n' \
        "$(basename "$sd")" "${sname:-?}" "${susage:-0}" "$stime_ms"
    done
  fi
  local c gov cmin ccur cmax
  for c in 0 2 4 6; do
    local cp="$SYSFS_ROOT/devices/system/cpu/cpu${c}/cpufreq"
    [[ -d $cp ]] || continue
    gov=$(rd "$cp/scaling_governor")
    cmin=$(rd "$cp/scaling_min_freq")
    ccur=$(rd "$cp/scaling_cur_freq")
    cmax=$(rd "$cp/scaling_max_freq")
    printf '  cluster cpu%d   : gov=%s cur=%s min=%s max=%s kHz\n' \
      "$c" "${gov:-?}" "${ccur:-?}" "${cmin:-?}" "${cmax:-?}"
  done

  echo "=== GPU / EMC / PCIe ASPM ==="
  if [[ -n $gpu_df ]]; then
    printf '  devfreq        : gov=%s cur=%s min=%s max=%s Hz\n' \
      "${gpu_gov:-?}" "${gpu_cur:-?}" "${gpu_min:-?}" "${gpu_max:-?}"
  else
    echo "  devfreq        : unavailable"
  fi
  if [[ -n $gpu_dev ]]; then
    printf '  nvgpu power    : control=%s status=%s railgate=%s elpg=%s slcg=%s blcg=%s elcg=%s\n' \
      "${pctrl:-?}" "${pstat:-?}" "${rg:-?}" "${elpg:-?}" "${slcg:-?}" "${blcg:-?}" "${elcg:-?}"
  fi
  echo "  EMC rate       : $emc"
  echo "  PCIe ASPM      : $aspm"

  echo "=== Media Engines (devfreq) ==="
  local mline meng mgov mcur mmin mmax mpctrl mpstat mfound=0
  while IFS= read -r mline; do
    [[ -n $mline ]] || continue
    mfound=1
    IFS='|' read -r meng mgov mcur mmin mmax mpctrl mpstat <<<"$mline"
    printf '  %-16s gov=%-14s cur=%-10s range=%s..%s Hz (pm=%s/%s)\n' \
      "$meng" "$mgov" "$mcur" "$mmin" "$mmax" "$mpctrl" "$mpstat"
  done < <(collect_media_engines)
  ((mfound)) || echo "  (no media devfreq nodes found)"

  echo "=== Thermal & Fan ==="
  local tz tt tv
  for tz in "$SYSFS_ROOT"/class/thermal/thermal_zone*; do
    [[ -d $tz ]] || continue
    tt=$(rd "$tz/type"); tv=$(rd "$tz/temp")
    [[ $tv =~ ^-?[0-9]+$ ]] || continue
    awk -v z="$(basename "$tz")" -v t="$tt" -v mc="$tv" 'BEGIN { printf "  %-14s %-18s %.1f C\n", z, t, mc/1000.0 }'
  done
  local h
  for h in "$SYSFS_ROOT"/class/hwmon/hwmon*; do
    [[ -d $h ]] || continue
    [[ $(rd "$h/name") == pwmfan ]] || continue
    printf '  pwmfan (%s) : pwm1=%s pwm1_enable=%s\n' "$(basename "$h")" "$(rd "$h/pwm1")" "$(rd "$h/pwm1_enable")"
  done
  local cd
  for cd in "$SYSFS_ROOT"/class/thermal/cooling_device*; do
    [[ -d $cd ]] || continue
    [[ $(rd "$cd/type") == pwm-fan ]] || continue
    printf '  cooling pwm-fan: cur_state=%s / max_state=%s\n' "$(rd "$cd/cur_state")" "$(rd "$cd/max_state")"
  done
}

cmd_watch() {
  local secs=${1:-5} interval=${2:-1}
  [[ $secs =~ ^[0-9]+$ ]] && ((secs >= 1)) || die "watch: SECONDS must be >= 1"
  [[ $interval =~ ^[0-9]+([.][0-9]+)?$ ]] || die "watch: bad INTERVAL '$interval'"

  local samples
  samples=$(awk -v s="$secs" -v i="$interval" 'BEGIN { n = int(s / i); if (n < 1) n = 1; print n }')

  declare -A min_mw max_mw sum_mw
  local order=() i line hm lbl mv ma mw tot tot_min="" tot_max="" tot_sum=0

  for ((i = 1; i <= samples; i++)); do
    tot=0
    while IFS= read -r line; do
      [[ -n $line ]] || continue
      IFS='|' read -r hm lbl mv ma mw <<<"$line"
      if [[ -z ${sum_mw[$lbl]+x} ]]; then
        order+=("$lbl")
        min_mw[$lbl]=$mw
        max_mw[$lbl]=$mw
        sum_mw[$lbl]=$mw
      else
        ((mw < min_mw[$lbl])) && min_mw[$lbl]=$mw
        ((mw > max_mw[$lbl])) && max_mw[$lbl]=$mw
        sum_mw[$lbl]=$((sum_mw[$lbl] + mw))
      fi
      tot=$((tot + mw))
    done < <(collect_ina_rails)
    ((${#order[@]})) || die "watch: no ina3221 sensors found under $SYSFS_ROOT"
    [[ -z $tot_min || $tot -lt $tot_min ]] && tot_min=$tot
    [[ -z $tot_max || $tot -gt $tot_max ]] && tot_max=$tot
    tot_sum=$((tot_sum + tot))
    ((i < samples)) && sleep "$interval"
  done

  echo "=== INA3221 Watch ($samples samples over ${secs}s, interval ${interval}s) ==="
  local lbl avg
  for lbl in "${order[@]}"; do
    avg=$(awk -v s="${sum_mw[$lbl]}" -v n="$samples" 'BEGIN { printf "%.0f", s/n }')
    printf '  %-8s min=%5d mW  avg=%5s mW  max=%5d mW\n' "$lbl" "${min_mw[$lbl]}" "$avg" "${max_mw[$lbl]}"
  done
  awk -v mn="$tot_min" -v s="$tot_sum" -v mx="$tot_max" -v n="$samples" \
    'BEGIN { printf "  TOTAL    min=%.2f W    avg=%.2f W    max=%.2f W\n", mn/1000.0, (s/n)/1000.0, mx/1000.0 }'
}

# T194 profile table matching /etc/nvpmodel/nvpmodel_t194.conf
# Fields: id|name|cpus|cpu_max_khz|gpu_min_hz|gpu_max_hz|emc_mhz
PROFILES=(
  "0|MAXN|8|2265600|0|1377000000|max"
  "1|MODE_10W|2|1190400|0|522750000|1066"
  "2|MODE_15W|4|1190400|0|675750000|1331"
  "3|MODE_30W_ALL|8|1190400|0|905250000|1600"
  "4|MODE_30W_6CORE|6|1420800|0|905250000|1600"
  "5|MODE_30W_4CORE|4|1804800|0|905250000|1600"
  "6|MODE_30W_2CORE|2|2112000|0|905250000|1600"
  "7|MODE_15W_DESKTOP|4|2188800|318750000|675750000|1331"
  "8|MODE_15W_PERF|8|2265600|318750000|675750000|1331"
)

cmd_list() {
  printf '%-3s %-18s %-6s %-13s %-21s %-8s %s\n' "ID" "NAME" "CPUS" "CPU_MAX_KHZ" "GPU_HZ" "EMC_MHZ" "NOTE"
  local p id name cpus cmax gmin gmax emc note
  for p in "${PROFILES[@]}"; do
    IFS='|' read -r id name cpus cmax gmin gmax emc <<<"$p"
    note=""
    [[ $id == 7 ]] && note="default (15W desktop, alias: 15w-stock)"
    [[ $id == 8 ]] && note="15W perf (8 cores + max media, alias: 15w-perf)"
    [[ $id == 0 || $id == 3 || $id == 4 || $id == 5 || $id == 6 ]] && note="requires --allow-maxn (>15W)"
    printf '%-3s %-18s %-6s %-13s %-21s %-8s %s\n' "$id" "$name" "$cpus" "$cmax" "${gmin}..${gmax}" "$emc" "$note"
  done
}

pick_nearest_table_val() { # $1=target $2=space-separated available values
  local target=$1 avail=$2 best="" bd="" v d
  for v in $avail; do
    [[ $v =~ ^[0-9]+$ ]] || continue
    d=$((v > target ? v - target : target - v))
    if [[ -z $bd ]] || ((d < bd)); then
      bd=$d
      best=$v
    fi
  done
  [[ -n $best ]] && echo "$best" || echo "$target"
}

write_val() {
  local path=$1 val=$2 dry=$3
  if ((dry)); then
    say "[dry-run] write '$val' -> $path"
    return 0
  fi
  printf '%s\n' "$val" >"$path" || die "failed writing '$val' to $path"
}

write_if_diff() {
  local path=$1 val=$2 dry=$3 cur
  cur=$(rd "$path")
  [[ $cur == "$val" ]] && return 0
  write_val "$path" "$val" "$dry"
}

apply_media_clocks() { # $1=max|mid|low|ondemand|keep  $2=dry
  local mode=${1:-keep} dry=$2 eng df avail first last target cur_min cur_max govs want_gov dev
  [[ $mode == keep ]] && return 0
  for eng in "${MEDIA_ENGINES[@]}"; do
    df="$SYSFS_ROOT/class/devfreq/$eng"
    [[ -d $df ]] || continue
    avail=$(rd "$df/available_frequencies")
    [[ -n $avail ]] || continue
    first=$(awk '{ n=1e18; for(i=1;i<=NF;i++) if($i~/^[0-9]+$/ && $i+0<n) n=$i+0; if(n<1e18) print n }' <<<"$avail")
    last=$(awk '{ x=0; for(i=1;i<=NF;i++) if($i~/^[0-9]+$/ && $i+0>x) x=$i+0; if(x>0) print x }' <<<"$avail")
    [[ -n $first && -n $last ]] || continue
    want_gov="userspace"
    case $mode in
      max) target=$last ;;
      mid) target=$(pick_nearest_table_val "$((last * 3 / 4))" "$avail") ;;
      low) target=$(pick_nearest_table_val "$((last / 2))" "$avail") ;;
      ondemand)
        target=$last
        govs=$(rd "$df/available_governors")
        grep -qw simple_ondemand <<<"$govs" && want_gov="simple_ondemand"
        ;;
      *) die "media mode must be max|mid|low|ondemand|keep (got '$mode')" ;;
    esac

    cur_min=$(rd "$df/min_freq")
    cur_max=$(rd "$df/max_freq")
    if [[ $want_gov == simple_ondemand ]]; then
      [[ -w $df/min_freq && $cur_max =~ ^[0-9]+$ ]] && ((first <= cur_max)) && write_val "$df/min_freq" "$first" "$dry"
      [[ -w $df/max_freq ]] && write_val "$df/max_freq" "$last" "$dry"
      [[ -w $df/min_freq ]] && write_val "$df/min_freq" "$first" "$dry"
      [[ -w $df/governor ]] && write_val "$df/governor" "simple_ondemand" "$dry"
    else
      [[ -w $df/governor ]] && write_val "$df/governor" "userspace" "$dry"
      if [[ $cur_min =~ ^[0-9]+$ ]] && ((cur_min > target)) && [[ -w $df/min_freq ]]; then
        write_val "$df/min_freq" "$first" "$dry"
      fi
      [[ -w $df/max_freq ]] && write_val "$df/max_freq" "$target" "$dry"
      [[ -w $df/min_freq ]] && write_val "$df/min_freq" "$first" "$dry"
      if [[ -w $df/userspace/set_freq ]]; then
        write_val "$df/userspace/set_freq" "$target" "$dry"
      fi
    fi
    if dev=$(find_media_device_dir "$eng") && [[ -w $dev/power/control ]]; then
      write_if_diff "$dev/power/control" "auto" "$dry"
    fi
  done
}

persist_power_conf() { # $1=profile $2=aspm $3=media $4=allow_maxn
  local prof=$1 aspm=$2 media=$3 allow=$4 dir tmp
  dir=$(dirname "$POWER_CONF")
  mkdir -p "$dir"
  tmp=$(mktemp "$dir/.power.conf.XXXXXX")
  local fan_mode="auto" emc_dyn="0"
  if [[ -r $POWER_CONF ]]; then
    fan_mode=$(awk -F= '/^FAN_MODE=/{print $2; exit}' "$POWER_CONF" || true)
    emc_dyn=$(awk -F= '/^EMC_DYNAMIC=/{print $2; exit}' "$POWER_CONF" || true)
    [[ -n $fan_mode ]] || fan_mode="auto"
    [[ -n $emc_dyn ]] || emc_dyn="0"
  fi
  {
    printf '# Managed by xavier-power\n'
    printf 'POWER_PROFILE=%s\n' "$prof"
    printf 'POWER_ASPM=%s\n' "${aspm:-default}"
    printf 'POWER_MEDIA=%s\n' "${media:-max}"
    printf 'POWER_ALLOW_MAXN=%s\n' "${allow:-0}"
    printf 'FAN_MODE=%s\n' "$fan_mode"
    printf 'EMC_DYNAMIC=%s\n' "$emc_dyn"
  } >"$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$POWER_CONF"
  say "saved power config -> $POWER_CONF"
}

cmd_profile() {
  local target="" dry=0 allow_maxn=0 aspm="" media_mode="" persist=0
  while (($#)); do
    case $1 in
      --dry-run) dry=1; shift ;;
      --allow-maxn) allow_maxn=1; shift ;;
      --aspm) (($# >= 2)) || die "--aspm needs a policy"; aspm=$2; shift 2 ;;
      -m | --media) (($# >= 2)) || die "--media needs a mode"; media_mode=$2; shift 2 ;;
      --persist) persist=1; shift ;;
      -q | --quiet) QUIET=1; shift ;;
      -*) die "profile: unknown option '$1'" ;;
      *) [[ -z $target ]] || die "profile: unexpected extra argument '$1'"; target=$1; shift ;;
    esac
  done
  [[ -n $target ]] || die "profile: specify a profile name or ID (see '$PROG list')"

  case ${target,,} in
    eco)
      target=MODE_10W
      [[ -n $aspm ]] || aspm=powersave
      [[ -n $media_mode ]] || media_mode=low
      ;;
    15w-stock | stock)
      target=MODE_15W_DESKTOP
      [[ -n $media_mode ]] || media_mode=max
      ;;
    15w-perf)
      target=MODE_15W_PERF
      [[ -n $media_mode ]] || media_mode=max
      ;;
  esac

  local p id name cpus cmax gmin gmax emc found=""
  for p in "${PROFILES[@]}"; do
    IFS='|' read -r id name cpus cmax gmin gmax emc <<<"$p"
    if [[ $target == "$id" || $target == "$name" ]]; then
      found=$p
      break
    fi
  done
  [[ -n $found ]] || die "unknown profile '$target' (see '$PROG list')"
  IFS='|' read -r id name cpus cmax gmin gmax emc <<<"$found"

  if ((id == 0 || id == 3 || id == 4 || id == 5 || id == 6)) && ((allow_maxn == 0)); then
    die "refusing >15W/MAXN profile $name (ID $id) without --allow-maxn"
  fi

  [[ -n $media_mode ]] || media_mode=max
  case $media_mode in
    max | mid | low | ondemand | keep) ;;
    *) die "--media must be max|mid|low|ondemand|keep" ;;
  esac

  if [[ -n $aspm ]]; then
    case $aspm in
      default | performance | powersave | powersupersave) ;;
      *) die "--aspm must be default|performance|powersave|powersupersave" ;;
    esac
  fi

  if ((dry == 0)) && [[ $SYSFS_ROOT == /sys && $EUID -ne 0 ]]; then
    die "profile changes require root (use --dry-run to preview)"
  fi

  say "applying profile $id ($name): cpus=$cpus cpu_max=${cmax}kHz gpu=${gmin}..${gmax}Hz emc=${emc}MHz media=${media_mode}"

  local cpu on_val
  for cpu in 1 2 3 4 5 6 7; do
    local op="$SYSFS_ROOT/devices/system/cpu/cpu${cpu}/online"
    [[ -e $op ]] || continue
    on_val=$((cpu < cpus ? 1 : 0))
    write_val "$op" "$on_val" "$dry"
  done

  local c cp avail chosen cur_min
  for c in 0 2 4 6; do
    ((c < cpus)) || continue
    cp="$SYSFS_ROOT/devices/system/cpu/cpu${c}/cpufreq"
    [[ -d $cp ]] || continue
    avail=$(rd "$cp/scaling_available_frequencies")
    chosen=$(pick_nearest_table_val "$cmax" "$avail")
    cur_min=$(rd "$cp/scaling_min_freq")
    if [[ $cur_min =~ ^[0-9]+$ ]] && ((cur_min > chosen)); then
      write_val "$cp/scaling_min_freq" "$chosen" "$dry"
    fi
    write_val "$cp/scaling_max_freq" "$chosen" "$dry"
  done

  local gpu_df="" gpu_dev="" g_avail g_min g_max cur_gmin
  if gpu_df=$(find_gpu_devfreq); then
    g_avail=$(rd "$gpu_df/available_frequencies")
    g_max=$(pick_nearest_table_val "$gmax" "$g_avail")
    g_min=$(pick_nearest_table_val "$gmin" "$g_avail")
    ((g_min <= g_max)) || g_min=$g_max
    cur_gmin=$(rd "$gpu_df/min_freq")
    if [[ $cur_gmin =~ ^[0-9]+$ ]] && ((cur_gmin > g_max)); then
      write_val "$gpu_df/min_freq" "$g_min" "$dry"
    fi
    write_val "$gpu_df/max_freq" "$g_max" "$dry"
    write_val "$gpu_df/min_freq" "$g_min" "$dry"
  else
    say "note: GPU devfreq node not found; skipping GPU frequency limits"
  fi

  if gpu_dev=$(find_gpu_device_dir "$gpu_df"); then
    [[ -e $gpu_dev/power/control ]] && write_if_diff "$gpu_dev/power/control" "auto" "$dry"
    [[ -e $gpu_dev/railgate_enable ]] && write_if_diff "$gpu_dev/railgate_enable" "1" "$dry"
    [[ -e $gpu_dev/elpg_enable ]] && write_if_diff "$gpu_dev/elpg_enable" "1" "$dry"
  fi

  apply_media_clocks "$media_mode" "$dry"

  if [[ $SYSFS_ROOT == /sys ]] && command -v xavier-emc-pin >/dev/null 2>&1; then
    if ((dry)); then
      say "[dry-run] xavier-emc-pin set $emc"
    else
      xavier-emc-pin set "$emc"
    fi
  else
    say "note: EMC rate target ${emc} MHz (xavier-emc-pin skipped under --sysfs-root or if absent)"
  fi

  if [[ -n $aspm ]]; then
    local ap="$SYSFS_ROOT/module/pcie_aspm/parameters/policy"
    if [[ -e $ap ]]; then
      write_val "$ap" "$aspm" "$dry"
    else
      say "note: PCIe ASPM policy node $ap absent"
    fi
  fi

  if ((persist)); then
    if ((dry)); then
      say "[dry-run] persist POWER_PROFILE=$name to $POWER_CONF"
    else
      persist_power_conf "$name" "$aspm" "$media_mode" "$allow_maxn"
    fi
  fi
}

cmd_apply_saved() {
  local dry=0
  while (($#)); do
    case $1 in
      --dry-run) dry=1; shift ;;
      -q | --quiet) QUIET=1; shift ;;
      *) die "apply-saved: unknown option '$1'" ;;
    esac
  done
  local prof="MODE_15W_DESKTOP" aspm="" media="max" allow=0 k v
  if [[ -r $POWER_CONF ]]; then
    while IFS='=' read -r k v; do
      v=${v%%#*}; v=${v//[[:space:]]/}
      case $k in
        POWER_PROFILE) [[ -n $v ]] && prof=$v ;;
        POWER_ASPM) aspm=$v ;;
        POWER_MEDIA) [[ -n $v ]] && media=$v ;;
        POWER_ALLOW_MAXN) [[ $v == 1 ]] && allow=1 ;;
      esac
    done <"$POWER_CONF"
  fi
  local args=("$prof" -m "$media")
  [[ -n $aspm ]] && args+=(--aspm "$aspm")
  ((allow)) && args+=(--allow-maxn)
  ((dry)) && args+=(--dry-run)
  cmd_profile "${args[@]}"
}

case $cmd in
  status) cmd_status "$@" ;;
  watch) cmd_watch "$@" ;;
  list) cmd_list "$@" ;;
  profile) cmd_profile "$@" ;;
  eco) cmd_profile eco "$@" ;;
  apply-saved) cmd_apply_saved "$@" ;;
  *) die "unknown command '$cmd' (expected status|watch|list|profile|eco|apply-saved)" ;;
esac
