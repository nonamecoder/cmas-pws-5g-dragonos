#!/usr/bin/env python3
"""Offline I/Q analysis for tests/zmq_verify_5g.sh (no NR SIB decoding).

Reads an int8 interleaved I/Q capture written by hackrf/zmq_to_hackrf_pipe.py
(-o FILE) and checks, without any RF hardware or NR decoder:

  1. capture size vs. expected signal duration (2 bytes/sample, I+Q)
  2. nonzero RMS power (live baseband, not silence)
  3. SSB-style burst structure: per-chunk power is bursty, and the burst
     train has a dominant period consistent with an NR SSB burst
     (5/10/20/40 ms are the 3GPP options; OCUDU SIB1 reports
     ssb-PeriodicityServingCell ms10 for this build, so 10 ms and its
     20 ms harmonic both pass)

Exit status: 0 = all hard checks pass (warnings allowed), 1 = hard failure,
2 = usage/IO error.  Human-readable PASS/WARN/FAIL lines go to stdout.

Only the standard library plus numpy is used.
"""

import sys

import numpy as np

INT8_BYTES_PER_SAMPLE = 2          # I + Q, one byte each


def load_iq(path: str) -> np.ndarray:
    raw = np.fromfile(path, dtype=np.int8)
    n = raw.size // 2
    iq = raw[: 2 * n].astype(np.float32).reshape(n, 2)
    return iq[:, 0] + 1j * iq[:, 1]


def chunk_power(samples: np.ndarray, chunk: int) -> np.ndarray:
    n = samples.size // chunk
    s = samples[: n * chunk]
    return (s.real**2 + s.imag**2).reshape(n, chunk).mean(axis=1)


def dominant_period_ms(active: np.ndarray, max_lag_ms: int):
    """Best autocorrelation lag (in ms chunks) of the 0/1 activity signal.

    Returns (lag_ms, score) where score is the autocorrelation at that lag
    normalised to lag 0, or (0, 0.0) if there is no activity at all.
    """
    if active.sum() == 0:
        return 0, 0.0
    x = active.astype(np.float64) - active.mean()
    ac = np.correlate(x, x, mode="full")[x.size - 1:]
    ac /= ac[0]
    # ignore lags below 3 ms: burst width / edge effects dominate there
    lo = 3
    hi = min(max_lag_ms, ac.size - 1)
    if hi <= lo:
        return 0, 0.0
    lag = lo + int(np.argmax(ac[lo:hi + 1]))
    return lag, float(ac[lag])


def main() -> int:
    if len(sys.argv) < 3:
        print("usage: zmq_iq_analyze.py CAPTURE.bin SRATE_HZ [MIN_SECONDS]",
              file=sys.stderr)
        return 2
    path = sys.argv[1]
    srate = float(sys.argv[2])
    min_seconds = float(sys.argv[3]) if len(sys.argv) > 3 else 10.0

    try:
        iq = load_iq(path)
    except OSError as exc:
        print(f"FAIL capture unreadable: {exc}")
        return 1

    rc = 0
    n_samples = iq.size
    seconds = n_samples / srate

    # ---- 1. duration / size -------------------------------------------------
    if seconds >= min_seconds:
        print(f"PASS capture duration {seconds:.2f}s >= {min_seconds:.0f}s "
              f"({n_samples} samples @ {srate/1e6:.2f} Msps)")
    else:
        print(f"FAIL capture duration {seconds:.2f}s < {min_seconds:.0f}s "
              f"({n_samples} samples @ {srate/1e6:.2f} Msps)")
        rc = 1

    # ---- 2. nonzero RMS -----------------------------------------------------
    rms = float(np.sqrt(np.mean(iq.real**2 + iq.imag**2))) if n_samples else 0.0
    peak = float(np.max(np.abs(iq))) if n_samples else 0.0
    if rms > 0.5:  # int8 LSB RMS; anything live clears this easily
        print(f"PASS nonzero baseband power (RMS {rms:.2f} int8-LSB, "
              f"peak {peak:.0f})")
    else:
        print(f"FAIL capture is silent (RMS {rms:.4f} int8-LSB)")
        return 1  # no point analysing bursts in a dead capture

    # ---- 3. SSB burst structure ---------------------------------------------
    chunk = int(srate / 1000)          # 1 ms chunks
    p = chunk_power(iq, chunk)
    floor = float(np.median(p))
    pmax = float(np.max(p))
    # active threshold: geometric mean of floor and peak, i.e. halfway in dB;
    # robust for a bursty NR downlink (no always-on CRS like LTE)
    thr = np.sqrt(floor * pmax) if floor > 0 else pmax * 1e-3
    active = p > thr
    duty = float(active.mean())

    if active.sum() == 0:
        print("FAIL no power bursts found (flat capture, no SSB-like activity)")
        return 1

    lag_ms, score = dominant_period_ms(active, max_lag_ms=60)
    period_s = lag_ms / 1000.0
    print(f"INFO burst duty cycle {duty*100:.1f}% of 1 ms chunks, "
          f"dominant period {lag_ms} ms (autocorr {score:.2f})")

    ssb_like = lag_ms in (5, 10, 20, 40) or (lag_ms % 10 == 0 and lag_ms <= 40)
    if ssb_like and score >= 0.5:
        print(f"PASS periodic burst train consistent with SSB "
              f"(period ~{lag_ms} ms = {int(lag_ms * srate / 1000)} samples "
              f"@ {srate/1e6:.2f} Msps)")
    elif score >= 0.5:
        print(f"WARN periodic bursts found but period {lag_ms} ms is not a "
              f"standard SSB periodicity (5/10/20/40 ms)")
    elif score >= 0.25:
        print(f"WARN bursty signal present but periodicity is weak "
              f"(period ~{lag_ms} ms, autocorr {score:.2f})")
    else:
        print("FAIL bursts show no periodic structure (not an SSB-like cell)")
        rc = 1

    if duty > 0.5:
        print(f"WARN duty cycle {duty*100:.0f}% is high for an idle NR cell "
              f"(expected a few % SSB + SIB scheduling)")
    return rc


if __name__ == "__main__":
    sys.exit(main())
