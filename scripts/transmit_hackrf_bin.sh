#!/bin/bash
# scripts/transmit_hackrf_bin.sh — transmit a pre-generated HackRF .bin file in a loop.
#
# Reads the JSON sidecar next to the .bin for frequency/sample-rate, then runs
# hackrf_transfer with the file on repeat (-R).
#
# Usage:
#   transmit_hackrf_bin.sh                       # interactive: list files in TX_DIR
#   transmit_hackrf_bin.sh <file.bin>            # transmit given file
#   transmit_hackrf_bin.sh <file.bin> -f <Hz>    # override TX frequency
#   transmit_hackrf_bin.sh <file.bin> -s <Hz>    # override sample rate
#   transmit_hackrf_bin.sh <file.bin> -x <dB>    # override TX VGA gain
#
# Run as root (re-execs with sudo if needed).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
. "$PROJECT_ROOT/bin/cmas5g-common"

TX_DIR="$PROJECT_ROOT/hackrf-tx-files"
DEFAULT_GAIN=47
DEFAULT_AMP=1

usage() {
  cat <<EOF
Usage: $(basename "$0") [file.bin] [-f Hz] [-s Hz] [-x dB]

Transmit a pre-generated HackRF .bin file in a loop.
Without arguments, lists the files in $TX_DIR and prompts.

  file.bin    Path to the int8 I/Q .bin file (sidecar .json is read if present)
  -f Hz       Override TX carrier frequency (default from .json or current ARFCN)
  -s Hz       Override sample rate (default from .json or 11520000)
  -x dB       Override HackRF TX VGA gain (default $DEFAULT_GAIN)
  -y          Skip Faraday-cage confirmation
  -h          Show this help
EOF
}

# Re-exec under sudo if not root.
if [ "$(id -u)" -ne 0 ]; then
  exec sudo -E "$0" "$@"
fi

# ---- parse args ------------------------------------------------------------
FILE=""
FREQ_OVERRIDE=""
SRATE_OVERRIDE=""
GAIN_OVERRIDE=""
ASSUME_YES="${CMAS_ASSUME_YES:-0}"

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -f) FREQ_OVERRIDE="$2"; shift 2 ;;
    -s) SRATE_OVERRIDE="$2"; shift 2 ;;
    -x) GAIN_OVERRIDE="$2"; shift 2 ;;
    -y) ASSUME_YES=1; shift ;;
    -*) echo "unknown option: $1" >&2; usage; exit 2 ;;
    *) FILE="$1"; shift ;;
  esac
done

# Interactive picker if no file given
if [ -z "$FILE" ]; then
  echo "Available HackRF transmit files in $TX_DIR:"
  ls -lt "$TX_DIR"/*.bin 2>/dev/null | awk '{print $9}' | head -20 || { echo "(none)"; exit 1; }
  echo -n "Enter file path: "
  read -r FILE
fi

[ -f "$FILE" ] || { echo "error: file not found: $FILE" >&2; exit 1; }

# Read sidecar if present
META="${FILE%.bin}.json"
FREQ=""; SRATE=""; GAIN="$DEFAULT_GAIN"; AMP="$DEFAULT_AMP"
if [ -f "$META" ]; then
  FREQ=$(python3 -c "import json,sys; d=json.load(open('$META')); print(d.get('freq_hz',''))" 2>/dev/null || true)
  SRATE=$(python3 -c "import json,sys; d=json.load(open('$META')); print(d.get('sample_rate_sps',''))" 2>/dev/null || true)
  GAIN=$(python3 -c "import json,sys; d=json.load(open('$META')); print(d.get('gain',$DEFAULT_GAIN))" 2>/dev/null || echo "$DEFAULT_GAIN")
  AMP=$(python3 -c "import json,sys; d=json.load(open('$META')); print(d.get('amp',$DEFAULT_AMP))" 2>/dev/null || echo "$DEFAULT_AMP")
fi

[ -n "$FREQ_OVERRIDE" ] && FREQ="$FREQ_OVERRIDE"
[ -n "$SRATE_OVERRIDE" ] && SRATE="$SRATE_OVERRIDE"
[ -n "$GAIN_OVERRIDE" ] && GAIN="$GAIN_OVERRIDE"

if [ -z "$FREQ" ] || [ -z "$SRATE" ]; then
  echo "error: cannot determine frequency/sample-rate (no .json sidecar and no overrides)" >&2
  exit 1
fi

# RF gate
cmas_confirm_rf zmq "$ASSUME_YES" || exit 1

cmas_info "Transmitting $FILE"
cmas_info "  Frequency: ${FREQ} Hz"
cmas_info "  Sample rate: ${SRATE} sps"
cmas_info "  TX gain: ${GAIN} dB"

exec hackrf_transfer -t "$FILE" -f "$FREQ" -s "$SRATE" -x "$GAIN" -a "$AMP" -R
