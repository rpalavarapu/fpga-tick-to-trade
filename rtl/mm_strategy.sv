//------------------------------------------------------------------------------
// File        : mm_strategy.sv
// Description : Zero-floating-point Market Making Strategy Engine with
//               0-cycle combinational Bid fast-path into risk_gate (achieving
//               3-cycle / 9.6 ns @ 312.5 MHz Tick-to-Trade latency).
//               Computes symmetric BBO-centered quotes with Q8.8 fixed-point
//               inventory skew and guards against crossed/one-sided books.
//------------------------------------------------------------------------------
module mm_strategy
    import itch_pkg::*;
    import ouch_pkg::*;
(
    input  logic                 clk,
    input  logic                 rst_n,

    // Strategy Configuration
    input  logic                 cfg_enable,
    input  logic                 cfg_emit_on_change_only,
    input  logic [31:0]          cfg_half_spread,     // In 1e-4 USD units
    input  logic [15:0]          cfg_skew_q8,         // Q8.8 fixed-point skew/share
    input  logic [15:0]          cfg_obi_weight_q8,   // Q8.8 OBI micro-price alpha weight
    input  logic [31:0]          cfg_quote_size,      // Shares per quote
    input  logic [31:0]          cfg_min_spread,      // Min BBO spread to quote

    // Current Signed Net Inventory (Shares)
    input  logic signed [31:0]   net_position,

    // Book Snapshot Input
    input  logic                 in_valid,
    output logic                 in_ready,
    input  book_snapshot_t       in_snap,

    // Order Intent Output (Bid fast-path on cycle 0, Ask on cycle 1)
    output logic                 out_valid,
    input  logic                 out_ready,
    output order_intent_t        out_intent,

    // Telemetry
    output logic [31:0]          stat_quotes_generated,
    output logic [31:0]          stat_crossed_skips
);

    typedef enum logic [0:0] {
        ST_IDLE     = 1'b0,
        ST_SEND_ASK = 1'b1
    } state_e;

    state_e state;

    order_intent_t r_ask_intent;
    logic          last_valid;
    logic [31:0]   last_bid_px;
    logic [31:0]   last_ask_px;

    // -------------------------------------------------------------------------
    // Combinational Fixed-Point Quote Calculation
    // -------------------------------------------------------------------------
    logic               book_ok;
    logic        [32:0] mid_px;
    logic signed [48:0] skew_prod;
    logic signed [40:0] skew_px;
    logic        [32:0] tot_qty;
    logic signed [32:0] diff_qty;
    logic        [5:0]  msb_idx;
    logic        [4:0]  norm_shift;
    logic        [32:0] tot_scaled;
    logic        [4:0]  den_5b;
    logic signed [32:0] diff_scaled;
    logic        [12:0] recip_q12;
    logic signed [46:0] obi_prod;
    logic signed [42:0] obi_q8;
    logic signed [59:0] obi_w_prod;
    logic signed [40:0] obi_skew_px;
    logic signed [41:0] bid_signed;
    logic signed [41:0] ask_signed;

    // 32-entry Reciprocal LUT: round_down(4096 / d) for d in 0..31 (0 dividers)
    function automatic logic [12:0] get_recip_q12(input logic [4:0] d);
        case (d)
            5'd0:  get_recip_q12 = 13'd0;
            5'd1:  get_recip_q12 = 13'd4096;
            5'd2:  get_recip_q12 = 13'd2048;
            5'd3:  get_recip_q12 = 13'd1365;
            5'd4:  get_recip_q12 = 13'd1024;
            5'd5:  get_recip_q12 = 13'd819;
            5'd6:  get_recip_q12 = 13'd682;
            5'd7:  get_recip_q12 = 13'd585;
            5'd8:  get_recip_q12 = 13'd512;
            5'd9:  get_recip_q12 = 13'd455;
            5'd10: get_recip_q12 = 13'd409;
            5'd11: get_recip_q12 = 13'd372;
            5'd12: get_recip_q12 = 13'd341;
            5'd13: get_recip_q12 = 13'd315;
            5'd14: get_recip_q12 = 13'd292;
            5'd15: get_recip_q12 = 13'd273;
            5'd16: get_recip_q12 = 13'd256;
            5'd17: get_recip_q12 = 13'd240;
            5'd18: get_recip_q12 = 13'd227;
            5'd19: get_recip_q12 = 13'd215;
            5'd20: get_recip_q12 = 13'd204;
            5'd21: get_recip_q12 = 13'd195;
            5'd22: get_recip_q12 = 13'd186;
            5'd23: get_recip_q12 = 13'd178;
            5'd24: get_recip_q12 = 13'd170;
            5'd25: get_recip_q12 = 13'd163;
            5'd26: get_recip_q12 = 13'd157;
            5'd27: get_recip_q12 = 13'd151;
            5'd28: get_recip_q12 = 13'd146;
            5'd29: get_recip_q12 = 13'd141;
            5'd30: get_recip_q12 = 13'd136;
            5'd31: get_recip_q12 = 13'd132;
        endcase
    endfunction
    logic               quotes_valid;
    logic        [31:0] target_bid;
    logic        [31:0] target_ask;
    logic               should_emit;
    order_intent_t      comb_bid_intent;

    always_comb begin
        book_ok = cfg_enable
               && in_snap.best_bid_valid
               && in_snap.best_ask_valid
               && !in_snap.crossed_book
               && (in_snap.best_ask_price > in_snap.best_bid_price)
               && ((in_snap.best_ask_price - in_snap.best_bid_price) >= cfg_min_spread);

        mid_px    = ({1'b0, in_snap.best_bid_price} + {1'b0, in_snap.best_ask_price}) >> 1;
        skew_prod = $signed(net_position) * $signed({1'b0, cfg_skew_q8});
        skew_px   = skew_prod[48:8]; // Arithmetic shift right by 8 (Q8.8 -> integer)

        // Zero-divider L2 Order Book Imbalance (OBI) Micro-Price Alpha
        tot_qty  = {1'b0, in_snap.best_bid_qty} + {1'b0, in_snap.best_ask_qty};
        diff_qty = $signed({1'b0, in_snap.best_bid_qty}) - $signed({1'b0, in_snap.best_ask_qty});
        msb_idx  = 6'd0;
        for (int b = 0; b < 33; b++) begin
            if (tot_qty[b]) msb_idx = b[5:0];
        end
        norm_shift  = (msb_idx >= 6'd4) ? (msb_idx[4:0] - 5'd4) : 5'd0;
        tot_scaled  = tot_qty >> norm_shift;
        den_5b      = tot_scaled[4:0];
        diff_scaled = diff_qty >>> norm_shift;
        recip_q12   = get_recip_q12(den_5b);
        obi_prod    = diff_scaled * $signed({1'b0, recip_q12});
        obi_q8      = obi_prod[46:4];
        obi_w_prod  = $signed(obi_q8) * $signed({1'b0, cfg_obi_weight_q8});
        obi_skew_px = obi_w_prod[48:8];

        bid_signed = $signed({9'd0, mid_px}) - $signed({10'd0, cfg_half_spread})
                   - $signed({skew_px[40], skew_px}) + $signed({obi_skew_px[40], obi_skew_px});
        ask_signed = $signed({9'd0, mid_px}) + $signed({10'd0, cfg_half_spread})
                   - $signed({skew_px[40], skew_px}) + $signed({obi_skew_px[40], obi_skew_px});

        quotes_valid = book_ok
                    && (bid_signed > 42'sd0)
                    && (ask_signed > bid_signed)
                    && (ask_signed <= 42'sd4294967295)
                    && (cfg_quote_size > 32'd0);

        target_bid = bid_signed[31:0];
        target_ask = ask_signed[31:0];

        should_emit = quotes_valid
                   && (!cfg_emit_on_change_only
                       || !last_valid
                       || (target_bid != last_bid_px)
                       || (target_ask != last_ask_px));

        comb_bid_intent.is_bid        = 1'b1;
        comb_bid_intent.price         = target_bid;
        comb_bid_intent.qty           = cfg_quote_size;
        comb_bid_intent.src_timestamp = in_snap.timestamp;
        comb_bid_intent.rx_seq_id     = in_snap.rx_seq_id;
    end

    logic _unused_snap;
    assign _unused_snap = &{1'b0, in_snap.stock_locate, in_snap.trigger_evt,
                            in_snap.bids, in_snap.asks, skew_prod[7:0],
                            tot_scaled[32:5], obi_prod[3:0], obi_w_prod[59:49], obi_w_prod[7:0]};

    // Zero-cycle fast-path: in ST_IDLE, Bid intent is presented combinationally
    // to risk_gate so OUCH Beat 0 launches on the very next clock edge.
    always_comb begin
        if (state == ST_SEND_ASK) begin
            out_valid  = 1'b1;
            out_intent = r_ask_intent;
            in_ready   = 1'b0;
        end else begin
            out_valid  = in_valid && should_emit;
            out_intent = comb_bid_intent;
            in_ready   = !should_emit || out_ready;
        end
    end

    // -------------------------------------------------------------------------
    // Sequential State & Ask Staging
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state                 <= ST_IDLE;
            r_ask_intent          <= '0;
            last_valid            <= 1'b0;
            last_bid_px           <= 32'd0;
            last_ask_px           <= 32'd0;
            stat_quotes_generated <= 32'd0;
            stat_crossed_skips    <= 32'd0;
        end else begin
            case (state)
                ST_IDLE: begin
                    if (in_valid && in_ready) begin
                        if (in_snap.crossed_book) begin
                            stat_crossed_skips <= stat_crossed_skips + 32'd1;
                        end

                        if (!book_ok) begin
                            last_valid <= 1'b0;
                        end else if (should_emit) begin
                            // Bid was accepted combinationally by risk_gate this cycle;
                            // stage Ask for ST_SEND_ASK.
                            r_ask_intent.is_bid        <= 1'b0;
                            r_ask_intent.price         <= target_ask;
                            r_ask_intent.qty           <= cfg_quote_size;
                            r_ask_intent.src_timestamp <= in_snap.timestamp;
                            r_ask_intent.rx_seq_id     <= in_snap.rx_seq_id;

                            last_valid            <= 1'b1;
                            last_bid_px           <= target_bid;
                            last_ask_px           <= target_ask;
                            stat_quotes_generated <= stat_quotes_generated + 32'd2;
                            state                 <= ST_SEND_ASK;
                        end
                    end
                end

                ST_SEND_ASK: begin
                    if (out_ready) begin
                        state <= ST_IDLE;
                    end
                end
            endcase
        end
    end

endmodule : mm_strategy
