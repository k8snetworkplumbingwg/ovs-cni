#!/usr/bin/env python3
"""UDP nonce traffic endpoint for the QEMU functional suite.

Listener mode: binds <port> and echoes every datagram back to its sender,
recording every seen payload.

Driver mode: sends <count> datagrams with nonce payloads to <target>:<port>,
verifies every echo carries the original nonce back, and reports JSON:
  {"sent":N,"received":N,"loss":N,"rx_bytes":..,"tx_bytes":..,
   "mismatched":M,"mismatch_examples":[..]}
A directional exchange passes only when loss == 0 and mismatched == 0.
"""
import argparse
import hashlib
import json
import os
import signal
import socket
import sys
import time


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--listen", type=int)
    p.add_argument("--target")
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--count", type=int, default=25)
    p.add_argument("--size", type=int, default=256)
    p.add_argument("--interval", type=float, default=0.05)
    p.add_argument("--timeout", type=float, default=5.0)
    p.add_argument("--report")
    args = p.parse_args()

    if args.listen:
        return listen(args)

    if not args.target:
        print("--target is required when not listening", file=sys.stderr)
        return 2
    return drive(args)


def listen(args) -> int:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("0.0.0.0", args.listen))
    s.settimeout(1.0)
    seen = []
    deadline = time.time() + 3600
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        while time.time() < deadline:
            try:
                data, addr = s.recvfrom(65535)
                s.sendto(data, addr)
                seen.append(
                    {
                        "from": addr[0],
                        "len": len(data),
                        "sha": hashlib.sha256(data).hexdigest()[:16],
                    }
                )
            except socket.timeout:
                continue
    except KeyboardInterrupt:
        pass
    finally:
        s.close()
        if args.report:
            with open(args.report, "w") as f:
                json.dump({"mode": "listener", "echoed": seen}, f)
    return 0


def drive(args) -> int:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(0.2)
    payloads = []
    sent = received = 0
    mismatched = 0
    mismatch_examples = []
    tx_bytes = rx_bytes = 0
    tag = os.urandom(8).hex()
    tag_prefix = ("%s " % tag).encode("utf-8")
    for i in range(args.count):
        body = ("%s %06d " % (tag, i)).encode("utf-8")
        body += b"O" * max(0, args.size - len(body))
        payloads.append(body)
    for i, body in enumerate(payloads):
        s.sendto(body, (args.target, args.port))
        sent += 1
        tx_bytes += len(body)
        got = None
        deadline = time.time() + args.timeout
        # Wait for the exact echo of this payload; duplicates of earlier
        # payloads (same run tag) are ignored, only foreign traffic counts
        # as a mismatch.
        while time.time() < deadline:
            try:
                data, addr = s.recvfrom(65535)
            except socket.timeout:
                continue
            if data == body:
                got = data
                received += 1
                rx_bytes += len(data)
                break
            if data.startswith(tag_prefix):
                continue
            mismatched += 1
            if len(mismatch_examples) < 3:
                mismatch_examples.append(data[:64].decode("utf-8", "replace"))
        if got is None and i == args.count - 1:
            # one last patient drain for stragglers
            deadline = time.time() + args.timeout
            while time.time() < deadline:
                try:
                    data, addr = s.recvfrom(65535)
                except socket.timeout:
                    break
                if data == body:
                    received += 1
                    rx_bytes += len(data)
                    break
                if not data.startswith(tag_prefix):
                    mismatched += 1
        time.sleep(args.interval)
    s.close()
    report = {
        "mode": "driver",
        "target": args.target,
        "port": args.port,
        "sent": sent,
        "received": received,
        "loss": sent - received,
        "mismatched": mismatched,
        "mismatch_examples": mismatch_examples,
        "tx_bytes": tx_bytes,
        "rx_bytes": rx_bytes,
    }
    if args.report:
        with open(args.report, "w") as f:
            json.dump(report, f)
    print(json.dumps(report))
    return 0 if report["loss"] == 0 and mismatched == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
