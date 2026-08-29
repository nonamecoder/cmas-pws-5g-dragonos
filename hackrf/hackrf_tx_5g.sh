#!/bin/bash
# hackrf_tx_5g.sh — HackRF transmit stage for cmas-pws-5g-dragonos.
#
# Streams OCUDU ZMQ baseband output to a HackRF One.  The 5G gNB must be
# started with --rf-mode zmq so it publishes I/Q on its ZMQ tx_port
# (default tcp://127.0.0.1:2000).  The port is resolved in this order:
#   1. $ZMQ_TX_PORT env override
#   2. tx_port= in the active generated config
#      ($CMAS_ACTIVE_CFG, default /tmp/cmas_gnb_active.yml)
#   3. tcp://127.0.0.1:2000 fallback
#
# Usage:
#   hackrf_tx_5g.sh --band n28 --arfcn 153600 --bw 10 --srate 11.52
#
# The HackRF One max sample rate is ~20 Msps, so 5G NR channel bandwidth is
# limited to 10 MHz (11.52 Msps) or 5 MHz (7.68 Msps).
#
# The gNB binds its ZMQ ports on the n3ns network-namespace loopback, so the
# bridge runs INSIDE the netns ('ip netns exec n3ns python3 ...'); the
# hackrf_transfer side of the pipe stays OUTSIDE on the host USB stack.
#
# With no HackRF attached the script still drains tx_port to /dev/null
# (null-sink mode, ALLOW_NULL_SINK=1 default): an undrained tx_port wedges
# the gNB's TX buffer, so draining keeps the cell alive for bench captures.
#
# The bridge pid is recorded in $CMAS_BRIDGE_PIDFILE (default
# /tmp/cmas5g_bridge.pid) so cmas5g-stop kills by pid, not by pkill pattern.

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRIDGE="$SCRIPT_DIR/zmq_to_hackrf_pipe.py"

BAND=""
ARFCN=""
BW=""
SRATE=""
TX_VGA_GAIN="${TX_VGA_GAIN:-47}"
AMP_ENABLE="${AMP_ENABLE:-1}"
FIXED_SCALE="${FIXED_SCALE:-0}"
# 0 = do not wait for the gNB port before starting the bridge; the bridge
# retries on its own and an early drain is what keeps the gNB TX buffer sane
WAIT_ZMQ="${WAIT_ZMQ:-0}"
ALLOW_NULL_SINK="${ALLOW_NULL_SINK:-1}"
CMAS_BRIDGE_PIDFILE="${CMAS_BRIDGE_PIDFILE:-/tmp/cmas5g_bridge.pid}"

# ZMQ tx_port resolution: $ZMQ_TX_PORT env > tx_port= in the active generated
# config > loopback default (port 2000 matches gen_cmas_config.py).
ACTIVE_CFG="${CMAS_ACTIVE_CFG:-/tmp/cmas_gnb_active.yml}"
tx_port_from_config() {
  [ -f "$ACTIVE_CFG" ] || return 0
  sed -n 's/.*tx_port=\([^,[:space:]]*\).*/\1/p' "$ACTIVE_CFG" 2>/dev/null | head -1 || true
}
ZMQ_TX_PORT="${ZMQ_TX_PORT:-$(tx_port_from_config)}"
ZMQ_TX_PORT="${ZMQ_TX_PORT:-tcp://127.0.0.1:2000}"

# The gNB ZMQ ports bind the n3ns namespace loopback: run the bridge (and the
# port check) inside the netns when it exists; hackrf_transfer stays outside.
NETNS=()
if ip netns list 2>/dev/null | grep -qw n3ns; then
  NETNS=(ip netns exec n3ns)
fi

usage() {
  cat <<EOF
Usage: $(basename "$0") --band BAND --arfcn ARFCN --bw MHz --srate Msps

  -b, --band    n3|n28|n41|n77|n78
  -a, --arfcn   downlink NR-ARFCN
  -w, --bw      channel bandwidth in MHz (ZMQ/HackRF: 5 or 10)
  -s, --srate   sample rate in Msps (must match gNB srate / base_srate)
  -x, --gain    HackRF TX VGA gain 0-47 (default ${TX_VGA_GAIN})
      --amp     HackRF RF amplifier 0|1 (default ${AMP_ENABLE})
  -h, --help    Show this help

Environment:
  ZMQ_TX_PORT     override the gNB ZMQ endpoint (default: tx_port from
                  ${CMAS_ACTIVE_CFG:-/tmp/cmas_gnb_active.yml}, else tcp://127.0.0.1:2000)
  CMAS_ACTIVE_CFG path of the active generated gNB config
  ALLOW_NULL_SINK 1 (default): with no HackRF present, drain the gNB stream
                  to /dev/null instead of exiting; 0: hard-fail without HW
  CMAS_BRIDGE_PIDFILE  bridge pidfile (default /tmp/cmas5g_bridge.pid)

Example:
  $(basename "$0") --band n28 --arfcn 153600 --bw 10 --srate 11.52
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -b|--band)   BAND="$2"; shift 2 ;;
    -a|--arfcn)  ARFCN="$2"; shift 2 ;;
    -w|--bw)     BW="$2"; shift 2 ;;
    -s|--srate)  SRATE="$2"; shift 2 ;;
    -x|--gain)   TX_VGA_GAIN="$2"; shift 2 ;;
    --amp)       AMP_ENABLE="$2"; shift 2 ;;
    -h|--help)   usage; exit 0 ;;
    *) echo -e "${RED}[!] Unknown option: $1${NC}"; usage; exit 1 ;;
  esac
done

if [ -z "$BAND" ] || [ -z "$ARFCN" ] || [ -z "$BW" ] || [ -z "$SRATE" ]; then
  usage; exit 1
fi

# ---- NR-ARFCN -> Hz per 3GPP TS 38.104 ----
nr_arfcn_to_hz() {
  local a="$1"
  awk -v a="$a" 'BEGIN{
    if (a <= 599999) {
      f = a * 0.005
    } else if (a <= 2016666) {
      f = 3000.0 + (a - 600000) * 0.015
    } else {
      f = 24250.08 + (a - 2016666) * 0.060
    }
    printf "%.0f", f * 1e6
  }'
}

if ! FREQ_HZ=$(nr_arfcn_to_hz "$ARFCN"); then
  echo -e "${RED}[!] Failed to convert ARFCN ${ARFCN} to frequency.${NC}"
  exit 1
fi

# sample rate in Hz for hackrf_transfer
SRATE_HZ=$(awk -v s="$SRATE" 'BEGIN{printf "%.0f", s*1e6}')

# ---- preflight ----
if [ ! -f "$BRIDGE" ]; then
  echo -e "${RED}[!] Bridge not found: $BRIDGE${NC}"; exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo -e "${RED}[!] python3 not found in PATH${NC}"; exit 1
fi
# No HackRF software/hardware: fall back to null-sink mode (drain tx_port to
# /dev/null) instead of dying — an undrained tx_port wedges the gNB TX buffer.
NULL_SINK=0
if ! command -v hackrf_transfer >/dev/null 2>&1; then
  echo -e "${YELLOW}[!] hackrf_transfer not found in PATH${NC}"
  NULL_SINK=1
elif ! hackrf_info >/dev/null 2>&1; then
  echo -e "${YELLOW}[!] HackRF not detected (hackrf_info failed)${NC}"
  NULL_SINK=1
fi
if [ "$NULL_SINK" -eq 1 ]; then
  if [ "$ALLOW_NULL_SINK" != "1" ]; then
    echo -e "${RED}[!] no usable HackRF and ALLOW_NULL_SINK=$ALLOW_NULL_SINK — aborting${NC}"
    exit 1
  fi
  echo -e "${YELLOW}[*] null-sink mode: draining the gNB ZMQ stream to /dev/null so the${NC}"
  echo -e "${YELLOW}[*]   cell stays up (bench/capture use; nothing goes on the air)${NC}"
fi

# Wait (best effort) for the OCUDU ZMQ TX port (it binds INSIDE the netns).
# Default is NOT to wait: the bridge retries the connection forever on its own
# (REQ_RELAXED resend), and every second spent waiting here is a second the
# tx_port goes undrained — an undrained tx_port wedges the gNB TX buffer.
ZMQ_PORT_NUM="${ZMQ_TX_PORT##*:}"
zmq_listening() { "${NETNS[@]}" ss -tlnH 2>/dev/null | grep -q ":${ZMQ_PORT_NUM}[[:space:]]"; }
if [ "$WAIT_ZMQ" -gt 0 ] && ! zmq_listening; then
  echo -e "${YELLOW}[*] Waiting up to ${WAIT_ZMQ}s for gNB ZMQ port ${ZMQ_PORT_NUM} ...${NC}"
  for _ in $(seq 1 "$WAIT_ZMQ"); do
    zmq_listening && break
    sleep 1
  done
  zmq_listening || echo -e "${YELLOW}[!] ZMQ port ${ZMQ_PORT_NUM} not up yet; bridge will keep retrying.${NC}"
fi

FREQ_MHZ=$(awk -v f="$FREQ_HZ" 'BEGIN{printf "%.3f", f/1e6}')
SRATE_MHZ=$(awk -v f="$SRATE_HZ" 'BEGIN{printf "%.3f", f/1e6}')

echo -e "${CYAN}===============================================================${NC}"
if [ "$NULL_SINK" -eq 1 ]; then
  echo -e "${CYAN}  5G NULL-SINK : ${FREQ_MHZ} MHz (${BAND}, ARFCN ${ARFCN}) | ${SRATE_MHZ} Msps${NC}"
  echo -e "${CYAN}  ZMQ ${ZMQ_TX_PORT} -> /dev/null (no HackRF present)${NC}"
else
  echo -e "${CYAN}  5G HackRF TX : ${FREQ_MHZ} MHz (${BAND}, ARFCN ${ARFCN}) | ${SRATE_MHZ} Msps${NC}"
  echo -e "${CYAN}  TX VGA ${TX_VGA_GAIN} dB | RF amp ${AMP_ENABLE} | ZMQ ${ZMQ_TX_PORT}${NC}"
fi
echo -e "${CYAN}===============================================================${NC}"
[ "$NULL_SINK" -eq 1 ] || echo -e "${YELLOW}  Faraday cage REQUIRED. Authorized research use only.${NC}"

# ---- cleanup ----
BRIDGE_PID=""
cleanup() {
  echo -e "\n${YELLOW}[*] Stopping 5G HackRF transmit ...${NC}"
  # kill the bridge by its recorded pid; the [z]-escaped pkill is only a
  # backstop and can never match this script's own cmdline (self-match hazard)
  if [ -n "$BRIDGE_PID" ] && kill -0 "$BRIDGE_PID" 2>/dev/null; then
    kill "$BRIDGE_PID" 2>/dev/null || true
  fi
  pkill -f "[z]mq_to_hackrf_pipe.py" 2>/dev/null || true
  pkill -x hackrf_transfer 2>/dev/null || true
  rm -f "$CMAS_BRIDGE_PIDFILE"
  echo -e "${GREEN}[+] 5G HackRF TX stopped${NC}"
}
trap cleanup EXIT INT TERM

# ---- run ----
# The bridge (ZMQ client) runs INSIDE the gNB netns; hackrf_transfer stays
# OUTSIDE on the host USB stack.  The process substitution keeps $! pointing
# at the bridge so its pid can be recorded for cmas5g-stop.
if [ "$NULL_SINK" -eq 1 ]; then
  echo -e "${GREEN}[+] Starting 5G bridge -> /dev/null (null sink, Ctrl+C to stop)${NC}"
  "${NETNS[@]}" python3 "$BRIDGE" --port "$ZMQ_TX_PORT" --sample-rate "$SRATE_HZ" \
      --fixed-scale "$FIXED_SCALE" > /dev/null &
else
  echo -e "${GREEN}[+] Starting 5G bridge -> hackrf_transfer (Ctrl+C to stop)${NC}"
  "${NETNS[@]}" python3 "$BRIDGE" --port "$ZMQ_TX_PORT" --sample-rate "$SRATE_HZ" \
      --fixed-scale "$FIXED_SCALE" \
    > >(hackrf_transfer -t - -f "$FREQ_HZ" -s "$SRATE_HZ" \
        -x "$TX_VGA_GAIN" -a "$AMP_ENABLE") &
fi
BRIDGE_PID=$!
echo "$BRIDGE_PID" > "$CMAS_BRIDGE_PIDFILE"
wait "$BRIDGE_PID"
