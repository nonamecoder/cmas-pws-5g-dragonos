#!/usr/bin/env bash
# tests/test_state_persist.sh — validate-before-persist regression test.
#
# A bad flag used to be state_set() into /var/lib/cmas-pws-5g/state BEFORE
# validation, so one '--rf-mode bogus' poisoned the state and wedged every
# later run.  cmas5g-start now validates everything first and persists only
# after the config generator succeeds.  Everything runs against a throwaway
# CMAS5G_STATE_DIR — the real state is never touched, and every case fails
# before any gNB start (no RF, no services).
#
# Needs root (cmas5g-start requires it); SKIP cleanly otherwise.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

if [ "$(id -u)" -ne 0 ]; then
  echo "SKIP state-persist test (needs root — run: sudo bash tests/run-tests.sh)"
  exit 0
fi

TMPD="$(mktemp -d /tmp/cmas5g_persist_test.XXXXXX)"
trap 'rm -rf "$TMPD"' EXIT
export CMAS5G_STATE_DIR="$TMPD/state"
export CMAS_SERIAL_STATE="$TMPD/serial_state"
export CMAS_ACTIVE_CFG="$TMPD/active.yml"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $*"; }

state_val() { grep -E "^$1=" "$CMAS5G_STATE_DIR/state" 2>/dev/null | head -1 | cut -d= -f2-; }

# --- 1. bad --rf-mode: must fail and leave the (default) state untouched ----
if "$ROOT/bin/cmas5g-start" --rf-mode bogus -t amber -m "poison attempt" >/dev/null 2>&1; then
  bad "bad --rf-mode: cmas5g-start succeeded (must fail)"
else
  ok "bad --rf-mode: cmas5g-start fails"
fi
if [ "$(state_val RF_MODE)" = "uhd" ] && [ "$(state_val TYPE)" = "test" ]; then
  ok "state untouched after bad --rf-mode (RF_MODE=uhd, TYPE=test)"
else
  bad "state poisoned: RF_MODE=$(state_val RF_MODE) TYPE=$(state_val TYPE)"
fi

# --- 2. generator-level failure (non-GSM-7 char): untouched + message -------
out=$("$ROOT/bin/cmas5g-start" -t amber -m $'bad emoji \U0001F600' 2>&1 >/dev/null) && rc=0 || rc=$?
if [ "$rc" -ne 0 ]; then
  ok "generator failure: cmas5g-start fails"
else
  bad "generator failure: cmas5g-start succeeded (must fail)"
fi
if echo "$out" | grep -q "saved state left untouched"; then
  ok "prints 'saved state left untouched' on generator failure"
else
  bad "missing 'saved state left untouched' message: $out"
fi
if [ "$(state_val TYPE)" = "test" ]; then
  ok "state untouched after generator failure (TYPE still test, not amber)"
else
  bad "state poisoned by failed run: TYPE=$(state_val TYPE)"
fi

# --- 3. invalid --device-args: must fail before persist ----------------------
if "$ROOT/bin/cmas5g-start" --device-args "serial=0123" -t test -m "x" >/dev/null 2>&1; then
  bad "invalid --device-args: cmas5g-start succeeded (must fail)"
else
  ok "invalid --device-args (no type=): cmas5g-start fails"
fi
if [ -z "$(state_val DEVICE_ARGS)" ]; then
  ok "state untouched after bad --device-args (DEVICE_ARGS still empty)"
else
  bad "state poisoned: DEVICE_ARGS=$(state_val DEVICE_ARGS)"
fi

# --- 4. valid args: generator succeeds -> state persists; RF gate then ------
#      refuses on a non-TTY (uhd always radiates) so nothing transmits. -------
out=$("$ROOT/bin/cmas5g-start" -t test -m "gate check" </dev/null 2>&1) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q "refusing to transmit"; then
  ok "non-TTY uhd start refused by the RF gate"
else
  bad "non-TTY uhd start not gated (rc=$rc): $out"
fi
if [ "$(state_val MESSAGE)" = "gate check" ]; then
  ok "state persisted after a successful generate (validate-before-persist order)"
else
  bad "state not persisted after successful generate: MESSAGE=$(state_val MESSAGE)"
fi
[ -s "$CMAS_ACTIVE_CFG" ] && ok "config generated into CMAS_ACTIVE_CFG override" \
                          || bad "no config at $CMAS_ACTIVE_CFG"

# --- 5. gate unit checks (sourced helpers only, no side effects) -------------
if ( . "$ROOT/bin/cmas5g-common"; ! cmas_hackrf_present ); then
  if ( . "$ROOT/bin/cmas5g-common"; cmas_confirm_rf zmq 0 </dev/null >/dev/null 2>&1 ); then
    ok "zmq + no HackRF attached auto-passes the gate (nothing radiates)"
  else
    bad "zmq + no HackRF should auto-pass the gate"
  fi
else
  echo "SKIP zmq auto-pass check (a HackRF is attached on this machine)"
fi
if ( . "$ROOT/bin/cmas5g-common"; cmas_confirm_rf uhd 1 </dev/null >/dev/null 2>&1 ); then
  ok "--yes bypasses the gate"
else
  bad "--yes bypass failed"
fi
if ( . "$ROOT/bin/cmas5g-common"; CMAS_ASSUME_CAGE=1 cmas_confirm_rf uhd 0 </dev/null >/dev/null 2>&1 ); then
  ok "CMAS_ASSUME_CAGE=1 bypasses the gate"
else
  bad "CMAS_ASSUME_CAGE=1 bypass failed"
fi
if ( . "$ROOT/bin/cmas5g-common"; cmas_confirm_rf uhd 0 </dev/null >/dev/null 2>&1 ); then
  bad "uhd gate passed on a non-TTY without any bypass"
else
  ok "uhd gate refuses a non-TTY without bypass"
fi

echo "state-persist: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
