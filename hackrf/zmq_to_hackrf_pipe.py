#!/usr/bin/env python3
"""
ZMQ-to-HackRF bridge: request-driven baseband I/Q over ZeroMQ -> int8 I/Q.

Serves both DragonOS CMAS projects (same wire protocol):
  * cmas-pws-4g-dragonos : srsENB 4G  (device_name = zmq, REP tx_port)
  * cmas-pws-5g-dragonos : OCUDU gNB  (device_driver: zmq, REP tx_port)

Vendored: this copy is self-contained inside cmas-pws-5g-dragonos
(hackrf/zmq_to_hackrf_pipe.py) - the 4G checkout is NOT required at
runtime.  It was copied verbatim from cmas-pws-4g-dragonos/hackrf/
(same file, same wire protocol); port any bug fixes back upstream.

The network-side (g/eNB) exposes its transmit port as a ZMQ *REP* server:
each (1-byte) request is answered with one buffer of ``complex<float>``
(numpy ``complex64``) baseband samples at ``base_srate`` - exactly the
protocol srsRAN's own zmq consumer implements in
``lib/src/phy/rf/rf_zmq_imp_{tx,rx}.c``.  One request in, one buffer out;
the request rate paces the cell, nothing is ever published unsolicited.

Two output modes:

  * stdout (default): int8 I/Q on stdout, flushed per frame, ready to pipe
    straight into ``hackrf_transfer -t -`` for live TX.
  * ``-o FILE``: capture mode - buffered write of int8 I/Q to a .bin file.
    ``--max-seconds N`` stops cleanly after N seconds of *signal*
    (samples / sample-rate), e.g. a 30 s recording for offline replay.

Typical live TX (hackrf_tx.sh wires this up automatically)::

    python3 zmq_to_hackrf_pipe.py --port tcp://127.0.0.1:2000 --sample-rate 11.52e6 \\
        | hackrf_transfer -t - -f 1935000000 -s 11520000 -x 47 -a 1

Capture >= 30 s to a file (no RF; also works against the ZMQ loopback
tester in tests/)::

    python3 zmq_to_hackrf_pipe.py --port tcp://127.0.0.1:2000 \\
        -o cmas_30sec.bin --max-seconds 30

Robustness notes (this is what makes continuous >= 30 s captures work):
  * REQ_RELAXED + REQ_CORRELATE: after a reply timeout the bridge simply
    resends on the SAME socket - the REQ state machine can never wedge
    (no EFSM) and stale late replies are discarded.  The old version
    closed/recreated the socket on every timeout; each close is a peer
    disconnect for the REP side and can deadlock a request-driven cell.
  * Frames whose size is not a whole number of complex64 samples are
    skipped and counted instead of crashing numpy.frombuffer.
  * ``base_srate`` in device_args MUST equal the ``-s`` sample rate handed
    to hackrf_transfer (default 11.52 MHz on this box).

DragonOS defaults: PLMN 001-01, CMAS message id 0x1112,
tx_port tcp://127.0.0.1:2000, base_srate 11.52e6.

FOR AUTHORIZED RESEARCH ONLY - transmit only inside a Faraday cage.
"""

import argparse
import errno
import signal
import sys
import time

import numpy as np
import zmq

# ---- DragonOS defaults -----------------------------------------------------
DEFAULT_TX_PORT = "tcp://127.0.0.1:2000"   # eNB/gNB device_args tx_port
DEFAULT_SAMPLE_RATE = 11.52e6              # must match base_srate / hackrf -s
DEFAULT_PEAK = 100                         # target int8 peak (headroom < 127)
RECV_TIMEOUT_MS = 5000                     # reply wait per request
SND_TIMEOUT_MS = 1000                      # request send timeout
REQUEST_PAYLOAD = b"\xff"  # 1-byte request, same as srsRAN's own zmq rx path
FILE_BUF_BYTES = 4 * 1024 * 1024           # write buffer for -o capture mode

running = True
frames_received = 0
samples_converted = 0
reply_timeouts = 0
bad_frames = 0


def _stop(_sig, _frame):
    global running
    running = False


def log(msg: str) -> None:
    """Status/diagnostic output goes to stderr so stdout stays pure I/Q."""
    sys.stderr.write(msg if msg.endswith("\n") else msg + "\n")
    sys.stderr.flush()


def float_to_int8(samples: np.ndarray, peak: int, fixed_scale: float) -> bytes:
    """Convert complex64 samples to interleaved int8 bytes for HackRF.

    Two modes:
      * ``fixed_scale > 0``  -> multiply by a constant factor then clip
                               (preserves OFDM envelope between buffers).
      * ``fixed_scale <= 0`` -> per-buffer peak normalisation to ``peak``
                               (the proven default, guarantees no hard clip).
    """
    if fixed_scale > 0.0:
        scale = fixed_scale
    else:
        max_val = float(np.max(np.abs(samples))) if samples.size else 0.0
        scale = (peak / max_val) if max_val > 0.0 else 0.0

    real = np.clip(samples.real * scale, -127, 127).astype(np.int8)
    imag = np.clip(samples.imag * scale, -127, 127).astype(np.int8)

    interleaved = np.empty(samples.size * 2, dtype=np.int8)
    interleaved[0::2] = real
    interleaved[1::2] = imag
    return interleaved.tobytes()


def make_req_socket(ctx: zmq.Context, port: str) -> zmq.Socket:
    """Create a REQ socket connected to the eNB/gNB tx_port.

    REQ_RELAXED lifts the strict send/recv alternation of a classic REQ
    socket, so resending after a reply timeout is always legal (no EFSM).
    REQ_CORRELATE then makes sure a late reply to a superseded request is
    discarded rather than mistaken for the current one.  Together they let
    the bridge ride out eNB hiccups without ever closing the socket -
    important because the request-driven REP side sees every socket close
    as a peer disconnect.
    """
    sock = ctx.socket(zmq.REQ)
    sock.setsockopt(zmq.LINGER, 0)
    sock.setsockopt(zmq.REQ_RELAXED, 1)
    sock.setsockopt(zmq.REQ_CORRELATE, 1)
    sock.setsockopt(zmq.RCVTIMEO, RECV_TIMEOUT_MS)
    sock.setsockopt(zmq.SNDTIMEO, SND_TIMEOUT_MS)
    sock.connect(port)
    return sock


def main() -> int:
    global running, frames_received, samples_converted
    global reply_timeouts, bad_frames

    parser = argparse.ArgumentParser(
        description="Bridge eNB/gNB ZMQ I/Q to hackrf_transfer stdin or a "
                    "capture file (int8 I/Q).")
    parser.add_argument("-p", "--port", default=DEFAULT_TX_PORT,
                        help="ZMQ tx_port to receive from "
                             "(default %(default)s)")
    parser.add_argument("-s", "--sample-rate", type=float,
                        default=DEFAULT_SAMPLE_RATE,
                        help="Sample rate in Hz; must match base_srate and "
                             "hackrf -s (default %(default)s)")
    parser.add_argument("-o", "--output", default="-", metavar="FILE",
                        help="Write int8 I/Q to FILE (.bin capture mode) "
                             "instead of stdout (default '-' = stdout pipe)")
    parser.add_argument("--max-seconds", type=float, default=0.0,
                        help="Stop after capturing this many seconds of "
                             "signal (0 = unlimited, default)")
    parser.add_argument("--peak", type=int, default=DEFAULT_PEAK,
                        help="Target int8 peak for auto-scale, 1-127 "
                             "(default %(default)s)")
    parser.add_argument("--fixed-scale", type=float, default=0.0,
                        help="Use a constant multiply factor instead of "
                             "per-buffer peak normalisation (0 = auto/default)")
    parser.add_argument("--status-interval", type=float, default=5.0,
                        help="Seconds between throughput status lines "
                             "(default %(default)s)")
    args = parser.parse_args()

    peak = max(1, min(127, args.peak))
    target_samples = int(args.max_seconds * args.sample_rate) \
        if args.max_seconds > 0 else 0

    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)
    # Let writes to a closed pipe raise BrokenPipeError instead of killing us.
    try:
        signal.signal(signal.SIGPIPE, signal.SIG_IGN)
    except (AttributeError, ValueError):
        pass

    # ---- output: stdout pipe (live TX) or buffered file (capture) ----------
    to_stdout = args.output in ("-", "/dev/stdout")
    out = None
    if to_stdout:
        out = sys.stdout.buffer
    else:
        try:
            out = open(args.output, "wb", buffering=FILE_BUF_BYTES)
        except OSError as exc:
            log("[zmq->hackrf] cannot open output file '%s': %s"
                % (args.output, exc))
            return 2

    log("[zmq->hackrf] starting bridge")
    log("[zmq->hackrf] connecting REQ socket to %s" % args.port)
    log("[zmq->hackrf] sample-rate %.3f MHz, scale=%s, output=%s%s"
        % (args.sample_rate / 1e6,
           ("fixed %.3f" % args.fixed_scale) if args.fixed_scale > 0
           else "auto peak %d" % peak,
           "stdout (pipe)" if to_stdout else args.output,
           (", stop at %.1fs signal" % args.max_seconds)
           if target_samples else ""))

    ctx = zmq.Context()
    sock = make_req_socket(ctx, args.port)
    log("[zmq->hackrf] connected, waiting for srsENB/gNB ...")

    last_status = time.time()
    rc = 0

    while running:
        if target_samples and samples_converted >= target_samples:
            break
        try:
            # With REQ_RELAXED this send is always legal, even if the
            # previous request never got a reply.
            sock.send(REQUEST_PAYLOAD)

            if sock.poll(RECV_TIMEOUT_MS):
                data = sock.recv()

                # A frame must be a whole number of complex64 samples.
                # Skip (and count) anything else instead of crashing.
                if not data or (len(data) % np.dtype(np.complex64).itemsize):
                    bad_frames += 1
                    log("[zmq->hackrf] skipping malformed frame: %d bytes"
                        % len(data))
                    continue

                samples = np.frombuffer(data, dtype=np.complex64)
                out.write(float_to_int8(samples, peak, args.fixed_scale))
                if to_stdout:
                    # Live TX: flush every frame so hackrf_transfer stays
                    # real-time; file mode flushes on the status cadence.
                    out.flush()
                frames_received += 1
                samples_converted += samples.size

                now = time.time()
                if now - last_status >= args.status_interval:
                    if not to_stdout:
                        out.flush()
                    log("[zmq->hackrf] %d frames, %.2fM samples (%.1fs signal)"
                        % (frames_received, samples_converted / 1e6,
                           samples_converted / args.sample_rate))
                    last_status = now
            else:
                # Reply timeout: just resend on the SAME socket next loop
                # (REQ_RELAXED). No close/recreate churn.
                reply_timeouts += 1
                log("[zmq->hackrf] reply timeout #%d, resending request "
                    "(srsENB/gNB up?)" % reply_timeouts)

        except zmq.error.Again:
            # SNDTIMEO fired: peer not draining. Treat like a reply timeout.
            reply_timeouts += 1
            log("[zmq->hackrf] send timed out #%d, retrying" % reply_timeouts)
        except zmq.error.ZMQError as exc:
            if exc.errno == errno.EINTR:
                continue  # signal handled via `running`
            log("[zmq->hackrf] ZMQ error: %s - recreating socket" % exc)
            try:
                sock.close()
            except zmq.error.ZMQError:
                pass
            time.sleep(0.5)
            sock = make_req_socket(ctx, args.port)
        except BrokenPipeError:
            log("[zmq->hackrf] downstream pipe closed (hackrf_transfer gone)")
            break
        except OSError as exc:
            log("[zmq->hackrf] write error: %s" % exc)
            rc = 1
            break

    try:
        out.flush()
    except (BrokenPipeError, OSError):
        pass
    if not to_stdout and out is not None:
        out.close()

    log("[zmq->hackrf] stopped. total %d frames, %.2fM samples (%.1fs signal), "
        "%d reply timeouts, %d malformed frames"
        % (frames_received, samples_converted / 1e6,
           samples_converted / args.sample_rate, reply_timeouts, bad_frames))
    try:
        sock.close()
        ctx.term()
    except zmq.error.ZMQError:
        pass
    return rc


if __name__ == "__main__":
    sys.exit(main())
