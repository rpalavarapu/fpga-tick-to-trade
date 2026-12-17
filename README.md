# Low-Latency FPGA Tick-to-Trade (T2T) Engine

A deterministic, zero-floating-point, pipelined **Market-Making Tick-to-Trade Engine** in **SystemVerilog**, verified against a cycle-accurate **C++17 Golden Model** using **Verilator**.

Designed for ultra-low-latency electronic trading (HFT/Quant) workflows, the engine ingests a 64-bit streaming **Nasdaq TotalView-ITCH 5.0** market data feed (`valid`/`ready`/`keep`/`last`), maintains a hardware **Top-5 L2 Order Book** with an $O(1)$ set-associative **Order-ID table**, computes **fixed-point inventory-skewed quotes**, enforces hard **pre-trade risk checks**, and serializes **Nasdaq OUCH 5.0 Enter Order** frames.

---

## Architecture

```text
                       +-------------------+
                       |  Fill / Position  |
                       |  Feedback (Net)   |
                       +---------+---------+
                                 |
                                 v  signed 32-bit net_position
+---------------+      +---------+---------+      +---------------+      +---------------+      +---------------+
| 64-bit ITCH   |      |                   |      |               |      |               |      | 64-bit OUCH   |
| 5.0 Stream    +----->|   itch_parser.sv  +----->| order_book.sv +----->| mm_strategy.sv+----->|  risk_gate.sv +----->
| (valid/ready) |      | Zero-Bubble FSM   |      | Top-5 L2 +    |      | Fixed-Point   |      | Hard Pre-Trade|
|               |      | (A,F,E,X,D,U)     |      | 4-Way Hash CAM|      | Q8.8 Skew     |      | + Serializer  |
+---------------+      +-------------------+      +---------------+      +---------------+      +---------------+
```

### Pipeline Stages

1. **`itch_parser.sv` — Zero-Bubble 64-bit Streaming Parser**
   - Decodes big-endian Nasdaq ITCH 5.0 packets on a 64-bit streaming bus (`in_data[63:56]` = beat byte 0):
     - **Add Order** (`'A'` 36B, `'F'` 40B)
     - **Order Executed** (`'E'` 31B)
     - **Order Cancel** (`'X'` 23B)
     - **Order Delete** (`'D'` 19B)
     - **Order Replace** (`'U'` 35B)
   - Issues a **speculative cut-through prefetch** (`prefetch_valid`, `prefetch_order_ref`) on Beat 2 as soon as `order_ref` arrives, overlapping hash-table lookup with tail beats (`A`, `F`, `E`, `U`).
   - Filters by configurable `cfg_stock_locate` and drains unsupported message types (`'S'`, `'R'`, etc.) with **zero idle bubbles** between back-to-back packets.

2. **`order_book.sv` — Hardware Top-5 L2 Book + Order-ID Hash Table + Victim CAM**
   - **4-Way Set-Associative Order-ID Table** (default 512 sets × 4 ways = 2,048 active orders) using an XOR-folded 64-bit hash, backed by a **16-entry fully-associative Victim CAM** for collision-free overflow handling.
   - **Parallel-Sorted L2 Price Levels** (internal depth 32 levels/side, Top-5 exposed downstream) supporting single-cycle level insertion, aggregation, reduction, and shift-compaction.
   - Deterministic latency: **1 clock cycle** with cut-through prefetch (`A`/`F`/`E`), **2 clock cycles** for `D`/`X`/`Replace`.

3. **`mm_strategy.sv` — Fixed-Point Market-Making & L2 OBI Alpha Engine**
   - **Zero floating-point, 0-cycle combinational Bid fast-path** into `risk_gate` (delivering **3-cycle / 9.60 ns @ 312.5 MHz** total Tick-to-Trade).
   - **Fixed-Point Inventory Skew + L2 Order Book Imbalance (OBI) Alpha** (32-entry reciprocal LUT, zero dividers):
     $$\text{mid} = \lfloor (\text{best\_bid} + \text{best\_ask}) / 2 \rfloor$$
     $$\text{inv\_skew} = (\text{net\_position} \times \text{cfg\_skew\_q8}) \ggg 8, \quad \text{obi\_skew} = (\text{OBI}_{q8} \times \text{cfg\_obi\_weight\_q8}) \ggg 8$$
     $$\text{quote\_bid} = \text{mid} - \text{half\_spread} - \text{inv\_skew} + \text{obi\_skew}, \quad \text{quote\_ask} = \text{mid} + \text{half\_spread} - \text{inv\_skew} + \text{obi\_skew}$$
   - Suppresses quoting on one-sided, locked, or crossed books (`best_bid >= best_ask`), resets quote-dedup state while crossed, and resumes immediately upon uncrossing.

4. **`risk_gate.sv` — Hard Pre-Trade Risk Gate & OUCH 5.0 Serializer**
   - Evaluates 4 deterministic hardware checks in **1 clock cycle** before releasing any order:
     1. **Latching Kill-Switch** (`cfg_kill_switch` / `cfg_kill_clear`)
     2. **Max Order Size** (`0 < qty <= cfg_max_order_size`)
     3. **Projected Max Position** (blocks risk-increasing orders beyond `±cfg_max_position` while permitting risk-reducing quotes)
     4. **Exact Cycle-Accurate Sliding-Window Rate Limiter** (32-deep circular timestamp ring buffer checking `(cycle_cnt - ts_ring[ptr - K]) < cfg_window_cycles` in $O(1)$)
   - Serializes approved orders into 36-byte **OUCH 5.0 Enter Order** (`'O'`) packets across five 64-bit streaming beats (`m_ouch_data`, `m_ouch_keep`, `m_ouch_last`).

5. **`moldudp64_rx.sv` — 64-bit Streaming MoldUDP64 UDP Depacketizer**
   - Strips the 20-byte Nasdaq MoldUDP64 header, detects sequence gaps (`stat_mold_seq_gaps`), decodes 2-byte big-endian message lengths, and barrel-aligns unaligned multi-message UDP datagrams onto the 64-bit ITCH 5.0 stream.

6. **`t2t_csr.sv` & `t2t_soc_top.sv` — AXI4-Lite Control Plane & HW Timestamping**
   - Exposes all runtime strategy, risk, and MoldUDP64 mux controls (`0x00..0x34`) and read-only telemetry (`0x40..0x7C`) over a 32-bit AXI4-Lite slave interface.
   - Includes a cycle-accurate hardware ingress-to-egress timestamping engine (`hw_last_t2t_cycles`, `hw_min_t2t_cycles`, `hw_max_t2t_cycles`).

---

## Latency & Throughput Summary

Measured in **Verilator 5.054** (`make bench`) over **10,021 ITCH 5.0 messages** (**42,398 input beats / 309,177 bytes**, **910 OUCH 5.0 orders emitted**) driven back-to-back with zero idle gaps:

| Metric | Clock Cycles | @ 250.0 MHz (4.0 ns) | @ 312.5 MHz (3.2 ns) |
| :--- | :---: | :---: | :---: |
| **Parser Latency** (`in_last` → `parsed_valid`, 0-cyc cut-through) | **0 cyc** | **0.00 ns** | **0.00 ns** |
| **Order Book Update** (`Add`/`Exec` cut-through) | **1 cyc** | **4.00 ns** | **3.20 ns** |
| **Order Book Update** (`Delete`/`Cancel`/`Replace`) | 2 cyc | 8.00 ns | 6.40 ns |
| **MM Strategy + Risk Gate** (fused fast-path to OUCH Beat 0) | **1 cyc** | **4.00 ns** | **3.20 ns** |
| **First-Quote T2T Latency (Min / P50)** | **2 / 3 cyc** | **8.00 / 12.00 ns** | **6.40 / 9.60 ns** |
| **First-Quote T2T Latency (Mean / StdDev)** | **3.51 / 2.58 cyc** | **14.04 / 10.32 ns** | **11.23 / 8.25 ns** |
| **First-Quote T2T Latency (P99 / P99.9 / Max)** | 14 / 16 / 18 cyc | 56.00 / 64.00 / 72.00 ns | 44.80 / 51.20 / 57.60 ns |
| **Sustained Throughput** (`bench.itch`, zero-bubble) | 8 B/cyc | 14.58 Gbps / 59.09 MMPS | **18.23 Gbps / 73.86 MMPS** |
| **Projected 25G Board Wire-to-Wire** (+105 ns PCS/MAC) | — | — | **111.40 ns (Min) / 114.60 ns (P50) / 149.80 ns (P99)** |

<details>
<summary>Full Quant-Standard Benchmark Profile (<code>make bench</code>)</summary>

```text
Messages / Beats / Bytes : 10021 msgs | 42398 beats | 309177 bytes
OUCH Orders Emitted      : 910 (455 quote-pair reactions)
Sustained @ 312.5 MHz    : 18.23 Gbps | 73.86 MMPS (zero-bubble line rate)
First-Quote T2T (Cycles) : min=2 p50=3 avg=3.51 p90=8 p95=8 p99=14 p99.9=16 max=18
Jitter (StdDev / P99-P50): 2.58 cyc (8.25 ns) | tail=11 cyc (35.20 ns)

Per-Opcode First-Quote T2T Breakdown (@ 312.5 MHz):
  ITCH 'A' : n=208 | min=2 cyc (6.40 ns) | p50=2 cyc | avg=3.63 cyc | p99=14 cyc
  ITCH 'E' : n= 73 | min=2 cyc (6.40 ns) | p50=2 cyc | avg=2.79 cyc | p99= 9 cyc
  ITCH 'X' : n= 43 | min=3 cyc (9.60 ns) | p50=3 cyc | avg=3.88 cyc | p99=16 cyc
  ITCH 'D' : n= 82 | min=3 cyc (9.60 ns) | p50=3 cyc | avg=3.72 cyc | p99=10 cyc
  ITCH 'U' : n= 49 | min=3 cyc (9.60 ns) | p50=3 cyc | avg=3.39 cyc | p99= 7 cyc
```

</details>

*Note: P99/Max reflects queueing behind serialization of a preceding 5-beat OUCH Enter Order frame when consecutive ticks both trigger BBO updates.*

---

## Verification Summary

All RTL modules lint cleanly under `verilator --lint-only -Wall` with **0 warnings** and are verified bit-for-bit against the C++17 golden model (`tb/cpp_ref/golden_book.hpp`) in `tb/sim_main.cpp`:

| Test Case | Coverage | Result |
| :--- | :--- | :---: |
| **Test 1: Normal ITCH Lifecycle** | 821 msgs (`A`, `F`, `E`, `X`, `D`, `U`, `S`, locate filtering) -> 788 book snapshots, 82 OUCH orders | **PASS** |
| **Test 2: Crossed-Book Guard** | Verifies quote suppression on crossed/locked BBO and clean resumption on uncross | **PASS** |
| **Test 3: Inventory Skew** | Long (`+100`) and short (`-200`) fills via `fill_valid`; bit-exact Q8.8 skewed prices | **PASS** |
| **Test 4a: Max Order Size Gate** | Rejects orders exceeding `cfg_max_order_size` (`stat_rejected_size = 82`) | **PASS** |
| **Test 4b: Max Position Gate** | Blocks risk-increasing Bid (`41` rejected) while passing risk-reducing Ask (`41` passed) | **PASS** |
| **Test 4c: Sliding-Window Rate Limiter** | Enforces max 4 orders / 200 cycles across rapid BBO burst (`8` passed, `74` rate-rejected) | **PASS** |
| **Test 4d: Kill-Switch Latch & Clear** | Latches on `cfg_kill_switch`, blocks all quotes (`82` rejected), clears on `cfg_kill_clear` | **PASS** |
| **Test 5: Random OUCH Backpressure** | Pseudo-random `m_ouch_ready` stalls across 821 ITCH messages with zero dropped beats | **PASS** |
| **Test 6: Hash-Collision Victim CAM** | Forces 8 orders into set 0 (`4` Victim CAM spills, `8` cut-through hits, `0` drops) | **PASS** |
| **Test 7: AXI4-Lite CSR & HW Timestamping** | Verifies runtime CSR reads/writes & hardware latency registers (`hw_min=2 cyc`, `hw_max=8 cyc`) | **PASS** |
| **Test 8: MoldUDP64 Multi-Message UDP RX** | Unaligned multi-message UDP depacketizer + sequence gap detection (`11` msgs, `1` gap) | **PASS** |
| **Test 9: Constrained-Random Stress Fuzz** | 2,000-msg fuzz (hash collisions, unknown refs, crosses, random OUCH backpressure + SVA `--assert`) | **PASS** |
| **Test 10: L2 OBI Micro-Price Alpha** | Zero-divider reciprocal-LUT OBI skew (`weight=512`, `312` OUCH orders) bit-exact vs C++ reference | **PASS** |

---

## Repository Structure

```text
fpga-tick-to-trade/
├── rtl/
│   ├── pkg/
│   │   ├── itch_pkg.sv       # ITCH 5.0 opcodes, lengths, and packed structs
│   │   └── ouch_pkg.sv       # OUCH 5.0 Enter Order wire structs & risk codes
│   ├── itch_parser.sv        # Zero-bubble 64-bit ITCH 5.0 streaming parser
│   ├── order_book.sv         # Top-5 L2 sorted bid/ask book + 4-way Order-ID table
│   ├── mm_strategy.sv        # Symmetric quoting with Q8.8 fixed-point inventory skew
│   ├── risk_gate.sv          # Max size, max pos, sliding-window rate limiter, kill-switch
│   ├── t2t_top.sv            # Core datapath integration wrapper
│   ├── moldudp64_rx.sv       # 64-bit UDP/MoldUDP64 depacketizer
│   ├── t2t_csr.sv            # AXI4-Lite slave control & telemetry register file
│   ├── t2t_assertions.sv     # Runtime & formal SVA safety/ordering invariants
│   └── t2t_soc_top.sv        # Full SoC wrapper (MoldUDP64 + CSR + HW timestamping + Core)
├── formal/
│   └── t2t_risk_formal.sby   # SymbiYosys formal BMC/prove config for risk_gate
├── tb/
│   ├── cpp_ref/
│   │   └── golden_book.hpp   # C++17 golden reference order book, strategy, & OUCH decoder
│   ├── sim_main.cpp          # Verilator C++ testbench driver, scoreboard & profiler
│   └── gen_ticks.py          # Synthetic ITCH 5.0 binary tick stream generator
├── synth/
│   ├── t2t_constraints.xdc   # 312.5 MHz (3.2 ns) UltraScale+ timing constraints
│   ├── vivado_synth.tcl      # Vivado non-project OOC synthesis & PnR report script
│   └── yosys_synth.ys        # Open-source Yosys + slang UltraScale+ synthesis script
├── .github/workflows/
│   └── ci.yml                # GitHub Actions CI (`make lint`, `make sim`, `make bench`)
├── Makefile                  # Targets: `lint`, `sim`, `wave`, `bench`, `clean`
└── README.md
```

---

## Quickstart

### Prerequisites
- **Verilator** (>= 5.0)
- **C++17 compiler** (`g++` or `clang++`)
- **Python 3**
- **GNU Make**

### Commands

```bash
# 1. Run strict SystemVerilog lint checks (-Wall)
make lint

# 2. Generate ITCH 5.0 test vectors and run full verification suite
make sim

# 3. Run the 10,000+ message latency & throughput profiler
make bench

# 4. Generate VCD waveforms (build/t2t_wave.vcd)
make wave

# 5. Run FPGA synthesis & timing closure (Vivado or Yosys+slang)
make synth

# 6. Remove build artifacts and generated vectors
make clean
```
