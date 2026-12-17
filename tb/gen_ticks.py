#!/usr/bin/env python3
"""
ITCH 5.0 Binary Tick Stream Generator for FPGA Tick-to-Trade Verification.

Outputs big-endian Nasdaq TotalView-ITCH 5.0 messages framed with a 2-byte
big-endian length prefix ([uint16 len][ITCH payload]) for easy ingestion by
the Verilator C++ testbench.

Scenarios:
  - normal  : Realistic L2 lifecycle (Add 'A'/'F', Exec 'E', Cancel 'X',
              Delete 'D', Replace 'U', plus System Event 'S' and wrong-locate
              orders to exercise zero-bubble filtering).
  - crossed : Normal BBO -> deliberate crossed book -> uncross recovery.
  - burst   : High-rate back-to-back stream designed to trip rate limiter.
  - bench   : Large (20,000+ message) synthetic stream for latency & throughput
              benchmarking.
"""

import argparse
import os
import random
import struct
from typing import Dict, List, Tuple


def pack_ts(ns: int) -> bytes:
    """Pack 48-bit big-endian nanosecond timestamp."""
    return ns.to_bytes(6, byteorder="big", signed=False)


def pack_symbol(sym: str) -> bytes:
    return sym.encode("ascii")[:8].ljust(8, b" ")


def msg_system_event(locate: int, ts: int, event_code: bytes = b"O") -> bytes:
    return struct.pack(">cHH6sc", b"S", locate, 0, pack_ts(ts), event_code)


def msg_add(
    locate: int,
    ts: int,
    order_ref: int,
    side: bytes,
    shares: int,
    symbol: str,
    price: int,
    mpid: str | None = None,
) -> bytes:
    base = struct.pack(
        ">cHH6sQcI8sI",
        b"F" if mpid else b"A",
        locate,
        1,
        pack_ts(ts),
        order_ref,
        side,
        shares,
        pack_symbol(symbol),
        price,
    )
    if mpid:
        base += mpid.encode("ascii")[:4].ljust(4, b" ")
    return base


def msg_exec(locate: int, ts: int, order_ref: int, shares: int, match_num: int) -> bytes:
    return struct.pack(
        ">cHH6sQIQ",
        b"E",
        locate,
        1,
        pack_ts(ts),
        order_ref,
        shares,
        match_num,
    )


def msg_cancel(locate: int, ts: int, order_ref: int, canceled_shares: int) -> bytes:
    return struct.pack(
        ">cHH6sQI",
        b"X",
        locate,
        1,
        pack_ts(ts),
        order_ref,
        canceled_shares,
    )


def msg_delete(locate: int, ts: int, order_ref: int) -> bytes:
    return struct.pack(
        ">cHH6sQ",
        b"D",
        locate,
        1,
        pack_ts(ts),
        order_ref,
    )


def msg_replace(
    locate: int,
    ts: int,
    orig_ref: int,
    new_ref: int,
    shares: int,
    price: int,
) -> bytes:
    return struct.pack(
        ">cHH6sQQII",
        b"U",
        locate,
        1,
        pack_ts(ts),
        orig_ref,
        new_ref,
        shares,
        price,
    )


def write_framed_stream(path: str, msgs: List[bytes]) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        for m in msgs:
            f.write(struct.pack(">H", len(m)))
            f.write(m)


def gen_normal(seed: int = 42, locate: int = 1, symbol: str = "AAPL", num_events: int = 600) -> List[bytes]:
    rng = random.Random(seed)
    msgs: List[bytes] = []
    ts = 34_200_000_000_000  # 09:30:00.000 in ns
    next_ref = 1000
    match_num = 50000
    active: Dict[int, Tuple[bytes, int, int]] = {}  # ref -> (side, price, qty)

    # Start of trading system event (ignored by parser without bubbles)
    msgs.append(msg_system_event(0, ts, b"Q"))
    ts += 1000

    # Seed 5 bid levels and 5 ask levels around $150.0000 (1,500,000)
    mid = 1_500_000
    for i in range(5):
        bid_px = mid - (i + 1) * 100
        ask_px = mid + (i + 1) * 100
        for _ in range(2):
            qty = rng.choice([100, 200, 300, 500])
            mpid = "NSDQ" if rng.random() < 0.25 else None
            msgs.append(msg_add(locate, ts, next_ref, b"B", qty, symbol, bid_px, mpid))
            active[next_ref] = (b"B", bid_px, qty)
            next_ref += 1
            ts += 250

            qty = rng.choice([100, 200, 300, 500])
            mpid = "ARCA" if rng.random() < 0.25 else None
            msgs.append(msg_add(locate, ts, next_ref, b"S", qty, symbol, ask_px, mpid))
            active[next_ref] = (b"S", ask_px, qty)
            next_ref += 1
            ts += 250

    for step in range(num_events):
        ts += rng.randint(100, 2000)

        # Periodically inject another stock_locate (ignored by locate filter)
        if step % 25 == 0:
            msgs.append(msg_add(locate + 7, ts, 900_000 + step, b"B", 100, "MSFT", 4_000_000))
            continue

        best_bid = max((p for s, p, _ in active.values() if s == b"B"), default=mid - 500)
        best_ask = min((p for s, p, _ in active.values() if s == b"S"), default=mid + 500)
        if best_bid >= best_ask:
            best_bid = mid - 200
            best_ask = mid + 200

        op = rng.choices(["A", "E", "X", "D", "U"], weights=[35, 20, 15, 15, 15])[0]
        if len(active) < 8:
            op = "A"

        if op == "A":
            side = rng.choice([b"B", b"S"])
            if side == b"B":
                # Keep uncrossed in normal mode
                px = best_ask - rng.randint(1, 6) * 100
            else:
                px = best_bid + rng.randint(1, 6) * 100
            qty = rng.choice([50, 100, 200, 400])
            mpid = "EDGX" if rng.random() < 0.2 else None
            msgs.append(msg_add(locate, ts, next_ref, side, qty, symbol, px, mpid))
            active[next_ref] = (side, px, qty)
            next_ref += 1

        elif op == "E":
            ref = rng.choice(list(active.keys()))
            side, px, qty = active[ref]
            exec_qty = qty if rng.random() < 0.5 or qty <= 50 else qty // 2
            msgs.append(msg_exec(locate, ts, ref, exec_qty, match_num))
            match_num += 1
            if exec_qty >= qty:
                del active[ref]
            else:
                active[ref] = (side, px, qty - exec_qty)

        elif op == "X":
            ref = rng.choice(list(active.keys()))
            side, px, qty = active[ref]
            cancel_qty = qty if rng.random() < 0.4 or qty <= 50 else qty // 2
            msgs.append(msg_cancel(locate, ts, ref, cancel_qty))
            if cancel_qty >= qty:
                del active[ref]
            else:
                active[ref] = (side, px, qty - cancel_qty)

        elif op == "D":
            ref = rng.choice(list(active.keys()))
            msgs.append(msg_delete(locate, ts, ref))
            del active[ref]

        elif op == "U":
            ref = rng.choice(list(active.keys()))
            side, old_px, _ = active[ref]
            if side == b"B":
                new_px = min(best_ask - 100, max(100_000, old_px + rng.choice([-100, 0, 100])))
            else:
                new_px = max(best_bid + 100, old_px + rng.choice([-100, 0, 100]))
            new_qty = rng.choice([100, 200, 300])
            msgs.append(msg_replace(locate, ts, ref, next_ref, new_qty, new_px))
            del active[ref]
            active[next_ref] = (side, new_px, new_qty)
            next_ref += 1

    return msgs


def gen_crossed(locate: int = 1, symbol: str = "AAPL") -> List[bytes]:
    msgs: List[bytes] = []
    ts = 34_200_000_000_000
    # 1. Establish normal BBO: Bid 150.00 (1,500,000), Ask 150.04 (1,500,400)
    msgs.append(msg_add(locate, ts + 100, 1, b"B", 200, symbol, 1_500_000))
    msgs.append(msg_add(locate, ts + 200, 2, b"S", 200, symbol, 1_500_400))
    # 2. Tighten BBO: Bid 150.01, Ask 150.03
    msgs.append(msg_add(locate, ts + 300, 3, b"B", 150, symbol, 1_500_100))
    msgs.append(msg_add(locate, ts + 400, 4, b"S", 150, symbol, 1_500_300))
    # 3. Cross book: Bid 150.05 >= Ask 150.03 (must suppress quoting!)
    msgs.append(msg_add(locate, ts + 500, 5, b"B", 100, symbol, 1_500_500))
    # 4. Update deeper level while still crossed (still must suppress!)
    msgs.append(msg_add(locate, ts + 600, 6, b"S", 300, symbol, 1_500_600))
    # 5. Locked book (Bid 150.03 == Ask 150.03 via Delete + Replace)
    msgs.append(msg_delete(locate, ts + 700, 5))
    msgs.append(msg_replace(locate, ts + 800, 3, 7, 150, 1_500_300))
    # 6. Uncross book: Delete locked bid 7 -> BBO returns to 150.00 / 150.03 -> resumes quoting!
    msgs.append(msg_delete(locate, ts + 900, 7))
    # 7. Move Ask up to 150.05 -> emits updated quotes
    msgs.append(msg_delete(locate, ts + 1000, 4))
    msgs.append(msg_add(locate, ts + 1100, 8, b"S", 250, symbol, 1_500_500))
    return msgs


def gen_burst(locate: int = 1, symbol: str = "AAPL") -> List[bytes]:
    """Generate rapid BBO price oscillations to trigger rate limiter & risk gate."""
    msgs: List[bytes] = []
    ts = 34_200_000_000_000
    # Seed initial ask at 150.10 and bid at 149.90
    msgs.append(msg_add(locate, ts, 1, b"S", 500, symbol, 1_501_000))
    msgs.append(msg_add(locate, ts + 50, 2, b"B", 500, symbol, 1_499_000))
    cur_ref = 2
    for i in range(40):
        ts += 100
        new_bid_px = 1_499_100 + (i % 8) * 100
        new_ref = cur_ref + 1
        msgs.append(msg_replace(locate, ts, cur_ref, new_ref, 300, new_bid_px))
        cur_ref = new_ref
    return msgs


def gen_fuzz(seed: int = 9001, locate: int = 1, symbol: str = "AAPL", num_events: int = 2000) -> List[bytes]:
    """Generate constrained-random stress stream with collisions, unknown refs, and crosses."""
    rng = random.Random(seed)
    msgs: List[bytes] = []
    ts = 34_200_000_000_000
    next_ref = 1
    match_num = 90000
    active: Dict[int, Tuple[bytes, int, int]] = {}
    mid = 1_500_000

    for step in range(num_events):
        ts += rng.randint(10, 500)
        # Inject unknown-order deletes/cancels 5% of the time to test miss safety
        if step % 20 == 0 and step > 0:
            msgs.append(msg_delete(locate, ts, 99_999_000 + step))
            continue

        # Inject deliberate hash-colliding order_refs (set 0: (k << 9) | k) periodically
        if len(active) < 10 or rng.random() < 0.35:
            side = rng.choice([b"B", b"S"])
            if rng.random() < 0.10:
                offset = rng.randint(-2, 2) * 100 # Occasional cross
            else:
                offset = rng.randint(1, 5) * 100  # Normal uncrossed spread
            px = (mid - offset) if side == b"B" else (mid + offset)
            qty = rng.choice([25, 50, 100, 250])
            if step % 7 == 0:
                ref = (static_cast_k := (next_ref & 0x3F))
                ref = (static_cast_k << 9) | static_cast_k
                if ref in active or ref == 0:
                    ref = next_ref
            else:
                ref = next_ref
            next_ref += 1
            msgs.append(msg_add(locate, ts, ref, side, qty, symbol, px))
            active[ref] = (side, px, qty)
        else:
            ref = rng.choice(list(active.keys()))
            side, px, qty = active[ref]
            op = rng.choices(["E", "X", "D", "U"], weights=[25, 25, 25, 25])[0]
            if op == "E":
                eq = qty if rng.random() < 0.5 else max(1, qty // 2)
                msgs.append(msg_exec(locate, ts, ref, eq, match_num))
                match_num += 1
                if eq >= qty:
                    del active[ref]
                else:
                    active[ref] = (side, px, qty - eq)
            elif op == "X":
                cq = qty if rng.random() < 0.5 else max(1, qty // 2)
                msgs.append(msg_cancel(locate, ts, ref, cq))
                if cq >= qty:
                    del active[ref]
                else:
                    active[ref] = (side, px, qty - cq)
            elif op == "D":
                msgs.append(msg_delete(locate, ts, ref))
                del active[ref]
            else:
                new_ref = next_ref
                next_ref += 1
                new_px = max(100_000, px + rng.choice([-200, -100, 0, 100, 200]))
                new_qty = rng.choice([50, 100, 150])
                msgs.append(msg_replace(locate, ts, ref, new_ref, new_qty, new_px))
                del active[ref]
                active[new_ref] = (side, new_px, new_qty)
    return msgs


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate ITCH 5.0 binary tick streams.")
    parser.add_argument(
        "--out-dir",
        default="tb/vectors",
        help="Output directory for generated .itch files (default: tb/vectors)",
    )
    parser.add_argument(
        "--scenario",
        choices=["all", "normal", "crossed", "burst", "bench", "fuzz"],
        default="all",
        help="Which scenario stream(s) to generate",
    )
    parser.add_argument("--bench-count", type=int, default=10000, help="Messages for bench stream")
    args = parser.parse_args()

    if args.scenario in ("all", "normal"):
        p = os.path.join(args.out_dir, "normal.itch")
        msgs = gen_normal(seed=42, num_events=800)
        write_framed_stream(p, msgs)
        print(f"Generated {p} ({len(msgs)} messages)")

    if args.scenario in ("all", "crossed"):
        p = os.path.join(args.out_dir, "crossed.itch")
        msgs = gen_crossed()
        write_framed_stream(p, msgs)
        print(f"Generated {p} ({len(msgs)} messages)")

    if args.scenario in ("all", "burst"):
        p = os.path.join(args.out_dir, "burst.itch")
        msgs = gen_burst()
        write_framed_stream(p, msgs)
        print(f"Generated {p} ({len(msgs)} messages)")

    if args.scenario in ("all", "bench"):
        p = os.path.join(args.out_dir, "bench.itch")
        msgs = gen_normal(seed=1337, num_events=args.bench_count)
        write_framed_stream(p, msgs)
        print(f"Generated {p} ({len(msgs)} messages)")

    if args.scenario in ("all", "fuzz"):
        p = os.path.join(args.out_dir, "fuzz.itch")
        msgs = gen_fuzz(seed=9001, num_events=2000)
        write_framed_stream(p, msgs)
        print(f"Generated {p} ({len(msgs)} messages)")


if __name__ == "__main__":
    main()
