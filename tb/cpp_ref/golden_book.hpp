#pragma once

#include <cstdint>
#include <cstring>
#include <fstream>
#include <functional>
#include <map>
#include <optional>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace t2t_ref {

// -----------------------------------------------------------------------------
// Big-Endian Wire Helpers
// -----------------------------------------------------------------------------
inline uint16_t read_be16(const uint8_t* p) {
    return (static_cast<uint16_t>(p[0]) << 8) | static_cast<uint16_t>(p[1]);
}

inline uint32_t read_be32(const uint8_t* p) {
    return (static_cast<uint32_t>(p[0]) << 24) |
           (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8)  |
            static_cast<uint32_t>(p[3]);
}

inline uint64_t read_be48(const uint8_t* p) {
    uint64_t v = 0;
    for (int i = 0; i < 6; ++i) {
        v = (v << 8) | static_cast<uint64_t>(p[i]);
    }
    return v;
}

inline uint64_t read_be64(const uint8_t* p) {
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) {
        v = (v << 8) | static_cast<uint64_t>(p[i]);
    }
    return v;
}

// -----------------------------------------------------------------------------
// Framed ITCH 5.0 Stream Loader ([uint16_be len][payload])
// -----------------------------------------------------------------------------
inline std::vector<std::vector<uint8_t>> load_itch_frames(const std::string& path) {
    std::ifstream ifs(path, std::ios::binary);
    if (!ifs.is_open()) {
        throw std::runtime_error("Failed to open ITCH file: " + path);
    }
    std::vector<std::vector<uint8_t>> frames;
    uint8_t len_buf[2];
    while (ifs.read(reinterpret_cast<char*>(len_buf), 2)) {
        uint16_t len = read_be16(len_buf);
        std::vector<uint8_t> payload(len);
        if (!ifs.read(reinterpret_cast<char*>(payload.data()), len)) {
            throw std::runtime_error("Truncated ITCH payload in file: " + path);
        }
        frames.push_back(std::move(payload));
    }
    return frames;
}

// -----------------------------------------------------------------------------
// Parsed ITCH 5.0 Event
// -----------------------------------------------------------------------------
enum class ItchEvtType {
    NONE = 0,
    ADD,
    EXEC,
    CANCEL,
    DELETE,
    REPLACE
};

struct ItchEvent {
    ItchEvtType type = ItchEvtType::NONE;
    uint16_t stock_locate = 0;
    uint16_t tracking_num = 0;
    uint64_t timestamp = 0;
    uint64_t order_ref = 0;
    uint64_t new_order_ref = 0;
    bool is_bid = false;
    uint32_t qty = 0;
    uint32_t price = 0;
    uint64_t rx_seq_id = 0;
};

inline std::optional<ItchEvent> decode_itch_frame(
    const std::vector<uint8_t>& buf,
    uint64_t rx_seq_id,
    bool filter_locate,
    uint16_t target_locate
) {
    if (buf.size() < 11) return std::nullopt;
    const uint8_t* p = buf.data();
    uint8_t mtype = p[0];
    uint16_t locate = read_be16(p + 1);
    uint16_t tracking = read_be16(p + 3);
    uint64_t ts = read_be48(p + 5);

    if (filter_locate && locate != target_locate) {
        return std::nullopt;
    }

    ItchEvent ev;
    ev.stock_locate = locate;
    ev.tracking_num = tracking;
    ev.timestamp = ts;
    ev.rx_seq_id = rx_seq_id;

    switch (mtype) {
        case 'A':
        case 'F': {
            if ((mtype == 'A' && buf.size() != 36) || (mtype == 'F' && buf.size() != 40)) {
                return std::nullopt;
            }
            ev.type = ItchEvtType::ADD;
            ev.order_ref = read_be64(p + 11);
            ev.is_bid = (p[19] == 'B');
            ev.qty = read_be32(p + 20);
            ev.price = read_be32(p + 32);
            return ev;
        }
        case 'E': {
            if (buf.size() != 31) return std::nullopt;
            ev.type = ItchEvtType::EXEC;
            ev.order_ref = read_be64(p + 11);
            ev.qty = read_be32(p + 19);
            return ev;
        }
        case 'X': {
            if (buf.size() != 23) return std::nullopt;
            ev.type = ItchEvtType::CANCEL;
            ev.order_ref = read_be64(p + 11);
            ev.qty = read_be32(p + 19);
            return ev;
        }
        case 'D': {
            if (buf.size() != 19) return std::nullopt;
            ev.type = ItchEvtType::DELETE;
            ev.order_ref = read_be64(p + 11);
            return ev;
        }
        case 'U': {
            if (buf.size() != 35) return std::nullopt;
            ev.type = ItchEvtType::REPLACE;
            ev.order_ref = read_be64(p + 11);
            ev.new_order_ref = read_be64(p + 19);
            ev.qty = read_be32(p + 27);
            ev.price = read_be32(p + 31);
            return ev;
        }
        default:
            return std::nullopt;
    }
}

// -----------------------------------------------------------------------------
// Golden L2 Order Book (Matches RTL order_book.sv Top-5 BBO)
// -----------------------------------------------------------------------------
struct BookLevel {
    bool valid = false;
    uint32_t price = 0;
    uint32_t qty = 0;
    uint16_t order_count = 0;
};

struct BookSnapshot {
    uint64_t timestamp = 0;
    uint64_t rx_seq_id = 0;
    bool crossed_book = false;
    bool best_bid_valid = false;
    uint32_t best_bid_price = 0;
    uint32_t best_bid_qty = 0;
    bool best_ask_valid = false;
    uint32_t best_ask_price = 0;
    uint32_t best_ask_qty = 0;
};

class GoldenOrderBook {
public:
    struct OrderEntry {
        bool is_bid = false;
        uint32_t price = 0;
        uint32_t qty = 0;
    };

    void reset() {
        orders_.clear();
        bids_.clear();
        asks_.clear();
    }

    std::optional<BookSnapshot> apply(const ItchEvent& ev) {
        switch (ev.type) {
            case ItchEvtType::ADD: {
                if (ev.qty == 0) return std::nullopt;
                if (orders_.find(ev.order_ref) == orders_.end()) {
                    orders_[ev.order_ref] = OrderEntry{ev.is_bid, ev.price, ev.qty};
                }
                add_level_qty(ev.is_bid, ev.price, ev.qty);
                return snapshot(ev);
            }
            case ItchEvtType::EXEC:
            case ItchEvtType::CANCEL: {
                auto it = orders_.find(ev.order_ref);
                if (it == orders_.end()) return std::nullopt;
                uint32_t d_qty = (ev.qty >= it->second.qty) ? it->second.qty : ev.qty;
                uint32_t rem = it->second.qty - d_qty;
                bool is_bid = it->second.is_bid;
                uint32_t px = it->second.price;
                bool gone = (rem == 0);
                if (gone) {
                    orders_.erase(it);
                } else {
                    it->second.qty = rem;
                }
                sub_level_qty(is_bid, px, d_qty, gone);
                return snapshot(ev);
            }
            case ItchEvtType::DELETE: {
                auto it = orders_.find(ev.order_ref);
                if (it == orders_.end()) return std::nullopt;
                bool is_bid = it->second.is_bid;
                uint32_t px = it->second.price;
                uint32_t qty = it->second.qty;
                orders_.erase(it);
                sub_level_qty(is_bid, px, qty, true);
                return snapshot(ev);
            }
            case ItchEvtType::REPLACE: {
                auto it = orders_.find(ev.order_ref);
                if (it == orders_.end()) return std::nullopt;
                bool is_bid = it->second.is_bid;
                uint32_t old_px = it->second.price;
                uint32_t old_qty = it->second.qty;
                orders_.erase(it);
                sub_level_qty(is_bid, old_px, old_qty, true);
                if (ev.qty > 0) {
                    orders_[ev.new_order_ref] = OrderEntry{is_bid, ev.price, ev.qty};
                    add_level_qty(is_bid, ev.price, ev.qty);
                    return snapshot(ev);
                }
                return std::nullopt;
            }
            default:
                return std::nullopt;
        }
    }

    BookSnapshot snapshot(const ItchEvent& ev) const {
        BookSnapshot s;
        s.timestamp = ev.timestamp;
        s.rx_seq_id = ev.rx_seq_id;
        if (!bids_.empty()) {
            const auto& b = bids_.begin()->second;
            s.best_bid_valid = true;
            s.best_bid_price = b.price;
            s.best_bid_qty = b.qty;
        }
        if (!asks_.empty()) {
            const auto& a = asks_.begin()->second;
            s.best_ask_valid = true;
            s.best_ask_price = a.price;
            s.best_ask_qty = a.qty;
        }
        s.crossed_book = s.best_bid_valid && s.best_ask_valid &&
                         (s.best_bid_price >= s.best_ask_price);
        return s;
    }

private:
    void add_level_qty(bool is_bid, uint32_t px, uint32_t qty) {
        if (is_bid) {
            auto& lvl = bids_[px];
            lvl.valid = true;
            lvl.price = px;
            lvl.qty += qty;
            lvl.order_count += 1;
        } else {
            auto& lvl = asks_[px];
            lvl.valid = true;
            lvl.price = px;
            lvl.qty += qty;
            lvl.order_count += 1;
        }
    }

    template <typename MapT>
    static void sub_from_map(MapT& m, uint32_t px, uint32_t qty, bool dec_cnt) {
        auto it = m.find(px);
        if (it == m.end()) return;
        uint32_t rem = (it->second.qty > qty) ? (it->second.qty - qty) : 0;
        if (rem == 0) {
            m.erase(it);
        } else {
            it->second.qty = rem;
            if (dec_cnt && it->second.order_count > 0) {
                it->second.order_count -= 1;
            }
        }
    }

    void sub_level_qty(bool is_bid, uint32_t px, uint32_t qty, bool dec_cnt) {
        if (is_bid) {
            sub_from_map(bids_, px, qty, dec_cnt);
        } else {
            sub_from_map(asks_, px, qty, dec_cnt);
        }
    }

    std::unordered_map<uint64_t, OrderEntry> orders_;
    std::map<uint32_t, BookLevel, std::greater<uint32_t>> bids_;
    std::map<uint32_t, BookLevel, std::less<uint32_t>> asks_;
};

// -----------------------------------------------------------------------------
// Golden Market-Making Strategy (Bit-Exact Fixed-Point Match to mm_strategy.sv)
// -----------------------------------------------------------------------------
struct StrategyConfig {
    bool enable = true;
    bool emit_on_change_only = true;
    uint32_t half_spread = 100;
    uint16_t skew_q8 = 256;
    uint16_t obi_weight_q8 = 0;
    uint32_t quote_size = 50;
    uint32_t min_spread = 0;
};

struct OrderIntent {
    bool is_bid = false;
    uint32_t price = 0;
    uint32_t qty = 0;
    uint64_t rx_seq_id = 0;
};

class GoldenStrategy {
public:
    void reset() {
        last_valid_ = false;
        last_bid_px_ = 0;
        last_ask_px_ = 0;
        crossed_skips_ = 0;
    }

    std::vector<OrderIntent> on_snapshot(
        const BookSnapshot& snap,
        int32_t net_position,
        const StrategyConfig& cfg
    ) {
        if (snap.crossed_book) {
            crossed_skips_++;
        }

        bool book_ok = cfg.enable &&
                       snap.best_bid_valid &&
                       snap.best_ask_valid &&
                       !snap.crossed_book &&
                       (snap.best_ask_price > snap.best_bid_price) &&
                       ((snap.best_ask_price - snap.best_bid_price) >= cfg.min_spread);

        if (!book_ok) {
            last_valid_ = false;
            return {};
        }

        uint64_t mid = (static_cast<uint64_t>(snap.best_bid_price) +
                        static_cast<uint64_t>(snap.best_ask_price)) >> 1;
        int64_t skew_prod = static_cast<int64_t>(net_position) *
                            static_cast<int64_t>(cfg.skew_q8);
        // Exact arithmetic right shift matching SV signed >>> 8
        auto arshift = [](int64_t val, int sh) -> int64_t {
            if (sh <= 0) return val;
            int64_t mask = (1LL << sh) - 1;
            return (val >= 0) ? (val >> sh) : -((-val + mask) >> sh);
        };
        int64_t skew_px = arshift(skew_prod, 8);

        // Bit-exact L2 OBI Micro-Price Alpha matching mm_strategy.sv LUT
        static constexpr uint16_t RECIP_Q12[32] = {
            0, 4096, 2048, 1365, 1024, 819, 682, 585,
            512, 455, 409, 372, 341, 315, 292, 273,
            256, 240, 227, 215, 204, 195, 186, 178,
            170, 163, 157, 151, 146, 141, 136, 132
        };
        uint64_t tot_qty = static_cast<uint64_t>(snap.best_bid_qty) +
                           static_cast<uint64_t>(snap.best_ask_qty);
        int64_t diff_qty = static_cast<int64_t>(snap.best_bid_qty) -
                           static_cast<int64_t>(snap.best_ask_qty);
        int msb = 0;
        for (int b = 0; b < 33; ++b) {
            if ((tot_qty >> b) & 1ULL) msb = b;
        }
        int norm_shift = (msb >= 4) ? (msb - 4) : 0;
        uint32_t den_5b = static_cast<uint32_t>((tot_qty >> norm_shift) & 0x1FULL);
        int64_t diff_scaled = arshift(diff_qty, norm_shift);
        int64_t obi_prod = diff_scaled * static_cast<int64_t>(RECIP_Q12[den_5b]);
        int64_t obi_q8 = arshift(obi_prod, 4);
        int64_t obi_skew_px = arshift(obi_q8 * static_cast<int64_t>(cfg.obi_weight_q8), 8);

        int64_t bid_s = static_cast<int64_t>(mid) - static_cast<int64_t>(cfg.half_spread) - skew_px + obi_skew_px;
        int64_t ask_s = static_cast<int64_t>(mid) + static_cast<int64_t>(cfg.half_spread) - skew_px + obi_skew_px;

        bool quotes_valid = (bid_s > 0) &&
                            (ask_s > bid_s) &&
                            (ask_s <= 0xFFFFFFFFLL) &&
                            (cfg.quote_size > 0);
        if (!quotes_valid) {
            return {};
        }

        uint32_t target_bid = static_cast<uint32_t>(bid_s);
        uint32_t target_ask = static_cast<uint32_t>(ask_s);

        bool should_emit = !cfg.emit_on_change_only ||
                           !last_valid_ ||
                           (target_bid != last_bid_px_) ||
                           (target_ask != last_ask_px_);

        if (!should_emit) {
            return {};
        }

        last_valid_ = true;
        last_bid_px_ = target_bid;
        last_ask_px_ = target_ask;

        return {
            OrderIntent{true, target_bid, cfg.quote_size, snap.rx_seq_id},
            OrderIntent{false, target_ask, cfg.quote_size, snap.rx_seq_id}
        };
    }

    uint32_t crossed_skips() const { return crossed_skips_; }

private:
    bool last_valid_ = false;
    uint32_t last_bid_px_ = 0;
    uint32_t last_ask_px_ = 0;
    uint32_t crossed_skips_ = 0;
};

// -----------------------------------------------------------------------------
// OUCH 5.0 Enter Order Wire Decoder (36 bytes)
// -----------------------------------------------------------------------------
struct OuchEnterOrder {
    char msg_type = 0;
    uint32_t user_ref_num = 0;
    char side = 0;
    uint32_t qty = 0;
    std::string symbol;
    uint64_t price = 0;
    uint32_t time_in_force = 0;
    char display = 0;
    char capacity = 0;
    char iso_flag = 0;
    char cross_type = 0;
    uint16_t appendage_len = 0;

    static OuchEnterOrder decode(const std::vector<uint8_t>& raw) {
        if (raw.size() != 36) {
            throw std::runtime_error("Invalid OUCH 5.0 Enter Order length: " +
                                     std::to_string(raw.size()));
        }
        const uint8_t* p = raw.data();
        OuchEnterOrder o;
        o.msg_type = static_cast<char>(p[0]);
        o.user_ref_num = read_be32(p + 1);
        o.side = static_cast<char>(p[5]);
        o.qty = read_be32(p + 6);
        o.symbol.assign(reinterpret_cast<const char*>(p + 10), 8);
        o.price = read_be64(p + 18);
        o.time_in_force = read_be32(p + 26);
        o.display = static_cast<char>(p[30]);
        o.capacity = static_cast<char>(p[31]);
        o.iso_flag = static_cast<char>(p[32]);
        o.cross_type = static_cast<char>(p[33]);
        o.appendage_len = read_be16(p + 34);
        return o;
    }
};

} // namespace t2t_ref
