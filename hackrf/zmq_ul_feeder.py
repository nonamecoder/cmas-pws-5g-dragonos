#!/usr/bin/env python3
"""Null-uplink feeder for the OCUDU ZMQ radio (no RF hardware needed).

Shipped tool, not a test helper: bin/cmas5g-common (cmas_start_ul_feeder)
launches this automatically whenever the generated gNB config carries a zmq
rx_port, before the gNB starts, and cmas_stop_gnb kills it via its pidfile.

OCUDU's zmq device is full-duplex and both ports live on the gNB:

  * tx_port (default tcp://127.0.0.1:2000): gNB is a REP server; each 1-byte
    request is answered with one buffer of downlink complex64 baseband
    (this is what hackrf/zmq_to_hackrf_pipe.py consumes).
  * rx_port (default tcp://127.0.0.1:2001): gNB is a REQ *client*; it sends a
    1-byte request and expects a REP server to answer with one buffer of
    *uplink* complex64 baseband (see lib/radio/zmq/radio_zmq_rx_channel.cpp).

With nothing serving rx_port the lower PHY blocks in receive()
("Waiting for reading samples. Completed 0 of 11520 samples.") and the
downlink stalls after a couple of frames.  A *fast* feeder is just as bad:
the rx channel free-runs, overruns its circular buffer, and the gNB drowns
in "Real-time failure in RF: overflow" warnings (~0.6 GB of log in 3 min
measured on DragonOS) while the TX path starves.  A real SDR delivers
uplink samples at the sample-rate clock, so this feeder does the same:
every request is answered with all-zero complex64 samples (silent uplink,
no UE), paced in real time at the configured sample rate.

Usage:
  zmq_ul_feeder.py [-p tcp://127.0.0.1:2001] [-s 11.52e6] [--samples 11520]

Run inside the gNB network namespace (it owns 127.0.0.1:2000/2001):
  ip netns exec n3ns python3 hackrf/zmq_ul_feeder.py
"""

import argparse
import signal
import sys
import time

import zmq

RECV_TIMEOUT_MS = 1000
# If the reply schedule falls more than this far behind (scheduling hiccup),
# resync instead of burst-catching-up - bursts are exactly what overruns the
# gNB rx circular buffer.
RESYNC_S = 0.05

running = True


def _stop(_sig, _frame):
    global running
    running = False


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Real-time-paced null-uplink REP feeder for OCUDU zmq rx_port")
    parser.add_argument("-p", "--port", default="tcp://127.0.0.1:2001",
                        help="address to BIND as REP server (default %(default)s)")
    parser.add_argument("-s", "--sample-rate", type=float, default=11.52e6,
                        help="nominal UL sample rate in Hz (default %(default)s)")
    parser.add_argument("--samples", type=int, default=11520,
                        help="complex64 zero samples per reply "
                             "(default 11520 = 1 ms @ 11.52 Msps)")
    parser.add_argument("--status-interval", type=float, default=5.0)
    args = parser.parse_args()

    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)

    payload = b"\x00" * (args.samples * 8)  # complex64 = 8 bytes
    period = args.samples / args.sample_rate

    ctx = zmq.Context()
    sock = ctx.socket(zmq.REP)
    sock.setsockopt(zmq.LINGER, 0)
    sock.setsockopt(zmq.RCVTIMEO, RECV_TIMEOUT_MS)
    try:
        sock.bind(args.port)
    except zmq.error.ZMQError as exc:
        sys.stderr.write(f"[ul-feeder] cannot bind {args.port}: {exc}\n")
        return 2

    sys.stderr.write(f"[ul-feeder] serving {args.samples} zero samples/reply on {args.port}, "
                     f"paced at {args.sample_rate / 1e6:.2f} Msps ({period * 1e3:.2f} ms/reply)\n")
    sys.stderr.flush()

    replies = 0
    last_status = time.monotonic()
    next_t = time.monotonic()
    while running:
        got_request = False
        try:
            sock.recv()  # 1-byte dummy request; content irrelevant
            got_request = True
        except zmq.error.Again:
            pass
        except zmq.error.ZMQError:
            break
        if got_request:
            try:
                sock.send(payload)
            except zmq.error.ZMQError:
                break
            replies += 1

            # pace: one reply per `period` seconds of wall time
            next_t += period
            now = time.monotonic()
            if next_t > now:
                time.sleep(next_t - now)
            elif now - next_t > RESYNC_S:
                next_t = now  # fell behind: resync, never burst-catch-up

        now = time.monotonic()
        if now - last_status >= args.status_interval:
            sys.stderr.write(f"[ul-feeder] {replies} replies "
                             f"({replies * args.samples / 1e6:.2f}M UL zero samples)\n")
            sys.stderr.flush()
            last_status = now

    sys.stderr.write(f"[ul-feeder] stopped after {replies} replies\n")
    sys.stderr.flush()
    sock.close(0)
    ctx.term()
    return 0


if __name__ == "__main__":
    sys.exit(main())
