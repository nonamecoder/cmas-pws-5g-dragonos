# cmas-pws-5g-dragonos

CMAS / ETWS emergency-alert broadcast for **5G NR SA** using an **OCUDU gNB** and a USRP B210
(or a HackRF One via the ZeroMQ RF backend).
Sister project of `cmas-pws-4g-dragonos` (LTE/SIB12) — same goal, 5G stack.

> **LEGAL WARNING:** this transmits real RF on licensed spectrum. Run ONLY inside a
> Faraday cage or on frequencies you are licensed for. PWS messages are unauthenticated —
> any phone that camps on the cell will display them, and Presidential-level alerts
> (message id 4370) cannot be disabled by the user. See `docs/SAFETY_AND_LEGAL.md`.

## How it works (standards background, see docs/SPECS.md)

On 5G NR the 3GPP Public Warning System is carried by:

- **SIB6** — ETWS primary notification (TS 38.331 §6.3.2)
- **SIB7** — ETWS secondary notification (segmented warning text)
- **SIB8** — CMAS notification (segmented warning text)

OCUDU (like srsLTE before it) can build and schedule these SIBs **directly from its
config file** — no CBCF/NGAP Write-Replace-Warning core support is required. This tool
generates a gNB config containing your alert (`etws:` / `cmas:` blocks plus the
`si_sched_info` entries that schedule SIB6/7/8), manages the gNB lifecycle, and keeps
the 3GPP serial number incrementing between alerts so phones treat each one as new.

OCUDU packs the plain-text message into GSM-7/UCS-2 CB data and segments it into SIBs
itself (`lib/du/.../cbs/cbs_encoder_impl.cpp`); you only supply plain ASCII text.

## Layout

```
bin/        cmas5g-start, cmas5g-stop, cmas5g-restart, cmas5g-test (safe suite),
            cmas5g-test-alert (live RMT alert), cmas5g-verify, cmas5g-menu,
            cmas5g-generate-bin, cmas5g-transmit-bin (HackRF .bin workflow)
config/     gnb_cmas.yml.template      (generic gNB config + alert placeholders)
hackrf/     hackrf_tx_5g.sh, zmq_to_hackrf_pipe.py  (HackRF ZeroMQ bridge, vendored — self-contained)
            zmq_ul_feeder.py             (paced null-uplink feeder for the zmq rx_port)
scripts/    gen_cmas_config.py         (template -> runnable config; serial-number state)
docs/       QUICKSTART.md, SPECS.md, SAFETY_AND_LEGAL.md
tests/      run-tests.sh, test_gen_config.py, test_state_persist.sh, zmq_verify_5g.sh
install.sh
```

## Supported bands and RF backends

| Band | Mode | Bandwidths | Default ARFCN | RF backends |
|------|------|------------|---------------|-------------|
| n3   | FDD 1800 MHz | 20 MHz          | 370000 | UHD      |
| n28  | FDD 700 MHz  | 5 / 10 / 20 MHz | 153600 | UHD, ZMQ |
| n41  | TDD 2.5 GHz  | 10 / 20 MHz     | 518600 | UHD, ZMQ |
| n77  | TDD C-band 3.7 GHz | 10 / 20 MHz | 646666 | UHD, ZMQ |
| n78  | TDD 3.5 GHz  | 20 MHz          | 632628 | UHD      |

**UHD backend** drives a USRP B210 directly.
**ZMQ backend** publishes baseband I/Q to `tcp://127.0.0.1:2000`; `hackrf/hackrf_tx_5g.sh`
bridges it to a HackRF One (it reads the actual `tx_port` from the active generated
config, `/tmp/cmas_gnb_active.yml`, falling back to port 2000). The bridge runs inside
the `n3ns` netns (the gNB binds the namespace loopback); with no HackRF attached it
drains to `/dev/null` so the cell stays up for bench captures (`ALLOW_NULL_SINK=0`
restores the hard-fail). `cmas5g-start` also launches `hackrf/zmq_ul_feeder.py`, a
real-time-paced null-uplink server for the gNB's zmq `rx_port` — without it the lower
PHY stalls, and an unpaced feeder floods RF overflow warnings. Because the HackRF max
sample rate is ~20 Msps, the ZMQ path is limited to **5 MHz or 10 MHz channel
bandwidth** regardless of band.

The bridge (`hackrf/zmq_to_hackrf_pipe.py`) is **vendored in this repo** — no
dependency on the 4G checkout. Its output can also be recorded to a `.bin` file and
replayed later with `hackrf_transfer` (no RF while recording):

```bash
python3 hackrf/zmq_to_hackrf_pipe.py --port tcp://127.0.0.1:2000 \
    -o cmas_30sec.bin --max-seconds 30
hackrf_transfer -t cmas_30sec.bin -f 768000000 -s 11520000 -x 47 -a 1
```

## Validated setup & known issues

**Confirmed working (live on-air):**
- USRP B210 on **USB 3.0** (USB 2.0 causes real-time underflows/overflows)
- n28 FDD 700 MHz, 10 MHz bandwidth, 15 kHz SCS
- Pixel 7 with `enable_5g=1` and `preferred_network_mode=33`
- PLMN `00101`
- Test and Presidential CMAS alerts

**Current limitations:**
- n3 and n78 are restricted to 20 MHz channels with the current default CORESET/SearchSpace settings; n28 is the flexible band for both UHD and HackRF/ZMQ work.
- The HackRF/ZMQ path is limited to 5 MHz or 10 MHz bandwidth by the HackRF One sample-rate ceiling.

## Command reference

`install.sh` links these wrappers into `/usr/local/bin`:

| Command | Purpose |
|---------|---------|
| `cmas5g-start`  | generate the alert config and (re)start the gNB broadcasting it (RF-gated) |
| `cmas5g-stop`   | stop the gNB and the HackRF bridge (Ella Core keeps running) |
| `cmas5g-restart`| restart the gNB with the last generated config (or pass `cmas5g-start` args for a fresh one; falls back to `cmas5g-start` state replay when no config exists, e.g. after reboot) |
| `cmas5g-test`   | run the **safe test suite** (no RF, no hardware — see below); mirrors `cmas4g-test` |
| `cmas5g-test-alert` | broadcast the built-in RMT test alert (id 4378) **on air** — transmits, RF-gated |
| `cmas5g-verify` | check gNB process, N2/AMF link, alert config in use, SIB packing, (adb) phone; stale log data is labelled `(stale, from last run)` |
| `cmas5g-menu`   | interactive control menu |
| `cmas5g-generate-bin` | capture 30 s of ZMQ baseband to a HackRF-playable `.bin` file (RF-gated; no RF while recording) |
| `cmas5g-transmit-bin` | transmit a pre-generated `.bin` file on a HackRF One in a loop (RF-gated) |

> Renamed: the old `cmas5g-test` broadcast a **live** alert. That trap is gone —
> `cmas5g-test` is now the no-RF test suite and the live broadcast lives at
> `cmas5g-test-alert`.

`cmas5g-start` flags (anything omitted falls back to the saved state in
`/var/lib/cmas-pws-5g/state`):

| Flag | Meaning |
|------|---------|
| `-t, --type`       | alert type: `presidential extreme severe amber test exercise publicsafety etws-quake etws-tsunami etws-quaketsunami etws-test` |
| `-m, --message`    | alert text (GSM-7 charset, validated by the generator) |
| `-s, --serial`     | `auto` (default, managed auto-increment) or explicit serial (int/hex, e.g. `0x1234`) |
| `-b, --band`       | `n3 n28 n41 n77 n78` |
| `-a, --arfcn`      | downlink NR-ARFCN (band default if omitted) |
| `-w, --bw`         | channel bandwidth in MHz (5/10/20; ZMQ mode: 5 or 10) |
| `--scs`            | subcarrier spacing in kHz (band default if omitted) |
| `--srate`          | sample rate in Msps (band/BW default if omitted) |
| `-p, --plmn`       | 5-digit PLMN (`00101`, `99970`, `40420`, ...) |
| `--rf-mode`        | `uhd` (USRP B210, default) or `zmq` (HackRF bridge) |
| `--clock`          | UHD clock source: `internal` (default), `external`, `gpsdo` |
| `--device-args`    | uhd only: replace the whole `device_args` string (must contain `type=`); env `CMAS_UHD_DEVICE_ARGS` (flag wins). ANTSDR example: `--device-args "type=ant"` |
| `--tx-gain`        | TX gain dB (uhd default **70**; raise to 80 for B210 bench use; zmq always 0) |
| `--rx-gain`        | RX gain dB (uhd default **40**; raise to 50 for B210 bench use; zmq always 0) |
| `-y, --yes`        | bypass the interactive RF confirmation gate (same as `CMAS_ASSUME_CAGE=1`) |
| `-h, --help`       | short usage (every `cmas5g-*` command supports it) |

## RF confirmation gate

`cmas5g-start` transmits. Before any gNB start it prints a red Faraday-cage
banner and, on a TTY, requires you to type `YES`:

- **uhd** (USRP) always radiates → always gated.
- **zmq** drives a HackRF, which also transmits → gated too. Exception: zmq
  with **no HackRF attached** radiates nothing (null-sink drain), so the gate
  auto-passes with a note — this keeps the software harness usable unattended.
- Non-interactive bypass: `-y/--yes` or `CMAS_ASSUME_CAGE=1`. Without a TTY and
  without a bypass the start is refused.
- The menu's Start path goes through the same gate. All settings are validated
  and the config generated (and saved) before the gate, so a declined gate
  leaves nothing on air.

Low-level generator (normally driven by `cmas5g-start`, handy for offline
config checks): `python3 scripts/gen_cmas_config.py -t test -m "msg" -o out.yml`
(same flags, see `--help`).

Legacy note: `5g-start-b210`, `5g-start-zmq` and `5g-stop` in `/usr/local/bin`
are superseded one-off scripts from the initial manual 5G bring-up — use the
`cmas5g-*` commands instead.

## First run — no hardware, no RF

You can shake out the whole install without any SDR and without radiating
anything:

```bash
sudo ./install.sh
sudo cmas5g-test          # == tests/run-tests.sh: generator unit tests,
                          #    validate-before-persist state tests, and the
                          #    software-only ZMQ end-to-end harness
```

`tests/run-tests.sh` (`bash tests/run-tests.sh --unit` for the fast half) runs:

1. **unit** — `tests/test_gen_config.py`: generator, band catalogue, serial
   numbers, `--device-args`/gain flags, ZMQ loopback capture (no root needed).
2. **state** — `tests/test_state_persist.sh`: bad flags leave the saved state
   untouched; the RF gate refuses non-TTY starts (root only, throwaway state).
3. **e2e** — `tests/zmq_verify_5g.sh`: full software-only pipeline — netns +
   Ella Core + real OCUDU gNB in `--rf-mode zmq` with the paced null-uplink
   feeder and the bridge capturing I/Q to a file (never to a radio), then SSB
   burst analysis. Needs root; SKIPs cleanly when binaries are missing.

None of it transmits: the ZMQ path drains to a null sink when no HackRF is
attached, and the e2e bridge writes to a capture file.

## Quick start

On DragonOS Resolute the Ella Core + OCUDU debs are already installed, so there is
nothing to build — just link the tool in and go (on source-build machines, have
OCUDU and Ella Core built first; see Requirements):

```bash
sudo ./install.sh
sudo cmas5g-test                      # safe test suite first (no RF)
sudo cmas5g-test-alert                # broadcast the neutral RMT alert (id 4378) — TRANSMITS;
                                      #   type YES at the Faraday-cage gate
sudo cmas5g-verify                    # check gNB is up and SIB8 is being packed
# custom alert:
sudo cmas5g-start -t amber -m "AMBER Alert: child abducted, blue sedan, plate XYZ123"
sudo cmas5g-stop
```

Switch bands/PLMN from the menu or CLI:

```bash
sudo cmas5g-start -b n78 -w 20 -p 99970 -t test -m "n78 test"
sudo cmas5g-start -b n28 -w 10 --rf-mode zmq -t test -m "HackRF n28 test"
```

Full details in `docs/QUICKSTART.md`.

## Requirements

- **DragonOS Resolute:** Ella Core and OCUDU come from debs — nothing to build.
  (`ocudu` deb → gNB at `/usr/bin/gnb`; `ella-core` deb → `/usr/bin/ella-core`
  with config `/etc/ella/core.yaml` and an on-demand systemd unit.)
- **Source-build layout** (older DragonOS / Ubuntu 24.04) is equally supported:
  gNB at `/usr/local/bin/ocudu-gnb`, Ella Core at `/usr/src/ella-core/ella-core`.
  The `cmas5g-*` wrappers auto-detect both layouts; override with the
  `OCUDU_GNB` / `ELLA_DIR` env vars.
- A USRP B210 (UHD backend) or a HackRF One (ZMQ backend).
- HackRF path only: `hackrf_transfer` + `hackrf_info`, and python3 `numpy` +
  `pyzmq` (`sudo apt install hackrf python3-numpy python3-zmq`). These are not
  needed for the USRP path — the config generator itself is standard-library
  only.
- Python 3.

## Interactive menu

`sudo cmas5g-menu` — same control-menu style as the 4G tool: live status, start/stop,
change message/type, serial-number management, change band/frequency, change PLMN,
switch RF backend (UHD/ZMQ), log viewer, tests, verify, and radio recovery. All state
persists in `/var/lib/cmas-pws-5g/` (current alert, band, PLMN, RF mode, device args,
gains, serials, history).

Radio recovery (menu option 12) re-enumerates a degraded B2xx USB link. It now checks
for an actual B2xx (idVendor `2500` + idProduct `0020`/`0021`/`0022`) **before**
touching anything: with no B2xx attached it prints "no B2xx attached, nothing to
reset" and leaves the gNB running (previously it bounced the gNB and probed every
Ettus `2500` device).

## Authors

- **Ayyappan Rajesh** — [linkedin.com/in/ayyappan-rajesh](https://www.linkedin.com/in/ayyappan-rajesh/)
- **Cemaxecuter** — [cemaxecuter.com](https://cemaxecuter.com/)
