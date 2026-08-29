#!/usr/bin/env python3
"""Unit tests for gen_cmas_config.py (no hardware needed)."""
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
GEN = os.path.join(HERE, "..", "scripts", "gen_cmas_config.py")


def run(args, env_extra=None):
    env = dict(os.environ)
    env["CMAS_SERIAL_STATE"] = tempfile.mktemp()
    if env_extra:
        env.update(env_extra)
    return subprocess.run([sys.executable, GEN] + args, capture_output=True, text=True, env=env)


def test_cmas_generates_sib8():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "amber", "-m", "AMBER Alert test", "-o", out])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "cmas:" in cfg
    assert "message_id: 4377" in cfg
    assert "sib_mapping: 8" in cfg
    assert 'warning_message: "AMBER Alert test"' in cfg
    print("PASS cmas amber -> SIB8")


def test_etws_generates_sib6_and_7():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "etws-quake", "-m", "Earthquake warning", "-o", out])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "etws:" in cfg
    assert "message_id: 4352" in cfg
    assert "warning_type:" in cfg
    assert "sib_mapping: 6" in cfg and "sib_mapping: 7" in cfg
    print("PASS etws quake -> SIB6+SIB7")


def test_serial_increments_per_type():
    with tempfile.NamedTemporaryFile(delete=False) as f:
        state = f.name
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    env = {"CMAS_SERIAL_STATE": state}
    r1 = run(["-t", "test", "-m", "one", "-o", out], env)
    cfg1 = open(out).read()
    r2 = run(["-t", "test", "-m", "two", "-o", out], env)
    cfg2 = open(out).read()
    assert r1.returncode == 0 and r2.returncode == 0
    import re
    s1 = re.search(r"serial_num: (\d+)", cfg1).group(1)
    s2 = re.search(r"serial_num: (\d+)", cfg2).group(1)
    assert int(s2) == int(s1) + 1, f"serial did not increment: {s1} -> {s2}"
    print(f"PASS serial increments {s1} -> {s2}")


def test_gsm7_charset_rejected():
    r = run(["-t", "test", "-m", "bad emoji \U0001F600", "-o", "/tmp/x.yml"])
    assert r.returncode == 2
    assert "GSM-7" in r.stderr
    print("PASS non-GSM-7 chars rejected")


def test_yaml_quoting():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", 'say "hi" now', "-o", out])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert '\\"hi\\"' in cfg
    print("PASS yaml quoting")


def test_band_n78_uhd():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "n78", "-o", out,
             "--band", "n78", "--dl-arfcn", "632628", "--bw", "20",
             "--scs", "30", "--srate", "23.04", "--plmn", "99970"])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "band: 78" in cfg
    assert "dl_arfcn: 632628" in cfg
    assert "channel_bandwidth_MHz: 20" in cfg
    assert "common_scs: 30" in cfg
    assert 'plmn: "99970"' in cfg
    assert "srate: 23.04" in cfg
    assert "device_driver: uhd" in cfg
    print("PASS n78 UHD config")


def test_band_n28_zmq():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "n28 zmq", "-o", out,
             "--band", "n28", "--dl-arfcn", "153600", "--bw", "10",
             "--scs", "15", "--srate", "11.52", "--plmn", "00101",
             "--rf-mode", "zmq"])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "device_driver: zmq" in cfg
    assert "base_srate=11.52e6" in cfg
    assert "tx_port=tcp://127.0.0.1:2000" in cfg
    assert "rx_port=tcp://127.0.0.1:2001" in cfg
    print("PASS n28 ZMQ config")


def test_invalid_arfcn_rejected():
    r = run(["-t", "test", "-m", "x", "-o", "/tmp/x.yml",
             "--band", "n28", "--dl-arfcn", "999999"])
    assert r.returncode == 2
    assert "ARFCN" in r.stderr
    print("PASS invalid ARFCN rejected")


def test_invalid_plmn_rejected():
    r = run(["-t", "test", "-m", "x", "-o", "/tmp/x.yml", "--plmn", "123"])
    assert r.returncode == 2
    assert "PLMN" in r.stderr
    print("PASS invalid PLMN rejected")


def test_clock_default_omitted():
    # no --clock: no clock line, no clock_source (B210 runs its internal TCXO)
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "clk", "-o", out, "--band", "n28"])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "\n  clock:" not in cfg
    assert "clock_source" not in cfg
    print("PASS clock omitted by default")


def test_clock_external_honored():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "clk", "-o", out, "--band", "n28", "--clock", "external"])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "\n  clock: external\n" in cfg
    assert "clock_source=external" in cfg
    print("PASS --clock external honored")


def test_clock_internal_not_forced_external_on_n28():
    # regression: n28 used to force clock: external and ignore --clock internal
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "clk", "-o", out, "--band", "n28", "--clock", "internal"])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "\n  clock: internal\n" in cfg
    assert "clock_source=external" not in cfg
    print("PASS --clock internal honored on n28")


def test_explicit_serial():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "x", "-s", "0x1234", "-o", out])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "serial_num: 4660" in cfg
    print("PASS explicit serial 0x1234")


def test_invalid_serial_rejected():
    r = run(["-t", "test", "-m", "x", "-s", "notanumber", "-o", "/tmp/x.yml"])
    assert r.returncode == 2
    assert "serial" in r.stderr
    r = run(["-t", "test", "-m", "x", "-s", "0x1FFFF", "-o", "/tmp/x.yml"])
    assert r.returncode == 2
    assert "serial" in r.stderr
    print("PASS invalid serial rejected")


# ---------------------------------------------------------------------------
# Bands: full catalogue, per-band ARFCN validation
# ---------------------------------------------------------------------------

# band -> (band number in cfg, default dl_arfcn, default scs, default bw)
BAND_DEFAULTS = {
    "n3":  ("3",  "370000", "15", "20"),
    "n28": ("28", "153600", "15", "10"),
    "n41": ("41", "518600", "30", "10"),
    "n77": ("77", "646666", "30", "10"),
    "n78": ("78", "632628", "30", "20"),
}


def test_all_bands_generate_with_defaults():
    for band, (num, arfcn, scs, bw) in BAND_DEFAULTS.items():
        with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
            out = f.name
        r = run(["-t", "test", "-m", f"{band} defaults", "-o", out,
                 "--band", band, "--bw", bw])
        assert r.returncode == 0, f"{band}: {r.stderr}"
        cfg = open(out).read()
        assert f"band: {num}" in cfg, f"{band}: band line"
        assert f"dl_arfcn: {arfcn}" in cfg, f"{band}: default arfcn"
        assert f"common_scs: {scs}" in cfg, f"{band}: default scs"
        assert 'plmn: "00101"' in cfg, f"{band}: default plmn"
        assert "sib_mapping: 8" in cfg, f"{band}: SIB8 scheduled"
        print(f"PASS {band} generates with defaults (arfcn {arfcn}, scs {scs}, bw {bw})")


def test_arfcn_range_and_step_per_band():
    # off-step for n28 (step 20)
    r = run(["-t", "test", "-m", "x", "-o", "/tmp/x.yml",
             "--band", "n28", "--dl-arfcn", "153601"])
    assert r.returncode == 2 and "ARFCN" in r.stderr
    # on-step for n28 is accepted
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "x", "-o", out,
             "--band", "n28", "--dl-arfcn", "153620"])
    assert r.returncode == 0, r.stderr
    assert "dl_arfcn: 153620" in open(out).read()
    # above n41 max
    r = run(["-t", "test", "-m", "x", "-o", "/tmp/x.yml",
             "--band", "n41", "--dl-arfcn", "538000"])
    assert r.returncode == 2 and "ARFCN" in r.stderr
    # n41 top edge is valid
    r = run(["-t", "test", "-m", "x", "-o", out,
             "--band", "n41", "--dl-arfcn", "537999"])
    assert r.returncode == 0, r.stderr
    # below n3 min
    r = run(["-t", "test", "-m", "x", "-o", "/tmp/x.yml",
             "--band", "n3", "--bw", "20", "--dl-arfcn", "360999"])
    assert r.returncode == 2 and "ARFCN" in r.stderr
    print("PASS per-band ARFCN range/step validation")


# ---------------------------------------------------------------------------
# PLMN formats
# ---------------------------------------------------------------------------

def test_plmn_format_variants():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    for given in ("00101", "001-01", "001 01"):
        r = run(["-t", "test", "-m", "x", "-o", out, "--plmn", given])
        assert r.returncode == 0, f"{given}: {r.stderr}"
        assert 'plmn: "00101"' in open(out).read(), given
        print(f"PASS PLMN '{given}' accepted")
    for bad in ("001012", "abcde"):
        r = run(["-t", "test", "-m", "x", "-o", "/tmp/x.yml", "--plmn", bad])
        assert r.returncode == 2, bad
        assert "PLMN" in r.stderr
        print(f"PASS PLMN '{bad}' rejected")


# ---------------------------------------------------------------------------
# Serial number: wrap-around and per-type independence
# ---------------------------------------------------------------------------

def test_serial_wraps_after_10bit():
    with tempfile.NamedTemporaryFile(delete=False) as f:
        state = f.name
    with open(state, "w") as f:
        f.write("test=1023\n")
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "wrap", "-o", out], {"CMAS_SERIAL_STATE": state})
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    # base for 'test' is 0x1C00 = 7168; the 10-bit update number wraps 1023 -> 0
    assert "serial_num: 7168" in cfg, cfg
    assert "test=0" in open(state).read()
    print("PASS serial 10-bit update number wraps 1023 -> 0 (serial 7168)")


def test_serial_old_state_values_remain_valid():
    # no migration: a state file written by the old 4-bit scheme (n in 0..15)
    # is a valid 10-bit counter value and simply keeps incrementing.
    with tempfile.NamedTemporaryFile(delete=False) as f:
        state = f.name
    with open(state, "w") as f:
        f.write("test=15\n")
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "x", "-o", out], {"CMAS_SERIAL_STATE": state})
    assert r.returncode == 0, r.stderr
    # 15 -> 16 (no wrap); base 0x1C00 + 16 = 7184
    assert "serial_num: 7184" in open(out).read()
    assert "test=16" in open(state).read()
    print("PASS old 4-bit state value (15) continues as 10-bit (16, serial 7184)")


def test_serial_17_consecutive_all_distinct():
    # regression: the old 4-bit update nibble repeated serials after 16
    # increments; the 10-bit update number yields 1024 distinct serials.
    import re
    with tempfile.NamedTemporaryFile(delete=False) as f:
        state = f.name
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    env = {"CMAS_SERIAL_STATE": state}
    serials = []
    for i in range(17):
        r = run(["-t", "test", "-m", f"alert {i}", "-o", out], env)
        assert r.returncode == 0, r.stderr
        s = re.search(r"serial_num: (\d+)", open(out).read()).group(1)
        serials.append(int(s))
    assert len(set(serials)) == 17, f"serials repeated: {serials}"
    # exact values too: base 0x1C00, first increment -> 0x1C01 = 7169
    assert serials == list(range(7169, 7169 + 17)), serials
    print(f"PASS 17 consecutive serials distinct ({serials[0]}..{serials[-1]})")


def test_serial_independent_per_type():
    with tempfile.NamedTemporaryFile(delete=False) as f:
        state = f.name
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    env = {"CMAS_SERIAL_STATE": state}
    r = run(["-t", "amber", "-m", "a", "-o", out], env)
    assert r.returncode == 0, r.stderr
    amber = open(out).read()
    r = run(["-t", "presidential", "-m", "p", "-o", out], env)
    assert r.returncode == 0, r.stderr
    pres = open(out).read()
    # amber base 0x1800+1 = 6145, presidential base 0x0C00+1 = 3073:
    # each type keeps its own 10-bit update counter.
    assert "serial_num: 6145" in amber
    assert "serial_num: 3073" in pres
    print("PASS serial counters are independent per alert type")


# ---------------------------------------------------------------------------
# HackRF / ZMQ path ("HackRF capture"): srate limit + bridge
# ---------------------------------------------------------------------------

def test_zmq_srate_limit_enforced():
    # 20 MHz needs 23.04 Msps > HackRF One ~20 Msps limit -> must be rejected
    r = run(["-t", "test", "-m", "x", "-o", "/tmp/x.yml",
             "--band", "n78", "--bw", "20", "--rf-mode", "zmq"])
    assert r.returncode == 2
    assert "HackRF" in r.stderr or "ZMQ" in r.stderr
    print("PASS ZMQ 20 MHz (>20 Msps) rejected")
    # 10 MHz (11.52 Msps) and 5 MHz (7.68 Msps) are fine
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "x", "-o", out,
             "--band", "n41", "--bw", "10", "--rf-mode", "zmq"])
    assert r.returncode == 0, r.stderr
    assert "base_srate=11.52e6" in open(out).read()
    r = run(["-t", "test", "-m", "x", "-o", out,
             "--band", "n28", "--bw", "5", "--rf-mode", "zmq"])
    assert r.returncode == 0, r.stderr
    assert "base_srate=7.68e6" in open(out).read()
    print("PASS ZMQ 10 MHz / 5 MHz accepted")


def test_hackrf_bridge_present_and_referenced():
    bridge = os.path.join(HERE, "..", "hackrf", "zmq_to_hackrf_pipe.py")
    tx_sh = os.path.join(HERE, "..", "hackrf", "hackrf_tx_5g.sh")
    assert os.path.exists(bridge), f"bridge missing: {bridge}"
    assert os.path.exists(tx_sh), f"tx script missing: {tx_sh}"
    assert "zmq_to_hackrf_pipe.py" in open(tx_sh).read()
    # bridge defaults match the generated ZMQ device_args contract
    src = open(bridge).read()
    assert "tcp://127.0.0.1:2000" in src
    assert "11.52e6" in src
    print("PASS HackRF bridge present and referenced by hackrf_tx_5g.sh")


def test_hackrf_bridge_int8_conversion():
    try:
        import importlib.util
        import numpy as np  # noqa: F401
        import zmq  # noqa: F401
    except ImportError:
        print("SKIP bridge int8 conversion (numpy/pyzmq not installed)")
        return
    import importlib.util
    sys.dont_write_bytecode = True  # keep the source tree free of __pycache__
    bridge = os.path.join(HERE, "..", "hackrf", "zmq_to_hackrf_pipe.py")
    spec = importlib.util.spec_from_file_location("zmq_to_hackrf_pipe", bridge)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    import numpy as np

    # fixed scale: exact interleaved I,Q bytes (decoded as signed int8)
    out = mod.float_to_int8(np.array([1 + 2j, 3 + 4j], dtype=np.complex64), 100, 1.0)
    assert list(np.frombuffer(out, dtype=np.int8)) == [1, 2, 3, 4], list(out)
    # fixed scale clips to int8 range
    out = mod.float_to_int8(np.array([1 - 1j], dtype=np.complex64), 100, 200.0)
    assert list(np.frombuffer(out, dtype=np.int8)) == [127, -127], list(out)
    # auto peak-normalise: components never exceed the requested peak (no hard clip)
    samples = (np.random.randn(1000) + 1j * np.random.randn(1000)).astype(np.complex64)
    out = mod.float_to_int8(samples, 100, 0.0)
    arr = np.frombuffer(out, dtype=np.int8)
    assert arr.size == samples.size * 2
    assert np.max(np.abs(arr)) <= 100
    # a pure-real peak-magnitude sample lands exactly on the peak
    out = mod.float_to_int8(np.array([0.5 + 0.25j, 1 + 0j], dtype=np.complex64), 100, 0.0)
    assert list(np.frombuffer(out, dtype=np.int8)) == [50, 25, 100, 0]
    # empty input -> empty output
    assert mod.float_to_int8(np.array([], dtype=np.complex64), 100, 0.0) == b""
    print("PASS HackRF bridge float_to_int8 (interleave, clip, auto-peak, empty)")


def test_hackrf_bridge_capture_to_file():
    """HackRF capture: bridge -o FILE --max-seconds N against a ZMQ loopback.

    Stands up a throwaway REP server (what the gNB tx_port is) that answers
    every request with a complex64 frame, then runs the bridge in capture
    mode and checks the int8 I/Q file it writes. No hardware, no RF.
    """
    try:
        import numpy as np
        import zmq
    except ImportError:
        print("SKIP bridge capture loopback (numpy/pyzmq not installed)")
        return
    import threading
    bridge = os.path.join(HERE, "..", "hackrf", "zmq_to_hackrf_pipe.py")
    ctx = zmq.Context()
    rep = ctx.socket(zmq.REP)
    port = rep.bind_to_random_port("tcp://127.0.0.1")
    frame_len = 4096
    frame = (np.random.randn(frame_len)
             + 1j * np.random.randn(frame_len)).astype(np.complex64).tobytes()
    stop = threading.Event()

    def serve():
        while not stop.is_set():
            if rep.poll(200):
                rep.recv()
                rep.send(frame)

    t = threading.Thread(target=serve, daemon=True)
    t.start()
    srate, secs = 11520000.0, 0.01
    with tempfile.NamedTemporaryFile(delete=False, suffix=".bin") as f:
        out = f.name
    try:
        r = subprocess.run(
            [sys.executable, bridge, "-p", f"tcp://127.0.0.1:{port}",
             "-s", str(srate), "-o", out, "--max-seconds", str(secs)],
            capture_output=True, text=True, timeout=60)
    finally:
        stop.set()
        t.join(2)
        rep.close(0)
        ctx.term()
    assert r.returncode == 0, r.stderr
    data = open(out, "rb").read()
    target = int(secs * srate)
    # whole frames, at least the requested signal duration, 2 bytes/sample
    assert len(data) >= 2 * target, len(data)
    assert len(data) % (2 * frame_len) == 0, len(data)
    os.unlink(out)
    print(f"PASS HackRF capture mode wrote {len(data)} bytes int8 I/Q via ZMQ loopback")


# ---------------------------------------------------------------------------
# --device-args override (uhd only) and gain flags/defaults
# ---------------------------------------------------------------------------

def test_device_args_flag_override():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "x", "-o", out,
             "--device-args", "type=ant,serial=DEADBEEF"])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "device_args: type=ant,serial=DEADBEEF" in cfg
    assert "type=b200" not in cfg
    print("PASS --device-args replaces the whole uhd device_args (ANTSDR type=ant)")


def test_device_args_env_override_and_flag_wins():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    # env alone applies
    r = run(["-t", "test", "-m", "x", "-o", out],
            {"CMAS_UHD_DEVICE_ARGS": "type=ant"})
    assert r.returncode == 0, r.stderr
    assert "device_args: type=ant" in open(out).read()
    # flag wins over env
    r = run(["-t", "test", "-m", "x", "-o", out,
             "--device-args", "type=b200,serial=0123"],
            {"CMAS_UHD_DEVICE_ARGS": "type=ant"})
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "device_args: type=b200,serial=0123" in cfg
    assert "type=ant" not in cfg
    print("PASS CMAS_UHD_DEVICE_ARGS env override; --device-args flag wins")


def test_device_args_must_contain_type():
    r = run(["-t", "test", "-m", "x", "-o", "/tmp/x.yml",
             "--device-args", "serial=0123"])
    assert r.returncode == 2
    assert "type=" in r.stderr
    r = run(["-t", "test", "-m", "x", "-o", "/tmp/x.yml"],
            {"CMAS_UHD_DEVICE_ARGS": "serial=0123"})
    assert r.returncode == 2
    assert "type=" in r.stderr
    print("PASS device args without type= rejected (flag and env)")


def test_device_args_ignored_for_zmq():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "x", "-o", out,
             "--rf-mode", "zmq", "--device-args", "type=ant"])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "tx_port=tcp://127.0.0.1:2000" in cfg
    assert "type=ant" not in cfg
    print("PASS --device-args ignored in zmq mode (port endpoints kept)")


def test_gain_defaults_uhd_70_40():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "x", "-o", out])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "tx_gain: 70" in cfg
    assert "rx_gain: 40" in cfg
    print("PASS uhd gain defaults are 70/40")


def test_gain_flags_override():
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "x", "-o", out,
             "--tx-gain", "80", "--rx-gain", "50"])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "tx_gain: 80" in cfg
    assert "rx_gain: 50" in cfg
    print("PASS --tx-gain/--rx-gain override (B210 bench 80/50)")


def test_gains_zmq_forced_zero():
    # zmq radio rejects any channel gain > 0 dB: always 0/0, flags ignored
    with tempfile.NamedTemporaryFile(delete=False, suffix=".yml") as f:
        out = f.name
    r = run(["-t", "test", "-m", "x", "-o", out, "--rf-mode", "zmq"])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "tx_gain: 0" in cfg
    assert "rx_gain: 0" in cfg
    r = run(["-t", "test", "-m", "x", "-o", out,
             "--rf-mode", "zmq", "--tx-gain", "80", "--rx-gain", "50"])
    assert r.returncode == 0, r.stderr
    cfg = open(out).read()
    assert "tx_gain: 0" in cfg
    assert "rx_gain: 0" in cfg
    print("PASS zmq gains always 0/0 (flags ignored)")


if __name__ == "__main__":
    test_cmas_generates_sib8()
    test_etws_generates_sib6_and_7()
    test_serial_increments_per_type()
    test_gsm7_charset_rejected()
    test_yaml_quoting()
    test_band_n78_uhd()
    test_band_n28_zmq()
    test_invalid_arfcn_rejected()
    test_invalid_plmn_rejected()
    test_clock_default_omitted()
    test_clock_external_honored()
    test_clock_internal_not_forced_external_on_n28()
    test_explicit_serial()
    test_invalid_serial_rejected()
    test_all_bands_generate_with_defaults()
    test_arfcn_range_and_step_per_band()
    test_plmn_format_variants()
    test_serial_wraps_after_10bit()
    test_serial_old_state_values_remain_valid()
    test_serial_17_consecutive_all_distinct()
    test_serial_independent_per_type()
    test_zmq_srate_limit_enforced()
    test_hackrf_bridge_present_and_referenced()
    test_hackrf_bridge_int8_conversion()
    test_hackrf_bridge_capture_to_file()
    test_device_args_flag_override()
    test_device_args_env_override_and_flag_wins()
    test_device_args_must_contain_type()
    test_device_args_ignored_for_zmq()
    test_gain_defaults_uhd_70_40()
    test_gain_flags_override()
    test_gains_zmq_forced_zero()
    print("all tests passed")
