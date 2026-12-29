#!/usr/bin/env python3
"""Raw L2 nonce probe for the emulated igb PF wire.

Runs in the guest bound to the sidecar NIC that shares the isolated
two-port bridge with the emulated igb PF TAP. Sends untagged IPv4/UDP
frames carrying nonce payloads to the VF MAC and expects every frame to
be reflected back by the DPDK testpmd macswap-mode consumer on the other
end of the PF TAP (macswap swaps the Ethernet addresses, so the reply is
addressed to us and lands as PACKET_HOST; outgoing clones of our own
frames are ignored). A directional exchange passes only when every sent
frame is received back with its payload intact.

  usage: native-wire-probe.py --iface eth2 --dst-mac 52:54:00:.. \
         --count 50 [--port 45678] [--report path]
"""
import argparse
import hashlib
import json
import os
import socket
import struct
import sys
import time


def checksum(data: bytes) -> int:
    if len(data) % 2:
        data += b"\0"
    s = 0
    for i in range(0, len(data), 2):
        s += (data[i] << 8) + data[i + 1]
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return (~s) & 0xFFFF


def build_frame(dst_mac: bytes, src_mac: bytes, src_ip: str, dst_ip: str,
                sport: int, dport: int, payload: bytes) -> bytes:
    udp = struct.pack("!HHHH", sport, dport, 8 + len(payload), 0) + payload
    total = 20 + len(udp)
    ip = struct.pack(
        "!BBHHHBBH4s4s", 0x45, 0, total, 0, 0, 64, 17, 0,
        socket.inet_aton(src_ip), socket.inet_aton(dst_ip))
    ip = ip[:10] + struct.pack("!H", checksum(ip)) + ip[12:]
    frame = dst_mac + src_mac + struct.pack("!H", 0x0800) + ip + udp
    return frame


def parse_dst(frame: bytes):
    if len(frame) < 14:
        return None
    ethertype = struct.unpack("!H", frame[12:14])[0]
    if ethertype != 0x0800 or len(frame) < 34:
        return None
    ihl = (frame[14] & 0x0F) * 4
    if frame[23] != 17:
        return None
    udp_off = 14 + ihl
    if len(frame) < udp_off + 8:
        return None
    sport, dport, plen = struct.unpack("!HHH", frame[udp_off:udp_off + 6])
    payload = frame[udp_off + 8:udp_off + 8 + max(0, plen - 8)]
    return payload


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--iface", required=True)
    p.add_argument("--dst-mac", required=True)
    p.add_argument("--count", type=int, default=50)
    p.add_argument("--port", type=int, default=45678)
    p.add_argument("--timeout", type=float, default=2.0)
    p.add_argument("--report")
    args = p.parse_args()

    dst = bytes.fromhex(args.dst_mac.replace(":", ""))
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(3))
    s.bind((args.iface, 0))
    s.settimeout(0.1)

    src_ip, dst_ip = "192.168.200.50", "192.168.200.60"
    sport, dport = args.port, args.port + 1
    tag = os.urandom(8).hex()
    tag_prefix = ("%s " % tag).encode("utf-8")

    # Discover our own source MAC for the reflected dst.
    with open("/sys/class/net/%s/address" % args.iface) as f:
        src = bytes.fromhex(f.read().strip().replace(":", ""))

    def reply_of(frame: bytes, expect: bytes):
        # addr[2] is the packet type: 0 == PACKET_HOST (delivered to us).
        # Outgoing clones of our own frames (PACKET_OUTGOING) are not replies.
        # Returns True (echo), False (foreign traffic) or None (ignore):
        # duplicates of earlier payloads are the host bridge settling MAC
        # learning and must not fail the exchange.
        _, _, pkttype, _, _ = frame[1]
        if pkttype != 0:
            return None
        payload = parse_dst(frame[0])
        if payload is None:
            return None
        if payload == expect:
            return True
        if payload.startswith(tag_prefix):
            return None
        return False

    sent = received = 0
    mismatched = 0
    tx_bytes = rx_bytes = 0
    start = time.time()
    for i in range(args.count):
        body = ("%s %06d " % (tag, i)).encode("utf-8")
        body += b"Z" * (200 - len(body))
        frame = build_frame(dst, src, src_ip, dst_ip, sport, dport, body)
        s.send(frame)
        sent += 1
        tx_bytes += len(frame)
        deadline = time.time() + args.timeout
        answered = False
        while time.time() < deadline:
            try:
                got = s.recvfrom(65535)
            except socket.timeout:
                continue
            kind = reply_of(got, body)
            if kind is True:
                received += 1
                rx_bytes += len(got[0])
                answered = True
                break
            if kind is False:
                mismatched += 1
        if not answered and i == args.count - 1:
            deadline = time.time() + args.timeout
            while time.time() < deadline:
                try:
                    got = s.recvfrom(65535)
                except socket.timeout:
                    break
                kind = reply_of(got, body)
                if kind is True:
                    received += 1
                    rx_bytes += len(got[0])
                    break
                if kind is False:
                    mismatched += 1
        time.sleep(0.02)
    s.close()
    report = {
        "mode": "native-wire",
        "iface": args.iface,
        "dst_mac": args.dst_mac,
        "sent": sent,
        "received": received,
        "loss": sent - received,
        "mismatched": mismatched,
        "tx_bytes": tx_bytes,
        "rx_bytes": rx_bytes,
        "elapsed": round(time.time() - start, 2),
        "tag": tag,
    }
    if args.report:
        with open(args.report, "w") as f:
            json.dump(report, f)
    print(json.dumps(report))
    return 0 if report["loss"] == 0 and mismatched == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
