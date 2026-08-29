#!/bin/bash
# cmas5g_common.sh — shared state/UI helpers for cmas-pws-5g-dragonos.
# Sourced by bin/cmas5g-common and scripts/cmas5g-menu.sh.

# ---- colors ----
if [ -t 1 ]; then
  RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
  BLUE=$'\033[0;34m'; CYAN=$'\033[0;36m'; NC=$'\033[0m'
else
  RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; NC=""
fi

CMAS5G_HOME="${CMAS5G_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CMAS5G_STATE_DIR="${CMAS5G_STATE_DIR:-/var/lib/cmas-pws-5g}"
CMAS5G_STATE="$CMAS5G_STATE_DIR/state"
CMAS5G_SERIAL_STATE="$CMAS5G_STATE_DIR/serial_state"
CMAS_ACTIVE_CFG="${CMAS_ACTIVE_CFG:-/tmp/cmas_gnb_active.yml}"

# ---- process helpers ----
is_running() { pgrep -x "$1" >/dev/null 2>&1; }
gnb_pid() { { pgrep -x gnb; pgrep -x ocudu-gnb; } | head -1; }
is_gnb_running() { [ -n "$(gnb_pid)" ]; }
is_ella_running() { pgrep -f '(^|/)ella-core( |$)' >/dev/null 2>&1; }
is_hackrf_running() { pgrep -x hackrf_transfer >/dev/null 2>&1; }

# ---- state file (current alert + radio settings) ----
state_defaults() {
cat << 'EOF'
TYPE=test
MESSAGE=CMAS TEST MESSAGE - DRAGONOS
BAND=n28
DL_ARFCN=153600
BW=10
SCS=15
SRATE=11.52
PLMN=00101
RF_MODE=uhd
CLOCK=auto
TX_GAIN=70
RX_GAIN=40
DEVICE_ARGS=
EOF
}

state_init() {
  mkdir -p "$CMAS5G_STATE_DIR"
  if [ ! -f "$CMAS5G_STATE" ]; then
    state_defaults > "$CMAS5G_STATE"
    return
  fi
  # Upgrade old state files: start from existing values and add any missing defaults.
  local tmp; tmp="$CMAS5G_STATE_DIR/state.tmp.$$"
  cp "$CMAS5G_STATE" "$tmp"
  while IFS='=' read -r k v; do
    [ -n "$k" ] && grep -qE "^$k=" "$tmp" || echo "$k=$v" >> "$tmp"
  done < <(state_defaults)
  mv "$tmp" "$CMAS5G_STATE"
}
state_get() { state_init; grep -E "^$1=" "$CMAS5G_STATE" | head -1 | cut -d= -f2-; }
state_set() {
  state_init
  local tmp; tmp="$CMAS5G_STATE.tmp.$$"
  grep -vE "^$1=" "$CMAS5G_STATE" > "$tmp" || true
  echo "$1=$2" >> "$tmp"
  mv "$tmp" "$CMAS5G_STATE"
}

# ---- alert type tables (must match gen_cmas_config.py) ----
cmas5g_types() { echo "presidential extreme severe amber test exercise publicsafety etws-quake etws-tsunami etws-quaketsunami etws-test"; }
cmas5g_msg_id() {
  case "$1" in
    presidential) echo 4370 ;; extreme) echo 4371 ;; severe) echo 4373 ;;
    amber) echo 4377 ;; test) echo 4378 ;; exercise) echo 4379 ;;
    publicsafety) echo 4383 ;;
    etws-quake) echo 4352 ;; etws-tsunami) echo 4353 ;;
    etws-quaketsunami) echo 4354 ;; etws-test) echo 4355 ;;
    *) echo "?" ;;
  esac
}
cmas5g_kind() { case "$1" in etws-*) echo etws ;; *) echo cmas ;; esac; }
cmas5g_type_label() {
  case "$1" in
    presidential) echo "Presidential Alert (4370)" ;;
    extreme) echo "Extreme Alert, immediate observed (4371)" ;;
    severe) echo "Severe Alert, immediate observed (4373)" ;;
    amber) echo "AMBER Alert (4377)" ;;
    test) echo "RMT Required Monthly Test (4378)" ;;
    exercise) echo "Exercise Alert (4379)" ;;
    publicsafety) echo "Public Safety Alert (4383)" ;;
    etws-quake) echo "ETWS Earthquake (4352)" ;;
    etws-tsunami) echo "ETWS Tsunami (4353)" ;;
    etws-quaketsunami) echo "ETWS Earthquake+Tsunami (4354)" ;;
    etws-test) echo "ETWS Test (4355)" ;;
    *) echo "$1" ;;
  esac
}

# ---- 5G NR band catalogue (matches gen_cmas_config.py) ----
# Format: band|name|arfcn_min|arfcn_max|step|default|scslist|bwlist|zmq_max_bw
cmas5g_band_catalogue() {
cat << 'EOF'
n3|n3 FDD 1800 MHz|361000|376000|1|370000|15|20|0
n28|n28 FDD 700 MHz|151600|160600|20|153600|15|5 10 20|10
n41|n41 TDD 2.5 GHz|499200|537999|1|518600|30|10 20|10
n77|n77 TDD C-band 3.7 GHz|620000|680000|1|646666|30|10 20|10
n78|n78 TDD 3.5 GHz|620000|653333|1|632628|30|20|0
EOF
}

_band_row() {
  local band="$1"
  cmas5g_band_catalogue | awk -F'|' -v b="$band" '$1==b {print}'
}

cmas5g_bands() { cmas5g_band_catalogue | cut -d'|' -f1; }
cmas5g_band_name() { _band_row "$1" | cut -d'|' -f2; }
cmas5g_band_arfcn_min() { _band_row "$1" | cut -d'|' -f3; }
cmas5g_band_arfcn_max() { _band_row "$1" | cut -d'|' -f4; }
cmas5g_band_arfcn_step() { _band_row "$1" | cut -d'|' -f5; }
cmas5g_band_default_arfcn() { _band_row "$1" | cut -d'|' -f6; }
cmas5g_band_scs_options() { _band_row "$1" | cut -d'|' -f7; }
cmas5g_band_bw_options() { _band_row "$1" | cut -d'|' -f8; }
cmas5g_band_zmq_max_bw() { _band_row "$1" | cut -d'|' -f9; }

cmas5g_arfcn_valid() {
  local band="$1" arfcn="$2"
  local min max step
  min=$(cmas5g_band_arfcn_min "$band")
  max=$(cmas5g_band_arfcn_max "$band")
  step=$(cmas5g_band_arfcn_step "$band")
  [ "$arfcn" -ge "$min" ] && [ "$arfcn" -le "$max" ] && [ $(( (arfcn - min) % step )) -eq 0 ]
}

cmas5g_bw_valid() {
  local band="$1" bw="$2"
  cmas5g_band_bw_options "$band" | tr ' ' '\n' | grep -qx "$bw"
}

cmas5g_zmq_bw_ok() {
  local band="$1" bw="$2"
  local max; max=$(cmas5g_band_zmq_max_bw "$band")
  [ "$bw" -le "$max" ]
}

# NR-ARFCN -> MHz per 3GPP TS 38.104
cmas5g_arfcn_mhz() {
  local a="$1"
  if [ "$a" -le 599999 ]; then
    awk -v a="$a" 'BEGIN{printf "%.2f", a*0.005}'
  elif [ "$a" -le 2016666 ]; then
    awk -v a="$a" 'BEGIN{printf "%.2f", 3000.0 + (a-600000)*0.015}'
  else
    awk -v a="$a" 'BEGIN{printf "%.2f", 24250.08 + (a-2016666)*0.060}'
  fi
}

cmas5g_default_srate() {
  local band="$1" bw="$2"
  case "$band" in
    n3)
      case "$bw" in 5) echo 7.68 ;; 10) echo 11.52 ;; 20) echo 30.72 ;; esac ;;
    n28)
      case "$bw" in 5) echo 7.68 ;; 10) echo 11.52 ;; 20) echo 23.04 ;; esac ;;
    n41|n77|n78)
      case "$bw" in 10) echo 11.52 ;; 20) echo 23.04 ;; esac ;;
  esac
}

cmas5g_default_scs() {
  case "$1" in n3|n28) echo 15 ;; n41|n77|n78) echo 30 ;; esac
}

# PLMN validation: 5 digits, MCC first 3, MNC last 2
cmas5g_plmn_valid() {
  [[ "$1" =~ ^[0-9]{5}$ ]]
}

# ---- misc ----
serial_current() {
  local t="$1"
  [ -f "$CMAS5G_SERIAL_STATE" ] && grep -E "^$t=" "$CMAS5G_SERIAL_STATE" | cut -d= -f2 || echo 0
}
log_cmd() { echo "$(date '+%F %T') $*" >> "$CMAS5G_STATE_DIR/history.log"; }

cmas5g_rf_mode_valid() { [ "$1" = "uhd" ] || [ "$1" = "zmq" ]; }

cmas5g_rf_label() {
  case "$1" in
    uhd) echo "USRP B210 (direct UHD)" ;;
    zmq) echo "HackRF One (ZMQ bridge)" ;;
    *)   echo "${1:-unknown}" ;;
  esac
}

# ---- status helper ----
cmas5g_status_line() {
  state_init
  local band arfcn bw scs srate plmn
  band=$(state_get BAND); arfcn=$(state_get DL_ARFCN); bw=$(state_get BW)
  scs=$(state_get SCS); srate=$(state_get SRATE); plmn=$(state_get PLMN)
  printf "  %-11s %s, dl_arfcn %s (%s MHz), %s MHz, %s kHz, srate %s Msps\n" \
    "Cell" "$(cmas5g_band_name "$band")" "$arfcn" "$(cmas5g_arfcn_mhz "$arfcn")" "$bw" "$scs" "$srate"
  printf "  %-11s %s-%s\n" "PLMN" "${plmn:0:3}" "${plmn:3:2}"
}
