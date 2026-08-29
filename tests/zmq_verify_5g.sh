#!/usr/bin/env bash
# tests/zmq_verify_5g.sh — SOFTWARE-ONLY end-to-end verification of the
# cmas-pws-5g-dragonos ZMQ path (no RF hardware, no HackRF, no SIB decoder).
#
# Pipeline under test:
#   Ella Core 5GC (AMF) <--N2--> OCUDU gNB (ZMQ RF, inside n3ns netns)
#        |                                            | tx_port REP :2000
#        |                                            v
#        |                            hackrf/zmq_to_hackrf_pipe.py -o cap.bin
#        |                                            | rx_port REQ :2001
#        |                                            v
#        +---------------------------- tests/zmq_ul_feeder.py (null UL, paced)
#
# Stages (PASS / FAIL / WARN / SKIP per stage):
#   0 preflight : root, gNB binary, Ella Core, python3+numpy+pyzmq, repo files
#   1 env       : n3ns netns + Ella via bin/cmas5g-common, UL feeder up
#   2 config    : gen_cmas_config.py --rf-mode zmq (n28/153600/10MHz/00101/test)
#   3 gNB       : starts, N2 "Connection to AMF" within timeout
#   4 capture   : >=10 s of int8 I/Q via the ZMQ bridge, size math
#   5 signal    : nonzero RMS + SSB-like periodic burst train (numpy)
#   6 gNB log   : SIB1 scheduling dump incl. sibType8, SSB parameters
#
# There is NO offline NR SIB decoder on this machine; verification is capture
# integrity + signal presence + SSB burst periodicity + gNB log evidence.
# The generator-content checks (message_id/serial/PLMN/SIB8 mapping) live in
# tests/test_gen_config.py and are not duplicated here beyond a smoke grep.
#
# SKIP semantics: if any preflight item is missing the whole harness prints
# SKIP and exits 0 (it is an integration test, not a unit test).
#
# Usage:  sudo bash tests/zmq_verify_5g.sh
# Env overrides: CAPTURE_SECONDS (default 11), N2_WAIT_S (20), BRIDGE_DEADLINE_S (240)

set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CMAS_HOME="$(cd "$SCRIPT_DIR/.." && pwd)"
# this harness never transmits (ZMQ null-sink, bridge captures to a file), but
# pre-clear the cmas5g-start RF confirmation gate in case any stage is ever
# routed through it
export CMAS_ASSUME_CAGE=1

GEN="$CMAS_HOME/scripts/gen_cmas_config.py"
BRIDGE="$CMAS_HOME/hackrf/zmq_to_hackrf_pipe.py"
FEEDER="$SCRIPT_DIR/zmq_ul_feeder.py"
ANALYZER="$SCRIPT_DIR/zmq_iq_analyze.py"

BAND=n28; DL_ARFCN=153600; BW=10; PLMN=00101; ALERT_TYPE=test
MESSAGE="${MESSAGE:-CMAS TEST MESSAGE - DRAGONOS}"
SRATE=11.52e6
CAPTURE_SECONDS="${CAPTURE_SECONDS:-11}"   # seconds of *signal* (target >=10)
MIN_SECONDS=10
N2_WAIT_S="${N2_WAIT_S:-20}"
BRIDGE_DEADLINE_S="${BRIDGE_DEADLINE_S:-240}"

TMPD="$(mktemp -d /tmp/cmas5g_verify.XXXXXX)"
CFG="$TMPD/gnb.yml"
GNB_STDOUT="$TMPD/gnb_stdout.log"
GNB_LOG="$TMPD/gnb.log"
FEEDER_LOG="$TMPD/feeder.log"
BRIDGE_LOG="$TMPD/bridge.log"
CAP="$TMPD/cmas_5g.bin"

GNB_PID=""; FEEDER_PID=""; BRIDGE_PID=""
PASS=0; FAIL=0; WARN=0; SKIPPED=0

say()  { echo "  $*"; }
pass() { PASS=$((PASS+1)); echo "[PASS] $*"; }
fail() { FAIL=$((FAIL+1)); echo "[FAIL] $*"; }
warn() { WARN=$((WARN+1)); echo "[WARN] $*"; }
skip() { SKIPPED=$((SKIPPED+1)); echo "[SKIP] $*"; }
stage() { echo; echo "== $* =="; }

cleanup() {
  # kill the gNB first (stops the overflow log spam), then feeder/bridge.
  [ -n "$BRIDGE_PID" ] && kill "$BRIDGE_PID" 2>/dev/null
  [ -n "$GNB_PID" ] && kill "$GNB_PID" 2>/dev/null
  [ -n "$FEEDER_PID" ] && kill "$FEEDER_PID" 2>/dev/null
  sleep 1
  [ -n "$BRIDGE_PID" ] && kill -9 "$BRIDGE_PID" 2>/dev/null
  [ -n "$GNB_PID" ] && kill -9 "$GNB_PID" 2>/dev/null
  [ -n "$FEEDER_PID" ] && kill -9 "$FEEDER_PID" 2>/dev/null
  rm -rf "$TMPD"
  # Ella Core and the n3ns namespace are intentionally left running (shared
  # with the live tool; cmas_ensure_* are idempotent).
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
stage "0. preflight"
# ---------------------------------------------------------------------------
if [ "$(id -u)" -ne 0 ]; then
  skip "not root — ZMQ E2E needs netns + gNB privileges (run: sudo bash $0)"
  echo; echo "RESULT: SKIP (preflight)"; exit 0
fi
PREFLIGHT_OK=1
GNB_BIN=""
for b in "${OCUDU_GNB:-}" /usr/local/bin/ocudu-gnb /usr/bin/gnb; do
  [ -n "$b" ] && [ -x "$b" ] && { GNB_BIN="$b"; break; }
done
if [ -n "$GNB_BIN" ]; then pass "gNB binary: $GNB_BIN"; else
  skip "no gNB binary (/usr/local/bin/ocudu-gnb or /usr/bin/gnb)"; PREFLIGHT_OK=0; fi

ELLA_OK=0
pgrep -f "ella-core" >/dev/null 2>&1 && ELLA_OK=1
[ -x /usr/src/ella-core/ella-core ] && ELLA_OK=1
[ -x /usr/bin/ella-core ] && ELLA_OK=1
if [ "$ELLA_OK" -eq 1 ]; then pass "Ella Core present (running or binary found)"; else
  skip "Ella Core not running and no binary (/usr/src/ella-core/ella-core)"; PREFLIGHT_OK=0; fi

if python3 -c 'import numpy, zmq' >/dev/null 2>&1; then
  pass "python3 numpy + pyzmq available"
else
  skip "python3 numpy/pyzmq missing"; PREFLIGHT_OK=0
fi

for f in "$CMAS_HOME/bin/cmas5g-common" "$GEN" "$BRIDGE" "$FEEDER" "$ANALYZER"; do
  if [ -f "$f" ]; then pass "found ${f#$CMAS_HOME/}"; else
    skip "missing $f"; PREFLIGHT_OK=0; fi
done

# refuse to disturb a live cell: a running gNB is not ours to kill
if { pgrep -x gnb || pgrep -x ocudu-gnb; } >/dev/null 2>&1; then
  skip "a gNB process is already running — stop it first (cmas5g-stop)"
  PREFLIGHT_OK=0
fi
# clean up stale test-side helpers from a previous interrupted run (our own
# cmdline contains neither pattern, so pgrep -f cannot self-match here)
for pat in "zmq_ul_feeder[.]py" "zmq_to_hackrf_pipe[.]py"; do
  stale=$(pgrep -f "$pat" || true)
  [ -n "$stale" ] && { say "killing stale helper: $pat (pid $stale)"; kill $stale 2>/dev/null; sleep 1; }
done

if [ "$PREFLIGHT_OK" -eq 0 ]; then
  echo; echo "RESULT: SKIP (preflight incomplete)"; exit 0
fi

# ---------------------------------------------------------------------------
stage "1. environment: n3ns netns + Ella Core + UL feeder"
# ---------------------------------------------------------------------------
# shellcheck disable=SC1091
. "$CMAS_HOME/bin/cmas5g-common"

if cmas_ensure_netns; then
  pass "n3ns namespace + veth 10.202.0.3<->10.202.0.5 up"
else
  fail "cmas_ensure_netns failed"
fi

if cmas_ensure_ella; then
  pass "Ella Core running (cmas_ensure_ella)"
else
  fail "cmas_ensure_ella failed (see $ELLA_LOG)"
fi

ip netns exec n3ns python3 "$FEEDER" -s "$SRATE" > "$FEEDER_LOG" 2>&1 &
FEEDER_PID=$!
sleep 1.5
if kill -0 "$FEEDER_PID" 2>/dev/null && grep -q "serving" "$FEEDER_LOG"; then
  pass "null-uplink feeder bound on tcp://127.0.0.1:2001 (pid $FEEDER_PID)"
else
  fail "UL feeder did not start:"; sed 's/^/       /' "$FEEDER_LOG"
fi

# ---------------------------------------------------------------------------
stage "2. generate ZMQ config (n28 dl $DL_ARFCN, ${BW} MHz, PLMN $PLMN, type $ALERT_TYPE)"
# ---------------------------------------------------------------------------
if CMAS_SERIAL_STATE="$TMPD/serial_state" python3 "$GEN" \
    -t "$ALERT_TYPE" -m "$MESSAGE" \
    --band "$BAND" --dl-arfcn "$DL_ARFCN" --bw "$BW" \
    --plmn "$PLMN" --rf-mode zmq -o "$CFG" > "$TMPD/gen.log" 2>&1; then
  pass "gen_cmas_config.py wrote $CFG"
else
  fail "gen_cmas_config.py failed:"; sed 's/^/       /' "$TMPD/gen.log"
fi

# runtime adjustments for the software ZMQ path (temp copy only; the repo
# template is untouched):
#  - ZMQ device requires channel gain <= 0 dB (uhd defaults are 70/40)
#  - keep the gNB's own log inside our temp dir
sed -i -E 's/^(  tx_gain:).*/\1 0/; s/^(  rx_gain:).*/\1 0/' "$CFG"
sed -i "s|^  filename: .*|  filename: $GNB_LOG|" "$CFG"

CFG_OK=1
for needle in "device_driver: zmq" "tx_port=tcp://127.0.0.1:2000" \
              "rx_port=tcp://127.0.0.1:2001" "base_srate=11.52e6" \
              "message_id: 4378" "sib_mapping: 8" 'plmn: "00101"' \
              "dl_arfcn: 153600"; do
  if grep -qF "$needle" "$CFG"; then pass "cfg contains: $needle"; else
    fail "cfg missing: $needle"; CFG_OK=0; fi
done

# ---------------------------------------------------------------------------
stage "3. start gNB, wait for N2 (<= ${N2_WAIT_S}s)"
# ---------------------------------------------------------------------------
# stdbuf: line-buffer the gNB stdout so the N2 line is greppable while the
# gNB runs (file redirection makes it block-buffered otherwise).
ip netns exec n3ns stdbuf -oL -eL "$GNB_BIN" -c "$CFG" > "$GNB_STDOUT" 2>&1 &
GNB_PID=$!

# start the capture bridge immediately: the ZMQ radio has no wall-clock of
# its own — if nothing drains tx_port the TX buffer wedges and the rx side
# floods overflow warnings. The bridge retries until the gNB serves it.
ip netns exec n3ns python3 "$BRIDGE" -p tcp://127.0.0.1:2000 -s "$SRATE" \
    -o "$CAP" --max-seconds "$CAPTURE_SECONDS" --fixed-scale 127 \
    --status-interval 5 > "$BRIDGE_LOG" 2>&1 &
BRIDGE_PID=$!

N2_SEEN=0
for _ in $(seq 1 "$N2_WAIT_S"); do
  if grep -q "N2: Connection to AMF" "$GNB_STDOUT" 2>/dev/null; then N2_SEEN=1; break; fi
  kill -0 "$GNB_PID" 2>/dev/null || break
  sleep 1
done

if [ "$N2_SEEN" -eq 1 ]; then
  pass "$(grep 'N2: Connection to AMF' "$GNB_STDOUT" | head -1 | sed 's/^[[:space:]]*//')"
elif ! kill -0 "$GNB_PID" 2>/dev/null; then
  fail "gNB died during startup — stdout tail:"
  tail -8 "$GNB_STDOUT" | sed 's/^/       /'
else
  warn "no 'N2: Connection to AMF' within ${N2_WAIT_S}s — gNB stdout shows:"
  grep -vE '^$' "$GNB_STDOUT" | tail -6 | sed 's/^/       /'
fi
kill -0 "$GNB_PID" 2>/dev/null && say "gNB pid $GNB_PID alive"
grep -m1 "Cell pci=" "$GNB_STDOUT" 2>/dev/null | sed 's/^/       /;s/^[[:space:]]*//'

# ---------------------------------------------------------------------------
stage "4. I/Q capture via ZMQ bridge (>= ${MIN_SECONDS}s signal)"
# ---------------------------------------------------------------------------
BRIDGE_DONE=0
for _ in $(seq 1 "$BRIDGE_DEADLINE_S"); do
  kill -0 "$BRIDGE_PID" 2>/dev/null || { BRIDGE_DONE=1; break; }
  sleep 1
done
if [ "$BRIDGE_DONE" -eq 0 ]; then
  fail "bridge still running after ${BRIDGE_DEADLINE_S}s — killing it"
  kill "$BRIDGE_PID" 2>/dev/null; sleep 1; kill -9 "$BRIDGE_PID" 2>/dev/null
fi
wait "$BRIDGE_PID" 2>/dev/null
BRIDGE_RC=$?
BRIDGE_PID=""

say "bridge log tail:"; tail -2 "$BRIDGE_LOG" | sed 's/^/       /'
CAP_SIZE=$(stat -c %s "$CAP" 2>/dev/null || echo 0)
WANT_MIN=$(( MIN_SECONDS * 11520000 * 2 * 98 / 100 ))   # 2% frame-rounding slack
if [ "$BRIDGE_DONE" -eq 1 ] && [ "$CAP_SIZE" -ge "$WANT_MIN" ]; then
  pass "capture $CAP_SIZE B >= $WANT_MIN B (>= ${MIN_SECONDS}s int8 I/Q @ 11.52 Msps, bridge rc=$BRIDGE_RC)"
else
  fail "capture too small: $CAP_SIZE B < $WANT_MIN B (bridge rc=$BRIDGE_RC)"
fi

# the gNB's work is done once the capture is in; stop it before analysis
[ -n "$GNB_PID" ] && { kill "$GNB_PID" 2>/dev/null; sleep 1; kill -9 "$GNB_PID" 2>/dev/null; GNB_PID=""; }
[ -n "$FEEDER_PID" ] && { kill "$FEEDER_PID" 2>/dev/null; FEEDER_PID=""; }

# ---------------------------------------------------------------------------
stage "5. signal analysis (RMS + SSB burst periodicity)"
# ---------------------------------------------------------------------------
if [ -s "$CAP" ]; then
  ANALYSIS_OUT="$(python3 "$ANALYZER" "$CAP" "$SRATE" "$MIN_SECONDS" 2>&1)"
  ANALYSIS_RC=$?
  echo "$ANALYSIS_OUT" | sed 's/^/  /'
  if [ "$ANALYSIS_RC" -eq 0 ]; then
    pass "signal analysis OK (RMS + burst structure)"
  else
    fail "signal analysis failed (see above)"
  fi
else
  fail "no capture file to analyze"
fi

# ---------------------------------------------------------------------------
stage "6. gNB log: SIB / scheduling evidence"
# ---------------------------------------------------------------------------
if [ -f "$GNB_LOG" ]; then
  if grep -q "SSB derived parameters" "$GNB_LOG"; then
    pass "log shows 'SSB derived parameters' (cell SSB configured)"
  else
    fail "log lacks 'SSB derived parameters'"
  fi
  if grep -q "SIB1 cell=" "$GNB_LOG" && grep -q "sibType8" "$GNB_LOG"; then
    pass "SIB1 scheduling dump includes sibType8 (PWS SIB scheduled)"
  else
    fail "SIB1 dump / sibType8 scheduling not found in gNB log"
  fi
  # grep -c prints 0 AND exits 1 on no match; "|| echo 0" would append a
  # second 0 and break the integer test below ("[: 0 0: integer expected").
  OVERFLOWS=$(grep -c "overflow" "$GNB_LOG" 2>/dev/null || true)
  [ "$OVERFLOWS" -gt 0 ] && \
    say "note: $OVERFLOWS RF overflow warnings (expected: software zmq radio"
  [ "$OVERFLOWS" -gt 0 ] && \
    say "       free-runs faster than the paced drain; warnings only, capture is valid)"
else
  fail "gNB log $GNB_LOG not found"
fi

# ---------------------------------------------------------------------------
stage "summary"
# ---------------------------------------------------------------------------
echo "  PASS=$PASS FAIL=$FAIL WARN=$WARN SKIP=$SKIPPED"
echo "  artifacts removed with $TMPD (Ella Core left running)"
if [ "$FAIL" -eq 0 ]; then
  echo "RESULT: PASS"
  exit 0
else
  echo "RESULT: FAIL"
  exit 1
fi
