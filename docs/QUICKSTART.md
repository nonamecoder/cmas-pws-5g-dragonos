# Quickstart

DragonOS Resolute ships Ella Core and OCUDU as debs — no build step
(gNB at `/usr/bin/gnb`, Ella at `/usr/bin/ella-core` + `/etc/ella/core.yaml`,
on-demand systemd unit).  Source-build layouts (`/usr/local/bin/ocudu-gnb`,
`/usr/src/ella-core/ella-core`) are auto-detected too; override with the
`OCUDU_GNB` / `ELLA_DIR` env vars if your paths differ.

```bash
sudo ./install.sh            # links cmas5g-* into /usr/local/bin, self-tests the generator

# 1. safe test suite — no RF, no hardware needed (generator unit tests,
#    state-persist tests, software-only ZMQ end-to-end harness)
sudo cmas5g-test

# 2. broadcast the built-in neutral test alert ON AIR ("THIS IS A TEST",
#    RMT id 4378) — transmits; type YES at the Faraday-cage gate
sudo cmas5g-test-alert

# 3. verify it's on air
sudo cmas5g-verify

# 4. custom alert
sudo cmas5g-start -t amber -m "AMBER Alert: child abducted, blue sedan, plate XYZ123"

# 5. interactive menu
sudo cmas5g-menu

# 6. stop broadcasting
sudo cmas5g-stop

# re-apply the saved state after a stop (or pass cmas5g-start args for a fresh alert;
# after a reboot, with /tmp wiped, it falls back to cmas5g-start automatically)
sudo cmas5g-restart
```

## First run — no hardware, no RF

Everything except the live broadcast can be exercised with zero RF hardware:

- `sudo cmas5g-test` → `tests/run-tests.sh` — the whole safe suite in one go
  (`--unit` for just the fast half). It never starts `uhd` mode.
- `tests/test_gen_config.py` — generator unit tests (needs no root): bands,
  serials, GSM-7 validation, `--device-args`/env override, gain flags, zmq 0/0.
- `sudo bash tests/zmq_verify_5g.sh` — software-only end-to-end: it stands up
  the real Ella Core + OCUDU gNB over the **ZMQ** backend inside the `n3ns`
  netns, with the paced null-uplink feeder serving `rx_port` and the bridge
  capturing `tx_port` I/Q **to a file** (never to a radio), then checks RMS +
  SSB burst periodicity + gNB log evidence. Nothing is transmitted; with no
  HackRF attached the cmas5g-start gate auto-passes zmq mode for the same
  reason (null sink).

## What success looks like

- `cmas5g-verify` shows: gNB running, N2 connected, the alert's message id/serial,
  and (with adb) the phone camped on the configured PLMN.
- A phone camped on the cell (idle is enough) pops the alert within one SIB
  period (si_period 16 radio frames = 160 ms) to a few seconds of the gNB
  starting or of the serial number changing.
- The alert re-appears on every new serial number; same serial = phone shows it
  once and ignores repeats (that's why the tool auto-increments).

## Alert types

`presidential, extreme, severe, amber, test, exercise, publicsafety` (CMAS/SIB8)
and `etws-quake, etws-tsunami, etws-quaketsunami, etws-test` (ETWS/SIB6+7).

## Bands, PLMN and RF backend

The tool now supports n3, n28, n41, n77 and n78.  Use the menu or CLI:

```bash
# USRP B210, n78 20 MHz, PLMN 99970
sudo cmas5g-start -b n78 -w 20 -p 99970 -t test -m "n78 test"

# USRP B210, n3 20 MHz, PLMN 00101
sudo cmas5g-start -b n3 -w 20 -p 00101 -t test -m "n3 test"

# HackRF One via ZeroMQ, n28 10 MHz (max HackRF BW)
sudo cmas5g-start -b n28 -w 10 --rf-mode zmq -t test -m "HackRF test"
```

`-p/--plmn` accepts a 5-digit string (`00101`, `99970`, `40420`, ...).
`--rf-mode uhd` (default) talks to a USRP directly; `--rf-mode zmq` publishes
baseband to `tcp://127.0.0.1:2000` and auto-launches `hackrf_tx_5g.sh` for a
HackRF One.  ZMQ mode is limited to **5 MHz or 10 MHz** channel bandwidth because
of the HackRF ~20 Msps sample-rate ceiling.

The ZMQ→HackRF bridge (`hackrf/zmq_to_hackrf_pipe.py`) is vendored in this repo —
no 4G checkout needed — and can also record baseband for offline replay with no
RF on air:
`python3 hackrf/zmq_to_hackrf_pipe.py --port tcp://127.0.0.1:2000 -o cmas_30sec.bin --max-seconds 30`

## Knobs

- Message text must be GSM-7 charset (the generator validates and tells you
  exactly which characters are illegal). Max ~1100 chars; keep it short.
- `-s 0x1234` pins the serial number; default is auto-increment per alert type.
- `--clock external` uses a 10 MHz reference/GPSDO on the B210; the default
  (`auto`) omits the clock line so the B210 runs its internal TCXO. If your
  saved state says `external` from an OCXO setup, override once with
  `--clock internal` (it is saved as the new default).
- RF gate: `cmas5g-start` shows a red Faraday-cage banner and asks you to type
  `YES` before the gNB starts (uhd always; zmq too when a HackRF is attached —
  it also transmits). Bypass for scripts with `-y/--yes` or
  `CMAS_ASSUME_CAGE=1`; zmq with no HackRF attached (null sink, nothing
  radiates) auto-passes with a note.
- `--device-args "type=ant"` replaces the whole UHD `device_args` string — e.g.
  for an ANTSDR instead of a B210 (`--device-args "type=ant"`; add
  `,clock_source=external` to the string yourself if you need it — the override
  replaces everything). Env form: `CMAS_UHD_DEVICE_ARGS` (the flag wins). Must
  contain `type=`; ignored in zmq mode. Persisted in state, so bare restarts
  keep it.
- `--tx-gain/--rx-gain` set the uhd channel gains; shipped defaults are now
  **70/40** (persisted in state). Raise to **80/50** for B210 bench use. zmq
  mode is always 0/0 (the zmq radio rejects gain > 0 dB).
- Env overrides (all optional — install paths are auto-detected otherwise):
  `CMAS_ACTIVE_CFG`, `CMAS_GNB_LOG`, `CMAS_SERIAL_STATE`, `OCUDU_GNB`, `ELLA_DIR`,
  `CMAS_ASSUME_CAGE`, `CMAS_UHD_DEVICE_ARGS`, `CMAS5G_STATE_DIR`.
- Config template: `config/gnb_cmas.yml.template` — edit RF defaults there;
  the alert fields and per-band values are substituted by the generator.

## If nothing pops on the phone

1. `cmas5g-verify` — is the gNB even up with the generated config?
2. In the generated config (`/tmp/cmas_gnb_active.yml`), confirm the `sib:`
   section has `si_sched_info` with `sib_mapping: 8` (CMAS) or `6`+`7` (ETWS)
   AND a matching `cmas:`/`etws:` block. Mapping without content (or vice
   versa) = silent cell.
3. Check the gNB log (`/tmp/gnb_cmas_5g.log`) for config parse errors —
   OCUDU validates the GSM-7 charset and DCS at startup.
4. Reboot the phone or toggle airplane mode so it re-reads SIB1 promptly.

## Interactive menu (recommended)

```bash
sudo cmas5g-menu
```

Same layout as the 4G tool: live status (Ella/gNB/N2, cell frequency, alert type,
serial counter, message) plus:

1. Start/Restart broadcast — applies the current state (via the RF gate: type YES)
2. Stop broadcast
3. Change alert message (GSM-7 validated)
4. Change alert type (all CMAS + ETWS types)
5. Serial numbers (per-type update counters, reset)
6. Change band / frequency (n3/n28/n41/n77/n78 presets + custom dl_arfcn, validated)
7. Change PLMN (MCC-MNC)
8. Change RF backend (UHD / ZMQ-HackRF, with bandwidth safety checks)
9. View logs (gNB, gNB stdout, Ella, history)
10. Run generator tests
11. Verify status
12. Radio recovery (B2xx USB reset — only when a B2xx is attached; otherwise it
    prints "no B2xx attached, nothing to reset" and leaves the gNB alone)
0. Exit (services keep running)

State is persistent (`/var/lib/cmas-pws-5g/state`): whatever you set in the menu
is what `cmas5g-start` (no args) and every restart uses. CLI args still override
state for one-offs and get saved as the new default.
