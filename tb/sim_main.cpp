#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <deque>
#include <iomanip>
#include <iostream>
#include <memory>
#include <numeric>
#include <random>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vt2t_soc_top.h"
#include "verilated.h"
#if VM_TRACE
#include "verilated_vcd_c.h"
#endif

#include "golden_book.hpp"

using namespace t2t_ref;

namespace {

constexpr uint64_t PACK_ASCII8(const char* s) {
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) {
        v = (v << 8) | static_cast<uint8_t>(s[i]);
    }
    return v;
}

struct CapturedOuch {
    OuchEnterOrder order;
    uint64_t rx_seq_id = 0;
    uint64_t first_beat_cycle = 0;
    uint64_t last_beat_cycle = 0;
};

struct LatencyStats {
    uint64_t count = 0;
    uint64_t min_cyc = UINT64_MAX;
    uint64_t max_cyc = 0;
    double avg_cyc = 0.0;
    double stddev_cyc = 0.0;
    uint64_t p50_cyc = 0;
    uint64_t p90_cyc = 0;
    uint64_t p95_cyc = 0;
    uint64_t p99_cyc = 0;
    uint64_t p999_cyc = 0;
};

LatencyStats compute_latency_stats(std::vector<uint64_t> samples) {
    LatencyStats st;
    if (samples.empty()) return st;
    std::sort(samples.begin(), samples.end());
    st.count = samples.size();
    st.min_cyc = samples.front();
    st.max_cyc = samples.back();
    double sum = std::accumulate(samples.begin(), samples.end(), 0.0);
    st.avg_cyc = sum / static_cast<double>(samples.size());

    double var = 0.0;
    for (uint64_t v : samples) {
        double d = static_cast<double>(v) - st.avg_cyc;
        var += d * d;
    }
    st.stddev_cyc = std::sqrt(var / static_cast<double>(samples.size()));

    auto pct = [&](double p) -> uint64_t {
        size_t idx = static_cast<size_t>((p / 100.0) * static_cast<double>(samples.size() - 1));
        return samples[idx];
    };
    st.p50_cyc  = pct(50.0);
    st.p90_cyc  = pct(90.0);
    st.p95_cyc  = pct(95.0);
    st.p99_cyc  = pct(99.0);
    st.p999_cyc = pct(99.9);
    return st;
}

class T2TSimHarness {
public:
    explicit T2TSimHarness(bool enable_trace, const std::string& trace_path)
        : dut_(std::make_unique<Vt2t_soc_top>()), trace_enabled_(enable_trace) {
#if VM_TRACE
        if (trace_enabled_) {
            Verilated::traceEverOn(true);
            tfp_ = std::make_unique<VerilatedVcdC>();
            dut_->trace(tfp_.get(), 99);
            tfp_->open(trace_path.c_str());
        }
#else
        (void)trace_path;
        (void)trace_enabled_;
#endif
        set_default_config();
    }

    ~T2TSimHarness() {
#if VM_TRACE
        if (tfp_) {
            tfp_->close();
        }
#endif
        dut_->final();
    }

    void set_default_config() {
        dut_->clk = 0;
        dut_->rst_n = 0;
        dut_->s_udp_valid = 0;
        dut_->s_udp_data = 0;
        dut_->s_udp_keep = 0;
        dut_->s_udp_last = 0;
        dut_->s_itch_valid = 0;
        dut_->s_itch_data = 0;
        dut_->s_itch_keep = 0;
        dut_->s_itch_last = 0;
        dut_->m_ouch_ready = 1;

        dut_->fill_valid = 0;
        dut_->fill_is_bid = 0;
        dut_->fill_qty = 0;

        dut_->s_axil_awaddr = 0;
        dut_->s_axil_awvalid = 0;
        dut_->s_axil_wdata = 0;
        dut_->s_axil_wstrb = 0xF;
        dut_->s_axil_wvalid = 0;
        dut_->s_axil_bready = 1;
        dut_->s_axil_araddr = 0;
        dut_->s_axil_arvalid = 0;
        dut_->s_axil_rready = 1;

        strat_cfg_ = StrategyConfig{};
    }

    void axil_write(uint8_t addr, uint32_t data) {
        dut_->s_axil_awaddr = addr;
        dut_->s_axil_awvalid = 1;
        dut_->s_axil_wdata = data;
        dut_->s_axil_wstrb = 0xF;
        dut_->s_axil_wvalid = 1;
        dut_->s_axil_bready = 1;
        bool aw_done = false, w_done = false;
        for (int guard = 0; guard < 16; ++guard) {
            dut_->clk = 0;
            dut_->eval();
            if (dut_->s_axil_awvalid && dut_->s_axil_awready) aw_done = true;
            if (dut_->s_axil_wvalid && dut_->s_axil_wready) w_done = true;
            sample_monitors();
            dump_trace(sim_time_);
            sim_time_ += 2;
            dut_->clk = 1;
            dut_->eval();
            dump_trace(sim_time_);
            sim_time_ += 2;
            cycle_++;
            if (aw_done) dut_->s_axil_awvalid = 0;
            if (w_done) dut_->s_axil_wvalid = 0;
            if (dut_->s_axil_bvalid) {
                step_cycle(true);
                break;
            }
        }
        dut_->s_axil_awvalid = 0;
        dut_->s_axil_wvalid = 0;
    }

    uint32_t axil_read(uint8_t addr) {
        dut_->s_axil_araddr = addr;
        dut_->s_axil_arvalid = 1;
        dut_->s_axil_rready = 1;
        uint32_t val = 0;
        for (int guard = 0; guard < 16; ++guard) {
            dut_->clk = 0;
            dut_->eval();
            bool ar_hs = (dut_->s_axil_arvalid && dut_->s_axil_arready);
            bool r_hs = (dut_->s_axil_rvalid && dut_->s_axil_rready);
            if (r_hs) val = dut_->s_axil_rdata;
            sample_monitors();
            dump_trace(sim_time_);
            sim_time_ += 2;
            dut_->clk = 1;
            dut_->eval();
            dump_trace(sim_time_);
            sim_time_ += 2;
            cycle_++;
            if (ar_hs) dut_->s_axil_arvalid = 0;
            if (r_hs) break;
        }
        dut_->s_axil_arvalid = 0;
        return val;
    }

    StrategyConfig current_strat_cfg() const {
        return strat_cfg_;
    }

    void set_strat_cfg(const StrategyConfig& c) {
        strat_cfg_ = c;
        uint32_t ctrl = (c.enable ? 1u : 0u) |
                        (c.emit_on_change_only ? 2u : 0u) |
                        4u; // filter_locate = 1
        axil_write(0x00, ctrl);
        axil_write(0x08, c.half_spread);
        axil_write(0x0C, c.skew_q8);
        axil_write(0x38, c.obi_weight_q8);
        axil_write(0x10, c.quote_size);
        axil_write(0x14, c.min_spread);
    }

    void reset(int cycles = 5) {
        dut_->rst_n = 0;
        dut_->s_udp_valid = 0;
        dut_->s_udp_last = 0;
        dut_->s_itch_valid = 0;
        dut_->s_itch_last = 0;
        dut_->fill_valid = 0;
        dut_->s_axil_awvalid = 0;
        dut_->s_axil_wvalid = 0;
        dut_->s_axil_arvalid = 0;
        for (int i = 0; i < cycles; ++i) {
            step_cycle(false);
        }
        dut_->rst_n = 1;
        clear_monitors();
        step_cycle(false);
    }

    void clear_monitors() {
        rx_end_cycle_.clear();
        captured_ouch_.clear();
        observed_snaps_.clear();
        reject_reasons_.clear();
        rx_ouch_bytes_.clear();
        next_rx_seq_ = 0;
        total_itch_bytes_ = 0;
        total_beats_ = 0;
    }

    void set_position(int32_t pos) {
        axil_write(0x34, static_cast<uint32_t>(pos));
    }

    void inject_fill(bool is_bid, uint32_t qty) {
        dut_->fill_valid = 1;
        dut_->fill_is_bid = is_bid ? 1 : 0;
        dut_->fill_qty = qty;
        step_cycle(true);
        dut_->fill_valid = 0;
    }

    // Stream ITCH frames with optional backpressure generator on m_ouch_ready
    void run_frames(
        const std::vector<std::vector<uint8_t>>& frames,
        int drain_cycles = 40,
        bool random_ouch_backpressure = false,
        uint32_t bp_seed = 99
    ) {
        std::mt19937 rng(bp_seed);
        size_t frame_idx = 0;
        size_t beat_idx = 0;
        bool active_msg = !frames.empty();

        auto load_beat = [&]() {
            if (frame_idx >= frames.size()) {
                dut_->s_itch_valid = 0;
                dut_->s_itch_data = 0;
                dut_->s_itch_keep = 0;
                dut_->s_itch_last = 0;
                return;
            }
            const auto& msg = frames[frame_idx];
            size_t n_beats = (msg.size() + 7) / 8;
            uint64_t word = 0;
            uint8_t keep = 0;
            for (size_t j = 0; j < 8; ++j) {
                size_t byte_off = beat_idx * 8 + j;
                if (byte_off < msg.size()) {
                    word |= static_cast<uint64_t>(msg[byte_off]) << (56 - 8 * j);
                    keep |= static_cast<uint8_t>(1u << (7 - j));
                }
            }
            dut_->s_itch_valid = 1;
            dut_->s_itch_data = word;
            dut_->s_itch_keep = keep;
            dut_->s_itch_last = (beat_idx == n_beats - 1) ? 1 : 0;
        };

        int post_drain = 0;
        while (active_msg || post_drain < drain_cycles) {
            if (random_ouch_backpressure) {
                dut_->m_ouch_ready = ((rng() % 3) != 0) ? 1 : 0;
            } else {
                dut_->m_ouch_ready = 1;
            }

            if (active_msg) {
                load_beat();
            } else {
                dut_->s_itch_valid = 0;
                dut_->s_itch_data = 0;
                dut_->s_itch_keep = 0;
                dut_->s_itch_last = 0;
                post_drain++;
            }

            // Evaluate combinational pre-posedge state
            dut_->clk = 0;
            dut_->eval();

            bool itch_hs = (dut_->s_itch_valid && dut_->s_itch_ready);
            bool itch_last_hs = itch_hs && dut_->s_itch_last;

            sample_monitors();
            dump_trace(sim_time_);
            sim_time_ += 2; // 2 ns half-period -> 4 ns = 250 MHz

            dut_->clk = 1;
            dut_->eval();
            dump_trace(sim_time_);
            sim_time_ += 2;
            cycle_++;

            if (itch_hs) {
                total_beats_++;
                const auto& msg = frames[frame_idx];
                size_t n_beats = (msg.size() + 7) / 8;
                if (itch_last_hs) {
                    total_itch_bytes_ += msg.size();
                    beat_idx = 0;
                    frame_idx++;
                    if (frame_idx >= frames.size()) {
                        active_msg = false;
                    }
                } else {
                    if (beat_idx + 1 < n_beats) {
                        beat_idx++;
                    }
                }
            }
        }
        dut_->m_ouch_ready = 1;
    }

    void step_cycle(bool monitor = true) {
        dut_->clk = 0;
        dut_->eval();
        if (monitor) sample_monitors();
        dump_trace(sim_time_);
        sim_time_ += 2;

        dut_->clk = 1;
        dut_->eval();
        dump_trace(sim_time_);
        sim_time_ += 2;
        cycle_++;
    }

    void run_udp_packets(const std::vector<std::vector<uint8_t>>& pkts, int drain_cycles = 60) {
        size_t pkt_idx = 0;
        size_t beat_idx = 0;
        bool active = !pkts.empty();
        int post_drain = 0;

        while (active || post_drain < drain_cycles) {
            dut_->m_ouch_ready = 1;
            if (active) {
                const auto& pkt = pkts[pkt_idx];
                size_t n_beats = (pkt.size() + 7) / 8;
                uint64_t word = 0;
                uint8_t keep = 0;
                for (size_t j = 0; j < 8; ++j) {
                    size_t off = beat_idx * 8 + j;
                    if (off < pkt.size()) {
                        word |= static_cast<uint64_t>(pkt[off]) << (56 - 8 * j);
                        keep |= static_cast<uint8_t>(1u << (7 - j));
                    }
                }
                dut_->s_udp_valid = 1;
                dut_->s_udp_data = word;
                dut_->s_udp_keep = keep;
                dut_->s_udp_last = (beat_idx == n_beats - 1) ? 1 : 0;
            } else {
                dut_->s_udp_valid = 0;
                dut_->s_udp_data = 0;
                dut_->s_udp_keep = 0;
                dut_->s_udp_last = 0;
                post_drain++;
            }

            dut_->clk = 0;
            dut_->eval();
            bool udp_hs = (dut_->s_udp_valid && dut_->s_udp_ready);
            bool udp_last_hs = udp_hs && dut_->s_udp_last;
            sample_monitors();
            dump_trace(sim_time_);
            sim_time_ += 2;

            dut_->clk = 1;
            dut_->eval();
            dump_trace(sim_time_);
            sim_time_ += 2;
            cycle_++;

            if (udp_hs) {
                const auto& pkt = pkts[pkt_idx];
                size_t n_beats = (pkt.size() + 7) / 8;
                if (udp_last_hs) {
                    beat_idx = 0;
                    pkt_idx++;
                    if (pkt_idx >= pkts.size()) active = false;
                } else if (beat_idx + 1 < n_beats) {
                    beat_idx++;
                }
            }
        }
    }

    Vt2t_soc_top* dut() { return dut_.get(); }
    uint64_t cycle() const { return cycle_; }
    uint64_t total_itch_bytes() const { return total_itch_bytes_; }
    uint64_t total_beats() const { return total_beats_; }
    const std::vector<BookSnapshot>& observed_snaps() const { return observed_snaps_; }
    const std::vector<CapturedOuch>& captured_ouch() const { return captured_ouch_; }
    const std::vector<uint8_t>& reject_reasons() const { return reject_reasons_; }
    const std::unordered_map<uint64_t, uint64_t>& rx_end_cycle() const { return rx_end_cycle_; }

private:
    void sample_monitors() {
        if (dut_->s_itch_valid && dut_->s_itch_ready && dut_->s_itch_last) {
            rx_end_cycle_[next_rx_seq_++] = cycle_;
        }

        if (dut_->obs_snap_valid) {
            BookSnapshot s;
            s.rx_seq_id = dut_->obs_snap_rx_seq_id;
            s.crossed_book = (dut_->obs_snap_crossed != 0);
            s.best_bid_valid = (dut_->obs_best_bid_valid != 0);
            s.best_bid_price = dut_->obs_best_bid_price;
            s.best_bid_qty = dut_->obs_best_bid_qty;
            s.best_ask_valid = (dut_->obs_best_ask_valid != 0);
            s.best_ask_price = dut_->obs_best_ask_price;
            s.best_ask_qty = dut_->obs_best_ask_qty;
            observed_snaps_.push_back(s);
        }

        if (dut_->obs_risk_reject_valid) {
            reject_reasons_.push_back(static_cast<uint8_t>(dut_->obs_risk_reject_reason));
        }

        if (dut_->m_ouch_valid && dut_->m_ouch_ready) {
            if (rx_ouch_bytes_.empty()) {
                cur_ouch_first_cycle_ = cycle_;
                cur_ouch_rx_seq_ = dut_->m_ouch_rx_seq_id;
            }
            uint64_t w = dut_->m_ouch_data;
            uint8_t k = dut_->m_ouch_keep;
            for (int j = 0; j < 8; ++j) {
                if (k & (1u << (7 - j))) {
                    rx_ouch_bytes_.push_back(static_cast<uint8_t>((w >> (56 - 8 * j)) & 0xFFu));
                }
            }
            if (dut_->m_ouch_last) {
                CapturedOuch cap;
                cap.order = OuchEnterOrder::decode(rx_ouch_bytes_);
                cap.rx_seq_id = cur_ouch_rx_seq_;
                cap.first_beat_cycle = cur_ouch_first_cycle_;
                cap.last_beat_cycle = cycle_;
                captured_ouch_.push_back(std::move(cap));
                rx_ouch_bytes_.clear();
            }
        }
    }

    void dump_trace(uint64_t t) {
#if VM_TRACE
        if (tfp_) tfp_->dump(t);
#else
        (void)t;
#endif
    }

    std::unique_ptr<Vt2t_soc_top> dut_;
#if VM_TRACE
    std::unique_ptr<VerilatedVcdC> tfp_;
#endif
    StrategyConfig strat_cfg_;
    bool trace_enabled_ = false;
    uint64_t sim_time_ = 0;
    uint64_t cycle_ = 0;

    std::unordered_map<uint64_t, uint64_t> rx_end_cycle_;
    uint64_t next_rx_seq_ = 0;
    uint64_t total_itch_bytes_ = 0;
    uint64_t total_beats_ = 0;

    std::vector<BookSnapshot> observed_snaps_;
    std::vector<CapturedOuch> captured_ouch_;
    std::vector<uint8_t> reject_reasons_;
    std::vector<uint8_t> rx_ouch_bytes_;
    uint64_t cur_ouch_first_cycle_ = 0;
    uint64_t cur_ouch_rx_seq_ = 0;
};

// -----------------------------------------------------------------------------
// Scoreboard: Compare RTL Book Snapshots & OUCH Orders vs C++ Golden Model
// -----------------------------------------------------------------------------
bool verify_against_golden(
    const std::string& label,
    const std::vector<std::vector<uint8_t>>& frames,
    const T2TSimHarness& sim,
    int32_t net_pos,
    const StrategyConfig& scfg,
    bool check_ouch_exact = true
) {
    GoldenOrderBook gbook;
    GoldenStrategy gstrat;
    std::vector<BookSnapshot> exp_snaps;
    std::vector<OrderIntent> exp_intents;

    for (size_t i = 0; i < frames.size(); ++i) {
        auto ev = decode_itch_frame(frames[i], static_cast<uint64_t>(i), true, 1);
        if (!ev) continue;
        auto snap = gbook.apply(*ev);
        if (!snap) continue;
        exp_snaps.push_back(*snap);
        auto intents = gstrat.on_snapshot(*snap, net_pos, scfg);
        exp_intents.insert(exp_intents.end(), intents.begin(), intents.end());
    }

    const auto& got_snaps = sim.observed_snaps();
    if (got_snaps.size() != exp_snaps.size()) {
        std::cerr << "[FAIL] " << label << ": snapshot count mismatch: got "
                  << got_snaps.size() << " expected " << exp_snaps.size() << "\n";
        return false;
    }

    for (size_t i = 0; i < exp_snaps.size(); ++i) {
        const auto& g = got_snaps[i];
        const auto& e = exp_snaps[i];
        if (g.rx_seq_id != e.rx_seq_id ||
            g.crossed_book != e.crossed_book ||
            g.best_bid_valid != e.best_bid_valid ||
            g.best_bid_price != e.best_bid_price ||
            g.best_bid_qty != e.best_bid_qty ||
            g.best_ask_valid != e.best_ask_valid ||
            g.best_ask_price != e.best_ask_price ||
            g.best_ask_qty != e.best_ask_qty) {
            std::cerr << "[FAIL] " << label << ": BBO mismatch at snap #" << i
                      << " (rx_seq=" << e.rx_seq_id << ")\n"
                      << "  RTL: bid=(" << g.best_bid_valid << "," << g.best_bid_price << "," << g.best_bid_qty << ")"
                      << " ask=(" << g.best_ask_valid << "," << g.best_ask_price << "," << g.best_ask_qty << ")"
                      << " crossed=" << g.crossed_book << "\n"
                      << "  REF: bid=(" << e.best_bid_valid << "," << e.best_bid_price << "," << e.best_bid_qty << ")"
                      << " ask=(" << e.best_ask_valid << "," << e.best_ask_price << "," << e.best_ask_qty << ")"
                      << " crossed=" << e.crossed_book << "\n";
            return false;
        }
    }

    if (check_ouch_exact) {
        const auto& got_ouch = sim.captured_ouch();
        if (got_ouch.size() != exp_intents.size()) {
            std::cerr << "[FAIL] " << label << ": OUCH order count mismatch: got "
                      << got_ouch.size() << " expected " << exp_intents.size() << "\n";
            return false;
        }

        for (size_t i = 0; i < exp_intents.size(); ++i) {
            const auto& o = got_ouch[i].order;
            const auto& e = exp_intents[i];
            char exp_side = e.is_bid ? 'B' : 'S';
            if (o.msg_type != 'O' ||
                o.user_ref_num != static_cast<uint32_t>(i + 1) ||
                o.side != exp_side ||
                o.qty != e.qty ||
                o.price != e.price ||
                o.symbol != "AAPL    " ||
                o.display != 'Y' ||
                o.capacity != 'P' ||
                o.iso_flag != 'N' ||
                o.cross_type != 'N' ||
                o.appendage_len != 0 ||
                got_ouch[i].rx_seq_id != e.rx_seq_id) {
                std::cerr << "[FAIL] " << label << ": OUCH order mismatch at #" << i << "\n"
                          << "  RTL: side=" << o.side << " px=" << o.price << " qty=" << o.qty
                          << " ref=" << o.user_ref_num << " seq=" << got_ouch[i].rx_seq_id << "\n"
                          << "  REF: side=" << exp_side << " px=" << e.price << " qty=" << e.qty
                          << " seq=" << e.rx_seq_id << "\n";
                return false;
            }
        }
    }

    std::cout << "[PASS] " << label
              << " | snapshots=" << got_snaps.size()
              << " | ouch_orders=" << sim.captured_ouch().size() << "\n";
    return true;
}

void print_latency_report(
    const std::string& label,
    const T2TSimHarness& sim,
    const std::vector<std::vector<uint8_t>>& frames,
    double wall_sec
) {
    std::vector<uint64_t> first_quote_lat;
    std::vector<uint64_t> all_quote_lat;
    std::unordered_map<char, std::vector<uint64_t>> by_opcode;
    uint64_t last_seen_seq = UINT64_MAX;

    const auto& rx_map = sim.rx_end_cycle();
    for (const auto& cap : sim.captured_ouch()) {
        auto it = rx_map.find(cap.rx_seq_id);
        if (it == rx_map.end()) continue;
        uint64_t lat = cap.first_beat_cycle - it->second;
        all_quote_lat.push_back(lat);
        if (cap.rx_seq_id != last_seen_seq) {
            first_quote_lat.push_back(lat);
            if (cap.rx_seq_id < frames.size() && !frames[cap.rx_seq_id].empty()) {
                char op = static_cast<char>(frames[cap.rx_seq_id][0]);
                if (op == 'F') op = 'A';
                by_opcode[op].push_back(lat);
            }
            last_seen_seq = cap.rx_seq_id;
        }
    }

    auto st1 = compute_latency_stats(first_quote_lat);
    auto st_all = compute_latency_stats(all_quote_lat);

    constexpr double FREQ_250_MHZ_NS = 4.0;
    constexpr double FREQ_312_MHZ_NS = 3.2;
    double active_time_312_s = static_cast<double>(sim.total_beats()) * 3.2e-9;
    double gbps_312 = (static_cast<double>(sim.total_itch_bytes()) * 8.0) / active_time_312_s / 1e9;
    double mmps_312 = (static_cast<double>(frames.size()) / active_time_312_s) / 1e6;

    std::cout << "\n==================== " << label << " ====================\n";
    std::cout << "Messages / Beats / Bytes : " << frames.size() << " msgs | "
              << sim.total_beats() << " beats | " << sim.total_itch_bytes() << " bytes\n";
    std::cout << "OUCH Orders Emitted      : " << sim.captured_ouch().size()
              << " (" << st1.count << " quote-pair reactions)\n";
    std::cout << "Sustained @ 312.5 MHz    : " << std::fixed << std::setprecision(2)
              << gbps_312 << " Gbps | " << mmps_312 << " MMPS (zero-bubble line rate)\n";
    std::cout << "-------------------------------------------------------------------------\n";
    std::cout << "First-Quote T2T (Cycles) : min=" << st1.min_cyc
              << " p50=" << st1.p50_cyc
              << " avg=" << st1.avg_cyc
              << " p90=" << st1.p90_cyc
              << " p95=" << st1.p95_cyc
              << " p99=" << st1.p99_cyc
              << " p99.9=" << st1.p999_cyc
              << " max=" << st1.max_cyc << "\n";
    std::cout << "Jitter (StdDev / P99-P50): " << st1.stddev_cyc << " cyc ("
              << (st1.stddev_cyc * FREQ_312_MHZ_NS) << " ns) | tail="
              << (st1.p99_cyc - st1.p50_cyc) << " cyc ("
              << ((st1.p99_cyc - st1.p50_cyc) * FREQ_312_MHZ_NS) << " ns)\n";
    std::cout << "Core T2T @ 250.0 MHz     : min=" << (st1.min_cyc * FREQ_250_MHZ_NS)
              << " ns | p50=" << (st1.p50_cyc * FREQ_250_MHZ_NS)
              << " ns | p99=" << (st1.p99_cyc * FREQ_250_MHZ_NS)
              << " ns | max=" << (st1.max_cyc * FREQ_250_MHZ_NS) << " ns\n";
    std::cout << "Core T2T @ 312.5 MHz     : min=" << (st1.min_cyc * FREQ_312_MHZ_NS)
              << " ns | p50=" << (st1.p50_cyc * FREQ_312_MHZ_NS)
              << " ns | p99=" << (st1.p99_cyc * FREQ_312_MHZ_NS)
              << " ns | max=" << (st1.max_cyc * FREQ_312_MHZ_NS) << " ns\n";
    std::cout << "All-Orders T2T (Bid+Ask) : min=" << st_all.min_cyc
              << " p50=" << st_all.p50_cyc
              << " avg=" << st_all.avg_cyc
              << " p99=" << st_all.p99_cyc
              << " max=" << st_all.max_cyc << " cyc\n";

    std::cout << "-------------------------------------------------------------------------\n";
    std::cout << "Per-Opcode First-Quote T2T Breakdown (@ 312.5 MHz):\n";
    for (char op : {'A', 'E', 'X', 'D', 'U'}) {
        auto it = by_opcode.find(op);
        if (it == by_opcode.end() || it->second.empty()) continue;
        auto ost = compute_latency_stats(it->second);
        std::cout << "  ITCH '" << op << "' : n=" << std::setw(3) << ost.count
                  << " | min=" << ost.min_cyc << " cyc (" << (ost.min_cyc * FREQ_312_MHZ_NS) << " ns)"
                  << " | p50=" << ost.p50_cyc << " cyc"
                  << " | avg=" << ost.avg_cyc << " cyc"
                  << " | p99=" << ost.p99_cyc << " cyc"
                  << " | max=" << ost.max_cyc << " cyc\n";
    }

    // Latency Histogram
    uint64_t b2 = 0, b3 = 0, b4 = 0, b5 = 0, b6_10 = 0, b11_15 = 0, b16p = 0;
    for (uint64_t v : first_quote_lat) {
        if (v <= 2) b2++;
        else if (v == 3) b3++;
        else if (v == 4) b4++;
        else if (v == 5) b5++;
        else if (v <= 10) b6_10++;
        else if (v <= 15) b11_15++;
        else b16p++;
    }
    auto bar = [&](uint64_t c) {
        size_t len = st1.count ? static_cast<size_t>((c * 30) / st1.count) : 0;
        return std::string(len, '#');
    };
    std::cout << "-------------------------------------------------------------------------\n";
    std::cout << "First-Quote T2T Histogram (n=" << st1.count << "):\n";
    std::cout << "   2 cyc ( 6.4 ns) : " << std::setw(4) << b2     << " | " << bar(b2) << "\n";
    std::cout << "   3 cyc ( 9.6 ns) : " << std::setw(4) << b3     << " | " << bar(b3) << "\n";
    std::cout << "   4 cyc (12.8 ns) : " << std::setw(4) << b4     << " | " << bar(b4) << "\n";
    std::cout << "   5 cyc (16.0 ns) : " << std::setw(4) << b5     << " | " << bar(b5) << "\n";
    std::cout << "  6-10 cyc         : " << std::setw(4) << b6_10  << " | " << bar(b6_10) << "\n";
    std::cout << " 11-15 cyc         : " << std::setw(4) << b11_15 << " | " << bar(b11_15) << "\n";
    std::cout << "   16+ cyc         : " << std::setw(4) << b16p   << " | " << bar(b16p) << "\n";
    std::cout << "-------------------------------------------------------------------------\n";
    std::cout << "Projected 25G Board Wire-to-Wire (+105 ns PCS/MAC RX+TX budget):\n";
    std::cout << "  Min=" << (105.0 + st1.min_cyc * FREQ_312_MHZ_NS)
              << " ns | P50=" << (105.0 + st1.p50_cyc * FREQ_312_MHZ_NS)
              << " ns | P99=" << (105.0 + st1.p99_cyc * FREQ_312_MHZ_NS) << " ns\n";
    if (wall_sec > 0.0) {
        double kcyc_s = (static_cast<double>(sim.cycle()) / wall_sec) / 1000.0;
        std::cout << "Verilator Wall Time      : " << std::setprecision(3) << wall_sec
                  << " s (" << std::setprecision(1) << kcyc_s << " kcycles/sec)\n";
    }
    std::cout << "=========================================================================\n";
}

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);

    std::string mode = "sim";
    std::string trace_path = "t2t_wave.vcd";
    std::string vectors_dir = "tb/vectors";
    bool trace_flag = false;

    for (int i = 1; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--mode" && i + 1 < argc) {
            mode = argv[++i];
        } else if (arg == "--trace") {
            trace_flag = true;
        } else if (arg == "--trace-file" && i + 1 < argc) {
            trace_path = argv[++i];
            trace_flag = true;
        } else if (arg == "--vectors-dir" && i + 1 < argc) {
            vectors_dir = argv[++i];
        }
    }

    T2TSimHarness sim(trace_flag, trace_path);
    bool all_ok = true;

    if (mode == "sim") {
        // ---------------------------------------------------------------------
        // Test 1: Normal Market Lifecycle (Zero-Bubble ITCH -> Book -> OUCH)
        // ---------------------------------------------------------------------
        {
            sim.set_default_config();
            sim.reset();
            auto frames = load_itch_frames(vectors_dir + "/normal.itch");
            sim.run_frames(frames);
            all_ok &= verify_against_golden("Test 1: Normal ITCH Lifecycle",
                                            frames, sim, 0, sim.current_strat_cfg());
        }

        // ---------------------------------------------------------------------
        // Test 2: Crossed-Book Guard & Recovery
        // ---------------------------------------------------------------------
        {
            sim.set_default_config();
            sim.reset();
            auto frames = load_itch_frames(vectors_dir + "/crossed.itch");
            sim.run_frames(frames);
            all_ok &= verify_against_golden("Test 2: Crossed-Book Guard",
                                            frames, sim, 0, sim.current_strat_cfg());
        }

        // ---------------------------------------------------------------------
        // Test 3: Inventory Skew (Long & Short Fills)
        // ---------------------------------------------------------------------
        {
            sim.set_default_config();
            sim.reset();
            StrategyConfig sc = sim.current_strat_cfg();
            sc.skew_q8 = 512; // 2.0 ITCH units per share via AXI4-Lite CSR
            sim.set_strat_cfg(sc);
            sim.inject_fill(true, 150);  // +150 long -> skew = +300 ($0.03)
            sim.inject_fill(false, 50);  // -50 -> net +100 -> skew = +200 ($0.02)
            if (static_cast<int32_t>(sim.dut()->net_position_o) != 100) {
                std::cerr << "[FAIL] Test 3: net_position_o != 100\n";
                all_ok = false;
            }
            auto frames = load_itch_frames(vectors_dir + "/normal.itch");
            sim.run_frames(frames);
            all_ok &= verify_against_golden("Test 3a: Long Inventory Skew (+100)",
                                            frames, sim, 100, sim.current_strat_cfg());

            sim.reset();
            sim.set_strat_cfg(sc);
            sim.set_position(-200);      // -200 short -> skew = -400
            sim.run_frames(frames);
            all_ok &= verify_against_golden("Test 3b: Short Inventory Skew (-200)",
                                            frames, sim, -200, sim.current_strat_cfg());
        }

        // ---------------------------------------------------------------------
        // Test 4: Pre-Trade Risk Gate (Size, Position, Rate Limit, Kill-Switch)
        // ---------------------------------------------------------------------
        {
            auto burst_frames = load_itch_frames(vectors_dir + "/burst.itch");

            // 4a. Max Order Size Rejection
            sim.set_default_config();
            sim.reset();
            sim.axil_write(0x10, 600); // quote_size = 600
            sim.axil_write(0x18, 500); // max_order_size = 500
            sim.run_frames(burst_frames);
            uint32_t rej_size = sim.axil_read(0x58);
            if (rej_size == 0 || !sim.captured_ouch().empty()) {
                std::cerr << "[FAIL] Test 4a: Max Order Size did not block orders\n";
                all_ok = false;
            } else {
                std::cout << "[PASS] Test 4a: Max Order Size Gate | rejected=" << rej_size << "\n";
            }

            // 4b. Max Position Rejection (allow risk-reducing Ask, reject Buy)
            sim.set_default_config();
            sim.reset();
            sim.axil_write(0x10, 50);  // quote_size = 50
            sim.axil_write(0x1C, 100); // max_position = 100
            sim.set_position(80);      // +80 + 50 = +130 > 100 (Buy blocked), +80 - 50 = +30 (Sell allowed)
            sim.run_frames(burst_frames);
            bool saw_sell = false, saw_buy = false;
            for (const auto& c : sim.captured_ouch()) {
                if (c.order.side == 'S') saw_sell = true;
                if (c.order.side == 'B') saw_buy = true;
            }
            uint32_t rej_pos = sim.axil_read(0x5C);
            uint32_t passed_pos = sim.axil_read(0x50);
            if (!saw_sell || saw_buy || rej_pos == 0) {
                std::cerr << "[FAIL] Test 4b: Max Position Gate mismatch (saw_sell="
                          << saw_sell << " saw_buy=" << saw_buy
                          << " rej=" << rej_pos << ")\n";
                all_ok = false;
            } else {
                std::cout << "[PASS] Test 4b: Max Position Gate (blocks risk-increasing, allows risk-reducing)"
                          << " | rejected=" << rej_pos
                          << " | passed=" << passed_pos << "\n";
            }

            // 4c. Sliding-Window Rate Limiter
            sim.set_default_config();
            sim.reset();
            sim.axil_write(0x20, 4);   // max_orders_per_win = 4
            sim.axil_write(0x24, 200); // window_cycles = 200
            sim.run_frames(burst_frames);
            uint32_t rej_rate = sim.axil_read(0x60);
            uint32_t passed_rate = sim.axil_read(0x50);
            if (rej_rate == 0 || passed_rate == 0) {
                std::cerr << "[FAIL] Test 4c: Sliding-Window Rate Limiter did not engage\n";
                all_ok = false;
            } else {
                std::cout << "[PASS] Test 4c: Sliding-Window Rate Limiter | passed="
                          << passed_rate << " | rate_rejected=" << rej_rate << "\n";
            }

            // 4d. Kill-Switch Latch & Clear via AXI4-Lite CSR
            sim.set_default_config();
            sim.reset();
            sim.axil_write(0x00, 0x0F); // enable | emit_change | filter | kill_switch=1
            sim.axil_write(0x00, 0x07); // kill_switch=0 -> must remain latched!
            sim.run_frames(burst_frames);
            uint32_t rej_kill = sim.axil_read(0x54);
            if (!sim.dut()->obs_kill_latched || !sim.captured_ouch().empty() || rej_kill == 0) {
                std::cerr << "[FAIL] Test 4d: Kill-Switch failed to latch/block\n";
                all_ok = false;
            }
            sim.axil_write(0x00, 0x17); // kill_clear=1 pulse
            if (sim.dut()->obs_kill_latched) {
                std::cerr << "[FAIL] Test 4d: Kill-Switch failed to clear\n";
                all_ok = false;
            } else {
                std::cout << "[PASS] Test 4d: Kill-Switch Latch & Clear | kill_rejected="
                          << rej_kill << "\n";
            }
        }

        // ---------------------------------------------------------------------
        // Test 5: Downstream AXI-Stream Backpressure Resilience
        // ---------------------------------------------------------------------
        {
            sim.set_default_config();
            sim.reset();
            auto frames = load_itch_frames(vectors_dir + "/normal.itch");
            sim.run_frames(frames, 80, true, 2026);
            all_ok &= verify_against_golden("Test 5: Random OUCH Backpressure",
                                            frames, sim, 0, sim.current_strat_cfg());
        }

        // ---------------------------------------------------------------------
        // Test 6: Hash-Collision Victim CAM & Cut-Through Verification
        // ---------------------------------------------------------------------
        {
            auto make_add = [](uint64_t ref, char side, uint32_t qty, uint32_t px) {
                std::vector<uint8_t> m(36, 0);
                m[0] = 'A';
                m[2] = 1; // locate = 1
                for (int i = 0; i < 8; ++i) m[11 + i] = static_cast<uint8_t>((ref >> (56 - 8 * i)) & 0xFF);
                m[19] = static_cast<uint8_t>(side);
                for (int i = 0; i < 4; ++i) m[20 + i] = static_cast<uint8_t>((qty >> (24 - 8 * i)) & 0xFF);
                for (int i = 0; i < 4; ++i) m[32 + i] = static_cast<uint8_t>((px >> (24 - 8 * i)) & 0xFF);
                return m;
            };
            auto make_del = [](uint64_t ref) {
                std::vector<uint8_t> m(19, 0);
                m[0] = 'D';
                m[2] = 1;
                for (int i = 0; i < 8; ++i) m[11 + i] = static_cast<uint8_t>((ref >> (56 - 8 * i)) & 0xFF);
                return m;
            };

            // Inject 8 orders all hashing to set 0 (multiples of 512 with upper bits 0)
            // First 4 fill the 4 hash ways; next 4 spill into the 16-entry Victim CAM!
            std::vector<std::vector<uint8_t>> col_frames;
            for (int k = 0; k < 8; ++k) {
                uint64_t ref = static_cast<uint64_t>(k) * 512ULL;
                // Wait: hash_order_ref XOR-folds 9-bit chunks, so (k << 9) ^ k has hash == 0!
                ref = (static_cast<uint64_t>(k) << 9) | static_cast<uint64_t>(k);
                col_frames.push_back(make_add(ref, (k % 2 == 0) ? 'B' : 'S', 100,
                                              (k % 2 == 0) ? (1500000 - k * 100) : (1500500 + k * 100)));
            }
            for (int k = 0; k < 8; ++k) {
                uint64_t ref = (static_cast<uint64_t>(k) << 9) | static_cast<uint64_t>(k);
                col_frames.push_back(make_del(ref));
            }

            sim.set_default_config();
            sim.reset();
            sim.run_frames(col_frames);
            all_ok &= verify_against_golden("Test 6: Hash-Collision Victim CAM",
                                            col_frames, sim, 0, sim.current_strat_cfg());
            uint32_t vcam_spills = sim.axil_read(0x68);
            uint32_t cut_hits = sim.axil_read(0x64);
            if (vcam_spills != 4 || cut_hits == 0) {
                std::cerr << "[FAIL] Test 6: vcam_spills=" << vcam_spills
                          << " cut_through=" << cut_hits << "\n";
                all_ok = false;
            } else {
                std::cout << "       -> vcam_spills=" << vcam_spills
                          << " cut_through_hits=" << cut_hits << "\n";
            }
        }

        // ---------------------------------------------------------------------
        // Test 7: AXI4-Lite CSR & Hardware Timestamping Readback
        // ---------------------------------------------------------------------
        {
            sim.set_default_config();
            sim.reset();
            auto frames = load_itch_frames(vectors_dir + "/normal.itch");
            sim.run_frames(frames);

            uint32_t hw_min = sim.axil_read(0x78);
            uint32_t hw_max = sim.axil_read(0x7C);
            uint32_t hw_last = sim.axil_read(0x74);
            uint32_t csr_passed = sim.axil_read(0x50);
            uint32_t csr_parsed = sim.axil_read(0x48);
            if (hw_min != 2 || hw_max < hw_min || hw_last == 0 ||
                csr_passed != 82 || csr_parsed != 788) {
                std::cerr << "[FAIL] Test 7: CSR/HW-TS mismatch min=" << hw_min
                          << " max=" << hw_max << " last=" << hw_last
                          << " passed=" << csr_passed << " parsed=" << csr_parsed << "\n";
                all_ok = false;
            } else {
                std::cout << "[PASS] Test 7: AXI4-Lite CSR & HW Timestamping | hw_min="
                          << hw_min << " cyc | hw_max=" << hw_max
                          << " cyc | passed=" << csr_passed << "\n";
            }
        }

        // ---------------------------------------------------------------------
        // Test 8: MoldUDP64 RX Depacketizer (Unaligned Multi-Msg UDP + Seq Gap)
        // ---------------------------------------------------------------------
        {
            auto frames = load_itch_frames(vectors_dir + "/crossed.itch");
            auto build_mold_pkt = [](uint64_t seq, const std::vector<std::vector<uint8_t>>& msgs) {
                std::vector<uint8_t> pkt(20, ' ');
                // Session "NSDQITCH01"
                const char* sess = "NSDQITCH01";
                std::memcpy(pkt.data(), sess, 10);
                for (int i = 0; i < 8; ++i) pkt[10 + i] = static_cast<uint8_t>((seq >> (56 - 8 * i)) & 0xFF);
                uint16_t cnt = static_cast<uint16_t>(msgs.size());
                pkt[18] = static_cast<uint8_t>((cnt >> 8) & 0xFF);
                pkt[19] = static_cast<uint8_t>(cnt & 0xFF);
                for (const auto& m : msgs) {
                    uint16_t l = static_cast<uint16_t>(m.size());
                    pkt.push_back(static_cast<uint8_t>((l >> 8) & 0xFF));
                    pkt.push_back(static_cast<uint8_t>(l & 0xFF));
                    pkt.insert(pkt.end(), m.begin(), m.end());
                }
                return pkt;
            };

            // Pack 11 messages across 3 UDP packets, with a deliberate seq gap on pkt 3
            std::vector<std::vector<uint8_t>> udp_pkts;
            udp_pkts.push_back(build_mold_pkt(1, {frames[0], frames[1], frames[2], frames[3]}));
            udp_pkts.push_back(build_mold_pkt(5, {frames[4], frames[5], frames[6], frames[7]}));
            udp_pkts.push_back(build_mold_pkt(12, {frames[8], frames[9], frames[10]})); // Gap: expected 9, got 12!

            sim.set_default_config();
            sim.reset();
            sim.axil_write(0x00, 0x27); // enable | emit_change | filter | use_mold_rx=1
            sim.run_udp_packets(udp_pkts, 80);

            all_ok &= verify_against_golden("Test 8: MoldUDP64 Multi-Message UDP RX",
                                            frames, sim, 0, sim.current_strat_cfg());
            uint32_t mold_msgs = sim.axil_read(0x6C);
            uint32_t mold_gaps = sim.axil_read(0x70);
            if (mold_msgs != 11 || mold_gaps != 1) {
                std::cerr << "[FAIL] Test 8: mold_msgs=" << mold_msgs
                          << " mold_gaps=" << mold_gaps << "\n";
                all_ok = false;
            } else {
                std::cout << "       -> mold_msgs=" << mold_msgs
                          << " mold_seq_gaps=" << mold_gaps << "\n";
            }
        }

        // ---------------------------------------------------------------------
        // Test 9: Constrained-Random Stress Fuzzing (2,000 msgs + Backpressure)
        // ---------------------------------------------------------------------
        {
            sim.set_default_config();
            sim.reset();
            auto fuzz_frames = load_itch_frames(vectors_dir + "/fuzz.itch");
            sim.run_frames(fuzz_frames, 100, true, 4242);
            all_ok &= verify_against_golden("Test 9: Constrained-Random Stress Fuzz (2k msgs + BP)",
                                            fuzz_frames, sim, 0, sim.current_strat_cfg());
        }

        // ---------------------------------------------------------------------
        // Test 10: L2 Order Book Imbalance (OBI) Micro-Price Alpha
        // ---------------------------------------------------------------------
        {
            sim.set_default_config();
            sim.reset();
            StrategyConfig sc = sim.current_strat_cfg();
            sc.obi_weight_q8 = 512; // +200 ITCH units ($0.02) max micro-price skew
            sim.set_strat_cfg(sc);
            auto frames = load_itch_frames(vectors_dir + "/normal.itch");
            sim.run_frames(frames);
            all_ok &= verify_against_golden("Test 10: L2 OBI Micro-Price Alpha (weight=512)",
                                            frames, sim, 0, sim.current_strat_cfg());
        }

        if (!all_ok) {
            std::cerr << "\nOVERALL VERIFICATION: FAILED\n";
            return 1;
        }
        std::cout << "\nOVERALL VERIFICATION: ALL TESTS PASSED\n";
        return 0;
    }

    if (mode == "bench") {
        sim.set_default_config();
        sim.reset();
        auto frames = load_itch_frames(vectors_dir + "/bench.itch");

        auto t0 = std::chrono::steady_clock::now();
        sim.run_frames(frames, 100, false);
        auto t1 = std::chrono::steady_clock::now();
        double wall_sec = std::chrono::duration<double>(t1 - t0).count();

        if (!verify_against_golden("Benchmark Golden Check",
                                   frames, sim, 0, sim.current_strat_cfg())) {
            return 1;
        }
        print_latency_report("Quant-Standard FPGA T2T Benchmark Profile", sim, frames, wall_sec);
        return 0;
    }

    std::cerr << "Unknown --mode: " << mode << " (expected 'sim' or 'bench')\n";
    return 1;
}
