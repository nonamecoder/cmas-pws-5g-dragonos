#!/usr/bin/env python3
"""
gen_cmas_config.py — generate a runnable OCUDU gNB config with a PWS alert.

Substitutes placeholders in config/gnb_cmas.yml.template, validates the message
against the GSM-7 default alphabet, and manages the PWS serial number so every
new alert looks new to handsets.

Usage:
  gen_cmas_config.py --type TYPE --message "text" \
      --band BAND --dl-arfcn N --bw MHz --scs kHz --srate Msps \
      --plmn "00101" --rf-mode uhd|zmq [--clock internal|external|gpsdo] \
      [--device-args "type=..."] [--tx-gain dB] [--rx-gain dB] \
      [--serial auto|0xXXXX] [--out PATH]

Types:
  presidential | extreme | severe | amber | test | exercise | publicsafety
  etws-quake | etws-tsunami | etws-quaketsunami | etws-test
"""

import argparse
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TEMPLATE = os.path.join(HERE, "..", "config", "gnb_cmas.yml.template")
DEFAULT_OUT = "/tmp/cmas_gnb_active.yml"
SERIAL_STATE_FILE = os.environ.get("CMAS_SERIAL_STATE", "/var/lib/cmas-pws-5g/serial_state")

# TS 23.041 §9.4.1.2.2 message identifiers.
# Serial-number layout: the low 10 bits are a per-type update number
# (0..1023, wraps 1023 -> 0), so each alert type owns a 0x400-wide block of
# serials.  Bases keep the type order and first base of the original table:
#   base[i] = 0x0C00 + i * 0x400
ALERT_TYPES = {
    "presidential":       ("cmas", 4370, 0x0C00),
    "extreme":            ("cmas", 4371, 0x1000),
    "severe":             ("cmas", 4373, 0x1400),
    "amber":              ("cmas", 4377, 0x1800),
    "test":               ("cmas", 4378, 0x1C00),
    "exercise":           ("cmas", 4379, 0x2000),
    "publicsafety":       ("cmas", 4383, 0x2400),
    "etws-quake":         ("etws", 4352, 0x2800),
    "etws-tsunami":       ("etws", 4353, 0x2C00),
    "etws-quaketsunami":  ("etws", 4354, 0x3000),
    "etws-test":          ("etws", 4355, 0x3400),
}

ETWS_WARNING_TYPE = 0x0980
DCS_GSM7_ENGLISH = 0x01

GSM7_BASIC = set("@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞ\x1bÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡"
                "ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà")
GSM7_EXT = set("^{}\\[~]|€")
GSM7_ALLOWED = GSM7_BASIC | GSM7_EXT
MAX_MESSAGE_CHARS = 1100

# HackRF One tops out at ~20 Msps, so the ZMQ/HackRF RF backend is limited to
# 5 MHz (7.68 Msps) and 10 MHz (11.52 Msps) channels (see README, hackrf_tx_5g.sh).
HACKRF_MAX_SRATE_MSPS = 20.0

# Band catalogue.  ARFCN ranges from 3GPP TS 38.101-1.
BANDS = {
    "n3": {
        "name": "n3 (FDD 1800 MHz)",
        "type": "FDD",
        "arfcn_min": 361000,
        "arfcn_max": 376000,
        "arfcn_step": 1,
        "default_arfcn": 370000,
        "scs_options": [15],
        "bw_options": [20],
        "srate_map": {20: 30.72},
        "cell_extras": """  pdcch:
    dedicated:
      ss2_type: ue_dedicated
      dci_format_0_1_and_1_1: true
    common:
      ss0_index: 0
      coreset0_index: 6
  prach:
    prach_config_index: 1
  pdsch:
    mcs_table: qam64
  pusch:
    mcs_table: qam64
""",
    },
    "n28": {
        "name": "n28 (FDD 700 MHz)",
        "type": "FDD",
        "arfcn_min": 151600,
        "arfcn_max": 160600,
        "arfcn_step": 20,
        "default_arfcn": 153600,
        "scs_options": [15],
        "bw_options": [5, 10, 20],
        "srate_map": {5: 7.68, 10: 11.52, 20: 23.04},
        "cell_extras": """  ssb:
    ssb_block_power_dbm: -10
  pdcch:
    dedicated:
      ss2_type: ue_dedicated
      dci_format_0_1_and_1_1: true
    common:
      ss0_index: 0
      coreset0_index: 6
  prach:
    prach_config_index: 1
  pdsch:
    mcs_table: qam64
  pusch:
    mcs_table: qam64
    p0_nominal_with_grant: -60
  pucch:
    p0_nominal: -60
""",
    },
    "n41": {
        "name": "n41 (TDD 2.5 GHz)",
        "type": "TDD",
        "arfcn_min": 499200,
        "arfcn_max": 537999,
        "arfcn_step": 1,
        "default_arfcn": 518600,
        "scs_options": [30],
        "bw_options": [10, 20],
        "srate_map": {10: 11.52, 20: 23.04},
        "cell_extras": """  pdcch:
    dedicated:
      ss2_type: ue_dedicated
      dci_format_0_1_and_1_1: true
    common:
      ss0_index: 0
      coreset0_index: 6
  prach:
    prach_config_index: 1
  pdsch:
    mcs_table: qam64
  pusch:
    mcs_table: qam64
""",
    },
    "n77": {
        "name": "n77 (TDD C-band 3.7 GHz)",
        "type": "TDD",
        "arfcn_min": 620000,
        "arfcn_max": 680000,
        "arfcn_step": 1,
        "default_arfcn": 646666,
        "scs_options": [30],
        "bw_options": [10, 20],
        "srate_map": {10: 11.52, 20: 23.04},
        "cell_extras": """  pdcch:
    dedicated:
      ss2_type: ue_dedicated
      dci_format_0_1_and_1_1: true
    common:
      ss0_index: 0
      coreset0_index: 6
  prach:
    prach_config_index: 1
  pdsch:
    mcs_table: qam64
  pusch:
    mcs_table: qam64
""",
    },
    "n78": {
        "name": "n78 (TDD 3.5 GHz)",
        "type": "TDD",
        "arfcn_min": 620000,
        "arfcn_max": 653333,
        "arfcn_step": 1,
        "default_arfcn": 632628,
        "scs_options": [30],
        "bw_options": [20],
        "srate_map": {20: 23.04},
        "cell_extras": """  pdcch:
    dedicated:
      ss2_type: ue_dedicated
      dci_format_0_1_and_1_1: true
    common:
      ss0_index: 0
      coreset0_index: 6
  prach:
    prach_config_index: 1
  pdsch:
    mcs_table: qam64
  pusch:
    mcs_table: qam64
""",
    },
}


def arfcn_to_mhz(arfcn: int) -> float:
    """Convert NR-ARFCN to MHz per 3GPP TS 38.104."""
    if 0 <= arfcn <= 599999:
        return arfcn * 0.005
    if 600000 <= arfcn <= 2016666:
        return 3000.0 + (arfcn - 600000) * 0.015
    if 2016667 <= arfcn <= 3279165:
        return 24250.08 + (arfcn - 2016666) * 0.060
    raise ValueError(f"ARFCN {arfcn} out of known NR-ARFCN ranges")


def validate_arfcn(band: str, arfcn: int) -> None:
    b = BANDS[band]
    if arfcn < b["arfcn_min"] or arfcn > b["arfcn_max"]:
        raise ValueError(
            f"ARFCN {arfcn} outside {band} range [{b['arfcn_min']}-{b['arfcn_max']}]"
        )
    if (arfcn - b["arfcn_min"]) % b["arfcn_step"] != 0:
        raise ValueError(
            f"ARFCN {arfcn} not on {band} step ({b['arfcn_step']})"
        )


def device_args_for(rf_mode: str, srate: float, clock: str = None) -> str:
    if rf_mode == "zmq":
        return f"tx_port=tcp://127.0.0.1:2000,rx_port=tcp://127.0.0.1:2001,base_srate={srate}e6"
    # UHD mode; "internal" needs no clock_source override (device default)
    args = "type=b200,num_recv_frames=1024,num_send_frames=1024"
    if clock in ("external", "gpsdo"):
        args += f",clock_source={clock}"
    return args


def resolve_clock(rf_mode: str, clock: str) -> str:
    """Clock source for the 'clock:' config line; None = omit (device default)."""
    if rf_mode == "zmq":
        return None
    return clock


def clock_line_for(clock: str) -> str:
    return f"  clock: {clock}\n" if clock else ""


def validate_message(msg: str) -> list:
    bad = sorted({c for c in msg if c not in GSM7_ALLOWED})
    return bad


def parse_serial(requested: str) -> int:
    """Parse an explicit --serial value (decimal or 0x hex). Raises ValueError."""
    n = int(requested, 0)
    if not 0 <= n <= 0xFFFF:
        raise ValueError(f"serial 0x{n:x} out of range (0..0xffff)")
    return n


def next_serial(alert_name: str, base: int, requested) -> int:
    if requested is not None:
        return requested
    state = {}
    if os.path.exists(SERIAL_STATE_FILE):
        with open(SERIAL_STATE_FILE) as f:
            for line in f:
                if "=" in line:
                    k, v = line.strip().split("=", 1)
                    try:
                        state[k] = int(v)
                    except ValueError:
                        pass
    # 10-bit update number: state holds the raw counter (old 0-15 values from
    # the 4-bit scheme are still valid), so no state-file migration is needed.
    n = (state.get(alert_name, 0) + 1) & 0x3FF
    state[alert_name] = n
    os.makedirs(os.path.dirname(SERIAL_STATE_FILE), exist_ok=True)
    tmp = SERIAL_STATE_FILE + ".tmp"
    with open(tmp, "w") as f:
        for k, v in sorted(state.items()):
            f.write(f"{k}={v}\n")
    os.replace(tmp, SERIAL_STATE_FILE)
    return base + n


def yaml_escape_dq(s: str) -> str:
    """Escape a string for a YAML double-quoted scalar (quotes, backslashes,
    and the GSM-7 control chars LF/CR/ESC, which are invalid or folded raw)."""
    out = []
    for ch in s:
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ord(ch) < 0x20 or ord(ch) == 0x7F:
            out.append(f"\\x{ord(ch):02x}")
        else:
            out.append(ch)
    return "".join(out)


def build_block(kind: str, msg_id: int, serial: int, message: str) -> str:
    esc = yaml_escape_dq(message)
    if kind == "cmas":
        return (
            "    cmas:\n"
            f"      message_id: {msg_id}\n"
            f"      serial_num: {serial}\n"
            f"      data_coding_scheme: {DCS_GSM7_ENGLISH}\n"
            f"      warning_message: \"{esc}\"\n"
        )
    return (
        "    etws:\n"
        f"      message_id: {msg_id}\n"
        f"      serial_num: {serial}\n"
        f"      warning_type: {ETWS_WARNING_TYPE}\n"
        f"      data_coding_scheme: {DCS_GSM7_ENGLISH}\n"
        f"      warning_message: \"{esc}\"\n"
    )


def build_si_sched(kind: str) -> str:
    mappings = [8] if kind == "cmas" else [6, 7]
    return "".join(f"      - si_period: 16\n        sib_mapping: {m}\n" for m in mappings)


def parse_plmn(plmn: str) -> str:
    """Accept '00101', '001-01', '001 01'; return '00101'."""
    s = re.sub(r"[^0-9]", "", plmn)
    if len(s) != 5:
        raise ValueError(f"PLMN must be 5 digits (MCC+MNC), got '{plmn}'")
    return s


def main() -> int:
    p = argparse.ArgumentParser(description="Generate OCUDU gNB config with a PWS alert")
    p.add_argument("--type", "-t", required=True, choices=sorted(ALERT_TYPES),
                   help="alert type (message id preset)")
    p.add_argument("--message", "-m", required=True, help="alert text (GSM-7 charset)")
    p.add_argument("--band", default="n28", choices=sorted(BANDS),
                   help="NR band (default n28)")
    p.add_argument("--dl-arfcn", type=int, default=None,
                   help="downlink NR-ARFCN (band-specific default if omitted)")
    p.add_argument("--bw", type=int, default=10,
                   help="channel bandwidth in MHz")
    p.add_argument("--scs", type=int, default=None,
                   help="subcarrier spacing in kHz (band default if omitted)")
    p.add_argument("--srate", type=float, default=None,
                   help="sample rate in Msps (band/bw default if omitted)")
    p.add_argument("--plmn", default="00101", help="PLMN as 5-digit string")
    p.add_argument("--rf-mode", default="uhd", choices=["uhd", "zmq"],
                   help="RF backend: uhd (USRP) or zmq (HackRF bridge)")
    p.add_argument("--clock", default=None, choices=["internal", "external", "gpsdo"],
                   help="UHD clock source (default: omit = device internal; ignored for zmq)")
    p.add_argument("--device-args", default=None,
                   help="uhd mode only: replace the whole device_args string, e.g. "
                        "'type=ant' (ANTSDR) or 'type=b200,serial=...'. Must contain "
                        "'type='. Env: CMAS_UHD_DEVICE_ARGS (the flag wins)")
    p.add_argument("--tx-gain", type=float, default=None,
                   help="TX gain in dB (uhd default 70; raise to 80 for B210 bench use; "
                        "zmq is always 0)")
    p.add_argument("--rx-gain", type=float, default=None,
                   help="RX gain in dB (uhd default 40; raise to 50 for B210 bench use; "
                        "zmq is always 0)")
    p.add_argument("--serial", "-s", default="auto",
                   help="serial number: 'auto' (managed, default) or explicit int/hex")
    p.add_argument("--out", "-o", default=DEFAULT_OUT, help=f"output path (default {DEFAULT_OUT})")
    args = p.parse_args()

    band_cfg = BANDS[args.band]

    # Resolve defaults
    dl_arfcn = args.dl_arfcn if args.dl_arfcn is not None else band_cfg["default_arfcn"]
    scs = args.scs if args.scs is not None else band_cfg["scs_options"][0]
    srate = args.srate if args.srate is not None else band_cfg["srate_map"].get(args.bw)

    # Validate
    if args.bw not in band_cfg["bw_options"]:
        print(f"error: bandwidth {args.bw} MHz not supported for {args.band}; "
              f"allowed: {band_cfg['bw_options']}", file=sys.stderr)
        return 2
    if scs not in band_cfg["scs_options"]:
        print(f"error: SCS {scs} kHz not supported for {args.band}; "
              f"allowed: {band_cfg['scs_options']}", file=sys.stderr)
        return 2
    if srate is None:
        print(f"error: no default sample rate for {args.band} {args.bw} MHz; "
              "pass --srate explicitly", file=sys.stderr)
        return 2
    if args.rf_mode == "zmq" and srate > HACKRF_MAX_SRATE_MSPS:
        print(f"error: ZMQ/HackRF mode supports at most {HACKRF_MAX_SRATE_MSPS:.0f} Msps "
              f"(got {srate} Msps for {args.band} {args.bw} MHz); "
              "use 5 or 10 MHz bandwidth", file=sys.stderr)
        return 2
    try:
        validate_arfcn(args.band, dl_arfcn)
    except ValueError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    try:
        plmn = parse_plmn(args.plmn)
    except ValueError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2

    msg = args.message
    if not msg.strip():
        print("error: empty warning message", file=sys.stderr)
        return 2
    if len(msg) > MAX_MESSAGE_CHARS:
        print(f"error: message too long ({len(msg)} > {MAX_MESSAGE_CHARS} chars)", file=sys.stderr)
        return 2
    bad = validate_message(msg)
    if bad:
        print("error: characters not in GSM-7 default alphabet: "
              + " ".join(f"'{c}'(U+{ord(c):04X})" for c in bad), file=sys.stderr)
        return 2

    kind, msg_id, base_serial = ALERT_TYPES[args.type]
    try:
        explicit_serial = None if args.serial == "auto" else parse_serial(args.serial)
    except ValueError:
        print(f"error: invalid serial '{args.serial}' (use 'auto', decimal, or 0x hex, 0..0xffff)",
              file=sys.stderr)
        return 2
    serial = next_serial(args.type, base_serial, explicit_serial)

    with open(TEMPLATE) as f:
        cfg = f.read()

    required = ["{{ALERT_SI_SCHED}}", "{{ALERT_BLOCK}}", "{{TX_GAIN}}", "{{RX_GAIN}}"]
    for placeholder in required:
        if placeholder not in cfg:
            print(f"error: template {TEMPLATE} is missing {placeholder}", file=sys.stderr)
            return 2

    clock = resolve_clock(args.rf_mode, args.clock)
    device_driver = args.rf_mode
    # --device-args (flag wins over CMAS_UHD_DEVICE_ARGS) replaces the WHOLE
    # uhd device_args string (clock_source is not appended — include it in the
    # override if needed).  uhd mode only: zmq device_args are the port
    # endpoints and must not be overridden.
    device_args_override = args.device_args if args.device_args is not None \
        else os.environ.get("CMAS_UHD_DEVICE_ARGS")
    if device_args_override is not None and args.rf_mode == "zmq":
        print("note: --device-args/CMAS_UHD_DEVICE_ARGS ignored in zmq mode "
              "(zmq device_args are the tx/rx port endpoints)", file=sys.stderr)
        device_args_override = None
    if device_args_override is not None:
        if "type=" not in device_args_override:
            print("error: device args must contain 'type=' "
                  f"(got '{device_args_override}'; e.g. 'type=b200,...' or 'type=ant')",
                  file=sys.stderr)
            return 2
        device_args = device_args_override
    else:
        device_args = device_args_for(args.rf_mode, srate, clock)
    clock_line = clock_line_for(clock)
    # Channel gains: the UHD B210 wants real analog gain; OCUDU's zmq radio is
    # a software pipe and rejects any channel gain > 0 dB
    # ('Channel gain must be <= 0.0 dB'), so zmq configs must emit 0/0.
    if args.rf_mode == "zmq":
        tx_gain, rx_gain = 0, 0
        if args.tx_gain is not None or args.rx_gain is not None:
            print("note: --tx-gain/--rx-gain ignored in zmq mode "
                  "(zmq radio requires 0 dB channel gain)", file=sys.stderr)
    else:
        # shipped uhd defaults 70/40; raise to 80/50 for B210 bench use
        tx_gain = args.tx_gain if args.tx_gain is not None else 70
        rx_gain = args.rx_gain if args.rx_gain is not None else 40
    cell_extras = band_cfg.get("cell_extras", "").rstrip("\n")
    if cell_extras:
        cell_extras = "\n" + cell_extras

    # strip only the leading "n" band prefix ("n78" -> "78"); str.replace("n","")
    # would eat every "n" in the band name
    band_num = args.band[1:] if args.band.startswith("n") else args.band

    cfg = cfg.replace("{{PLMN}}", plmn)
    cfg = cfg.replace("{{BAND}}", band_num)
    cfg = cfg.replace("{{DL_ARFCN}}", str(dl_arfcn))
    cfg = cfg.replace("{{BW}}", str(args.bw))
    cfg = cfg.replace("{{SCS}}", str(scs))
    cfg = cfg.replace("{{SRATE}}", str(srate))
    cfg = cfg.replace("{{TX_GAIN}}", f"{tx_gain:g}")
    cfg = cfg.replace("{{RX_GAIN}}", f"{rx_gain:g}")
    cfg = cfg.replace("{{RF_MODE}}", args.rf_mode)
    cfg = cfg.replace("{{DEVICE_DRIVER}}", device_driver)
    cfg = cfg.replace("{{DEVICE_ARGS}}", device_args)
    cfg = cfg.replace("{{CLOCK_LINE}}", clock_line)
    cfg = cfg.replace("{{CELL_EXTRAS}}", cell_extras)
    cfg = cfg.replace("{{ALERT_SI_SCHED}}", build_si_sched(kind).rstrip("\n"))
    cfg = cfg.replace("{{ALERT_BLOCK}}", build_block(kind, msg_id, serial, msg).rstrip("\n"))

    with open(args.out, "w") as f:
        f.write(cfg)

    freq_mhz = arfcn_to_mhz(dl_arfcn)
    print(f"wrote {args.out}")
    print(f"  band={args.band} dl_arfcn={dl_arfcn} ({freq_mhz:.2f} MHz) bw={args.bw} MHz "
          f"scs={scs} kHz srate={srate} Msps plmn={plmn} rf={args.rf_mode}")
    print(f"  kind={kind} type={args.type} message_id={msg_id} (0x{msg_id:04x}) "
          f"serial=0x{serial:04x} sib={'6+7' if kind == 'etws' else '8'}")
    print(f"  text: {msg}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
