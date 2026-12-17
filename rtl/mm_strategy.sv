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
    logic signed [41:0] bid_signed;
    logic signed [41:0] ask_signed;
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

        bid_signed = $signed({9'd0, mid_px}) - $signed({10'd0, cfg_half_spread}) - $signed({skew_px[40], skew_px});
        ask_signed = $signed({9'd0, mid_px}) + $signed({10'd0, cfg_half_spread}) - $signed({skew_px[40], skew_px});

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
                            in_snap.best_bid_qty, in_snap.best_ask_qty,
                            in_snap.bids, in_snap.asks, skew_prod[7:0]};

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
