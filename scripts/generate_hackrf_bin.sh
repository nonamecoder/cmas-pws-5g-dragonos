#!/bin/bash
# scripts/generate_hackrf_bin.sh — generate a HackRF-playable .bin file from OCUDU ZMQ output.
#
# Captures the baseband I/Q that the OCUDU gNB emits over its ZMQ tx_port and
# writes it to hackrf-tx-files/ as an int8 interleaved .bin file, ready for
# hackrf_transfer -t <file> -s <rate> -f <freq> ... -R.
#
# Usage:
#   generate_hackrf_bin.sh                    # interactive prompt
#   generate_hackrf_bin.sh "message text"     # use given message, default 30s
#   generate_hackrf_bin.sh "message text" 30  # explicit duration
#
# Run as root (re-execs with sudo if needed).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
. "$PROJECT_ROOT/bin/cmas5g-common"

TX_DIR="$PROJECT_ROOT/hackrf-tx-files"
DEFAULT_SECONDS=30
DEFAULT_FIXED_SCALE="${CMAS5G_HACKRF_FIXED_SCALE:-80}"
DEFAULT_LOOP_COPIES="${CMAS5G_HACKRF_LOOP_COPIES:-4}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] ["message"] [seconds]

Generate a HackRF-playable .bin file from the OCUDU gNB ZMQ output.
The file is saved to $TX_DIR/ with a JSON sidecar containing cell params.

Options:
  --serial N           Use a specific 16-bit CMAS serial (decimal or 0x...).
                       If omitted, the serial is auto-advanced.
  --type TYPE          Alert type (presidential|extreme|...); default from saved state.
  --band BAND          Band (n3|n28|n41|n77|n78); default from saved state.
  --arfcn N            Downlink NR-ARFCN; default from saved state / band default.
  --bw MHz             Channel bandwidth; default from saved state.
  --scs kHz            Subcarrier spacing; default from saved state / band default.
  --plmn MCCMNC        5-digit PLMN; default from saved state.
  -y                   Skip Faraday-cage confirmation.

Positional:
  message    CMAS warning message (defaults to current config)
  seconds    capture duration, default $DEFAULT_SECONDS

Environment:
  CMAS5G_HACKRF_FIXED_SCALE   baseband scale (default $DEFAULT_FIXED_SCALE)
  CMAS5G_HACKRF_LOOP_COPIES   loop tiling factor (default $DEFAULT_LOOP_COPIES)
EOF
}

# Re-exec under sudo if not root.
if [ "$(id -u)" -ne 0 ]; then
  exec sudo -E "$0" "$@"
fi

# ---- parse args ------------------------------------------------------------
MSG=""
SECONDS="$DEFAULT_SECONDS"
SERIAL="auto"
TYPE=""
BAND=""
ARFCN=""
BW=""
SCS=""
PLMN=""
ASSUME_YES=0

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --serial) SERIAL="$2"; shift 2 ;;
    --type) TYPE="$2"; shift 2 ;;
    --band) BAND="$2"; shift 2 ;;
    --arfcn) ARFCN="$2"; shift 2 ;;
    --bw) BW="$2"; shift 2 ;;
    --scs) SCS="$2"; shift 2 ;;
    --plmn) PLMN="$2"; shift 2 ;;
    -y) ASSUME_YES=1; shift ;;
    -*)
      # If it looks like a negative number (e.g. seconds), treat as positional
      if [[ "$1" =~ ^-[0-9] ]]; then
        SECONDS="${1#-}"; shift
      else
        echo "unknown option: $1" >&2; usage; exit 2
      fi
      ;;
    *)
      if [ -z "$MSG" ]; then
        MSG="$1"
      else
        SECONDS="$1"
      fi
      shift
      ;;
  esac
done

state_init
[ -n "$TYPE" ]  || TYPE="$(state_get TYPE)"
[ -n "$BAND" ]  || BAND="$(state_get BAND)"
[ -n "$BW" ]    || BW="$(state_get BW)"
[ -n "$PLMN" ]  || PLMN="$(state_get PLMN)"
[ -n "$ARFCN" ] || ARFCN="$(state_get DL_ARFCN)"
[ -n "$SCS" ]   || SCS="$(state_get SCS)"
[ -n "$MSG" ]   || MSG="$(state_get MESSAGE)"

SRATE="$(cmas5g_default_srate "$BAND" "$BW")"

# Validate
if ! cmas5g_bw_valid "$BAND" "$BW"; then
  echo "error: bandwidth $BW MHz not supported for $BAND" >&2; exit 1
fi
if ! cmas5g_arfcn_valid "$BAND" "$ARFCN"; then
  echo "error: dl_arfcn $ARFCN invalid for $BAND" >&2; exit 1
fi
if ! cmas5g_plmn_valid "$PLMN"; then
  echo "error: PLMN '$PLMN' must be 5 digits" >&2; exit 1
fi
if [ "$BW" -gt 10 ]; then
  echo "error: HackRF path supports at most 10 MHz (got $BW MHz)" >&2; exit 1
fi

FREQ_HZ=$(awk -v m="$(cmas5g_arfcn_mhz "$ARFCN")" 'BEGIN{printf "%d", m*1e6}')
SRATE_HZ=$(awk -v s="$SRATE" 'BEGIN{printf "%d", s*1e6}')

# RF gate
cmas_confirm_rf zmq "$ASSUME_YES" || exit 1

mkdir -p "$TX_DIR"
TS=$(date +%Y%m%d_%H%M%S)
SAFE_MSG=$(echo "$MSG" | tr -c '[:alnum:]_' '_' | cut -c1-40)
BASENAME="cmas5g_${PLMN}_${BAND}_${ARFCN}_${TS}_${SAFE_MSG}"
RAW_BIN="$TX_DIR/${BASENAME}_raw.bin"
LOOP_BIN="$TX_DIR/${BASENAME}.bin"
META="$TX_DIR/${BASENAME}.json"

# Make sure nothing is running
cmas_stop_gnb 2>/dev/null || true
cmas_stop_hackrf_bridge 2>/dev/null || true
cmas_stop_ul_feeder 2>/dev/null || true

# Start gNB in ZMQ mode
cmas_info "Starting OCUDU gNB in ZMQ mode for capture..."
if ! python3 "$PROJECT_ROOT/scripts/gen_cmas_config.py" \
     -t "$TYPE" -m "$MSG" -s "$SERIAL" \
     --band "$BAND" --dl-arfcn "$ARFCN" --bw "$BW" --scs "$SCS" --srate "$SRATE" \
     --plmn "$PLMN" --rf-mode zmq -o "$CMAS_ACTIVE_CFG"; then
  echo "error: config generation failed" >&2
  exit 1
fi

cmas_ensure_netns || exit 1
cmas_ensure_ella  || exit 1
# Do not start the live HackRF bridge; we want to capture to a file instead.
CMAS_SKIP_HACKRF_BRIDGE=1 cmas_start_gnb "$CMAS_ACTIVE_CFG" || exit 1

# The gNB ZMQ ports bind inside the n3ns namespace loopback; the capture bridge
# must run inside the same netns.
NETNS=()
if ip netns list 2>/dev/null | grep -qw n3ns; then
  NETNS=(ip netns exec n3ns)
fi

cmas_info "Capturing ${SECONDS}s of ZMQ I/Q (scale=$DEFAULT_FIXED_SCALE)..."
"${NETNS[@]}" python3 "$PROJECT_ROOT/hackrf/zmq_to_hackrf_pipe.py" \
  --port tcp://127.0.0.1:2000 \
  --sample-rate "$SRATE_HZ" \
  --output "$RAW_BIN" \
  --max-seconds "$SECONDS" \
  --fixed-scale "$DEFAULT_FIXED_SCALE" \
  --status-interval 5

# Stop gNB
cmas_stop_gnb || true
cmas_stop_hackrf_bridge || true
cmas_stop_ul_feeder || true

# Tile for loop replay
cmas_info "Post-processing: tiling ${DEFAULT_LOOP_COPIES}x for loop replay..."
python3 - <<PY
import os, struct, math
raw = open("$RAW_BIN", "rb").read()
samples = len(raw) // 2
frame = int(round(${SRATE_HZ} * 0.01))  # 10 ms frame
# find first non-silent frame
start = 0
while start + frame <= samples and all(b == 0 for b in raw[start*2:(start+frame)*2]):
    start += frame
# trim trailing silence
trim_end = samples
while trim_end > start + frame and all(b == 0 for b in raw[(trim_end-frame)*2:trim_end*2]):
    trim_end -= frame
if trim_end <= start:
    trimmed = raw
else:
    trimmed = raw[start*2:trim_end*2]
loop = trimmed * ${DEFAULT_LOOP_COPIES}
open("$LOOP_BIN", "wb").write(loop)
print(f"[fix-bin] raw {len(raw)} bytes -> trimmed {len(trimmed)} bytes -> loop {len(loop)} bytes")
PY

cat > "$META" <<EOF
{
  "band": "$BAND",
  "dl_arfcn": $ARFCN,
  "bandwidth_mhz": $BW,
  "scs_khz": $SCS,
  "sample_rate_sps": $SRATE_HZ,
  "freq_hz": $FREQ_HZ,
  "plmn": "$PLMN",
  "message": "$MSG",
  "raw_file": "$RAW_BIN",
  "loop_file": "$LOOP_BIN",
  "loop_copies": $DEFAULT_LOOP_COPIES,
  "gain": 47,
  "amp": 1
}
EOF

cmas_info "Saved loop-ready file: $LOOP_BIN"
cmas_info "Transmit with: cmas5g-transmit-bin \"$LOOP_BIN\""
