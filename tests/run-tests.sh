#!/usr/bin/env bash
# tests/run-tests.sh — test runner for cmas-pws-5g-dragonos.
#
# Suites:
#   1. unit   : tests/test_gen_config.py — generator, band catalogue, serial
#               state, YAML quoting, HackRF bridge loopback (no root, no HW)
#   1b. state : tests/test_state_persist.sh — validate-before-persist + RF
#               gate checks against a throwaway CMAS5G_STATE_DIR (needs root;
#               SKIPs cleanly without it; no gNB, no RF)
#   2. e2e    : tests/zmq_verify_5g.sh — software-only end-to-end over the
#               ZMQ RF path: netns + Ella Core + OCUDU gNB + I/Q capture +
#               SSB burst analysis + gNB log checks (needs root; SKIPs
#               cleanly when root/binaries/python deps are unavailable)
#
# Usage:
#   bash tests/run-tests.sh          # unit tests + e2e (e2e will SKIP w/o root)
#   sudo bash tests/run-tests.sh     # everything, full PASS
#   bash tests/run-tests.sh --unit   # generator/bridge/state tests only
#   sudo bash tests/run-tests.sh --e2e   # ZMQ end-to-end harness only
#
# Exit status: non-zero if any suite that ran (not SKIPped) FAILed.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MODE="all"
case "${1:-}" in
  ""|--all)  MODE="all" ;;
  --unit)    MODE="unit" ;;
  --e2e)     MODE="e2e" ;;
  -h|--help) sed -n '2,22p' "$HERE/$(basename "$0")" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
esac

RC=0
UNIT_RC="(not run)"
PERSIST_RC="(not run)"
E2E_RC="(not run)"

echo "================================================================"
echo "  cmas-pws-5g-dragonos — test runner ($(date '+%F %T'))"
echo "  mode: $MODE   root: $([ "$(id -u)" -eq 0 ] && echo yes || echo no)"
echo "================================================================"

if [ "$MODE" = "all" ] || [ "$MODE" = "unit" ]; then
  echo
  echo "---- suite 1: generator / bridge unit tests (test_gen_config.py) ----"
  if python3 "$HERE/test_gen_config.py"; then
    UNIT_RC="PASS"
  else
    UNIT_RC="FAIL"; RC=1
  fi
  echo
  echo "---- suite 1b: validate-before-persist / RF gate (test_state_persist.sh) ----"
  if bash "$HERE/test_state_persist.sh"; then
    PERSIST_RC="PASS"
  else
    PERSIST_RC="FAIL"; RC=1
  fi
fi

if [ "$MODE" = "all" ] || [ "$MODE" = "e2e" ]; then
  echo
  echo "---- suite 2: software-only ZMQ end-to-end (zmq_verify_5g.sh) ----"
  if [ "$(id -u)" -ne 0 ]; then
    echo "(not root — harness will SKIP; re-run with sudo for a real PASS)"
  fi
  bash "$HERE/zmq_verify_5g.sh"
  e2e=$?
  if [ "$e2e" -eq 0 ]; then
    E2E_RC="PASS/SKIP"
  else
    E2E_RC="FAIL"; RC=1
  fi
fi

echo
echo "================================================================"
echo "  unit: $UNIT_RC    state: $PERSIST_RC    e2e: $E2E_RC"
if [ "$RC" -eq 0 ]; then
  echo "  OVERALL: PASS"
else
  echo "  OVERALL: FAIL"
fi
echo "================================================================"
exit "$RC"
