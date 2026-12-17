//------------------------------------------------------------------------------
// File        : t2t_top.sv
// Description : Top-level integration wrapper for the Ultra-Low-Latency FPGA
//               Tick-to-Trade (T2T) Engine:
//               [64-bit ITCH 5.0] -> itch_parser -> order_book ->
//               mm_strategy -> risk_gate -> [64-bit OUCH 5.0]
//------------------------------------------------------------------------------
module t2t_top
    import itch_pkg::*;
    import ouch_pkg::*;
#(
    parameter int BOOK_DEPTH      = 32,
    parameter int HASH_BITS       = 9,
    parameter int RATE_RING_DEPTH = 32
) (
    input  logic                 clk,
    input  logic                 rst_n,

    // 64-bit Streaming ITCH 5.0 Input
    input  logic                 s_itch_valid,
    output logic                 s_itch_ready,
    input  logic [63:0]          s_itch_data,
    input  logic [7:0]           s_itch_keep,
    input  logic                 s_itch_last,

    // 64-bit Streaming OUCH 5.0 Enter Order Output
    output logic                 m_ouch_valid,
    input  logic                 m_ouch_ready,
    output logic [63:0]          m_ouch_data,
    output logic [7:0]           m_ouch_keep,
    output logic                 m_ouch_last,
    output logic [63:0]          m_ouch_rx_seq_id,
    output logic [31:0]          m_ouch_user_ref_num,

    // Execution / Fill Feedback (updates net inventory)
    input  logic                 fill_valid,
    input  logic                 fill_is_bid, // 1 = Bought, 0 = Sold
    input  logic [31:0]          fill_qty,
    input  logic                 cfg_pos_set_valid,
    input  logic signed [31:0]   cfg_pos_set_val,
    output logic signed [31:0]   net_position_o,

    // Parser Configuration
    input  logic                 cfg_filter_locate,
    input  logic [15:0]          cfg_stock_locate,

    // Market-Making Strategy Configuration
    input  logic                 cfg_strat_enable,
    input  logic                 cfg_emit_on_change_only,
    input  logic [31:0]          cfg_half_spread,
    input  logic [15:0]          cfg_skew_q8,
    input  logic [15:0]          cfg_obi_weight_q8,
    input  logic [31:0]          cfg_quote_size,
    input  logic [31:0]          cfg_min_spread,

    // Pre-Trade Risk Gate Configuration
    input  logic                 cfg_kill_switch,
    input  logic                 cfg_kill_clear,
    input  logic [31:0]          cfg_max_order_size,
    input  logic [31:0]          cfg_max_position,
    input  logic [5:0]           cfg_max_orders_per_win,
    input  logic [31:0]          cfg_window_cycles,
    input  logic [63:0]          cfg_symbol,
    input  logic [31:0]          cfg_time_in_force,

    // Observability Tap: Book BBO & Telemetry
    output logic                 obs_snap_valid,
    output logic [63:0]          obs_snap_rx_seq_id,
    output logic                 obs_snap_crossed,
    output logic                 obs_best_bid_valid,
    output logic [31:0]          obs_best_bid_price,
    output logic [31:0]          obs_best_bid_qty,
    output logic                 obs_best_ask_valid,
    output logic [31:0]          obs_best_ask_price,
    output logic [31:0]          obs_best_ask_qty,

    output logic                 obs_kill_latched,
    output logic                 obs_risk_reject_valid,
    output logic [2:0]           obs_risk_reject_reason,

    output logic [31:0]          stat_msgs_parsed,
    output logic [31:0]          stat_msgs_ignored,
    output logic [31:0]          stat_parse_errors,
    output logic [31:0]          stat_book_updates,
    output logic [31:0]          stat_order_misses,
    output logic [31:0]          stat_table_full,
    output logic [31:0]          stat_cut_through,
    output logic [31:0]          stat_vcam_spills,
    output logic [31:0]          stat_quotes_generated,
    output logic [31:0]          stat_crossed_skips,
    output logic [31:0]          stat_orders_passed,
    output logic [31:0]          stat_rejected_kill,
    output logic [31:0]          stat_rejected_size,
    output logic [31:0]          stat_rejected_pos,
    output logic [31:0]          stat_rejected_rate
);

    // -------------------------------------------------------------------------
    // Inter-Stage Handshake Buses
    // -------------------------------------------------------------------------
    logic           parsed_valid;
    logic           parsed_ready;
    itch_parsed_t   parsed_evt;
    logic           prefetch_valid;
    logic [63:0]    prefetch_order_ref;

    logic           snap_valid;
    logic           snap_ready;
    book_snapshot_t snap_data;

    logic           intent_valid;
    logic           intent_ready;
    order_intent_t  intent_data;

    risk_reason_e   risk_reason_enum;

    // -------------------------------------------------------------------------
    // Signed Net Inventory Register
    // -------------------------------------------------------------------------
    logic signed [31:0] net_position;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            net_position <= 32'sd0;
        end else if (cfg_pos_set_valid) begin
            net_position <= cfg_pos_set_val;
        end else if (fill_valid) begin
            if (fill_is_bid) begin
                net_position <= net_position + $signed(fill_qty);
            end else begin
                net_position <= net_position - $signed(fill_qty);
            end
        end
    end

    assign net_position_o = net_position;

    // -------------------------------------------------------------------------
    // Stage 1: ITCH 5.0 Zero-Bubble Parser
    // -------------------------------------------------------------------------
    itch_parser u_itch_parser (
        .clk                (clk),
        .rst_n              (rst_n),
        .cfg_filter_locate  (cfg_filter_locate),
        .cfg_stock_locate   (cfg_stock_locate),
        .in_valid           (s_itch_valid),
        .in_ready           (s_itch_ready),
        .in_data            (s_itch_data),
        .in_keep            (s_itch_keep),
        .in_last            (s_itch_last),
        .out_valid          (parsed_valid),
        .out_ready          (parsed_ready),
        .out_evt            (parsed_evt),
        .prefetch_valid     (prefetch_valid),
        .prefetch_order_ref (prefetch_order_ref),
        .stat_msgs_parsed   (stat_msgs_parsed),
        .stat_msgs_ignored  (stat_msgs_ignored),
        .stat_parse_errors  (stat_parse_errors)
    );

    // -------------------------------------------------------------------------
    // Stage 2: Hardware Top-5 L2 Order Book + Order-ID Hash Table + Victim CAM
    // -------------------------------------------------------------------------
    order_book #(
        .BOOK_DEPTH (BOOK_DEPTH),
        .HASH_BITS  (HASH_BITS)
    ) u_order_book (
        .clk                (clk),
        .rst_n              (rst_n),
        .in_valid           (parsed_valid),
        .in_ready           (parsed_ready),
        .in_evt             (parsed_evt),
        .prefetch_valid     (prefetch_valid),
        .prefetch_order_ref (prefetch_order_ref),
        .out_valid          (snap_valid),
        .out_ready          (snap_ready),
        .out_snap           (snap_data),
        .stat_book_updates  (stat_book_updates),
        .stat_order_misses  (stat_order_misses),
        .stat_table_full    (stat_table_full),
        .stat_cut_through   (stat_cut_through),
        .stat_vcam_spills   (stat_vcam_spills)
    );

    // -------------------------------------------------------------------------
    // Stage 3: Market-Making Quoting Strategy (Fixed-Point Inventory Skew)
    // -------------------------------------------------------------------------
    mm_strategy u_mm_strategy (
        .clk                     (clk),
        .rst_n                   (rst_n),
        .cfg_enable              (cfg_strat_enable),
        .cfg_emit_on_change_only (cfg_emit_on_change_only),
        .cfg_half_spread         (cfg_half_spread),
        .cfg_skew_q8             (cfg_skew_q8),
        .cfg_obi_weight_q8       (cfg_obi_weight_q8),
        .cfg_quote_size          (cfg_quote_size),
        .cfg_min_spread          (cfg_min_spread),
        .net_position            (net_position),
        .in_valid                (snap_valid),
        .in_ready                (snap_ready),
        .in_snap                 (snap_data),
        .out_valid               (intent_valid),
        .out_ready               (intent_ready),
        .out_intent              (intent_data),
        .stat_quotes_generated   (stat_quotes_generated),
        .stat_crossed_skips      (stat_crossed_skips)
    );

    // -------------------------------------------------------------------------
    // Stage 4: Pre-Trade Risk Gate & OUCH 5.0 Serializer
    // -------------------------------------------------------------------------
    risk_gate #(
        .RATE_RING_DEPTH (RATE_RING_DEPTH)
    ) u_risk_gate (
        .clk                    (clk),
        .rst_n                  (rst_n),
        .cfg_kill_switch        (cfg_kill_switch),
        .cfg_kill_clear         (cfg_kill_clear),
        .cfg_max_order_size     (cfg_max_order_size),
        .cfg_max_position       (cfg_max_position),
        .cfg_max_orders_per_win (cfg_max_orders_per_win),
        .cfg_window_cycles      (cfg_window_cycles),
        .cfg_symbol             (cfg_symbol),
        .cfg_time_in_force      (cfg_time_in_force),
        .net_position           (net_position),
        .in_valid               (intent_valid),
        .in_ready               (intent_ready),
        .in_intent              (intent_data),
        .out_valid              (m_ouch_valid),
        .out_ready              (m_ouch_ready),
        .out_data               (m_ouch_data),
        .out_keep               (m_ouch_keep),
        .out_last               (m_ouch_last),
        .out_rx_seq_id          (m_ouch_rx_seq_id),
        .out_user_ref_num       (m_ouch_user_ref_num),
        .kill_latched           (obs_kill_latched),
        .risk_reject_valid      (obs_risk_reject_valid),
        .risk_reject_reason     (risk_reason_enum),
        .stat_orders_passed     (stat_orders_passed),
        .stat_rejected_kill     (stat_rejected_kill),
        .stat_rejected_size     (stat_rejected_size),
        .stat_rejected_pos      (stat_rejected_pos),
        .stat_rejected_rate     (stat_rejected_rate)
    );

    // -------------------------------------------------------------------------
    // Observability Tap Assignments
    // -------------------------------------------------------------------------
    assign obs_snap_valid         = snap_valid && snap_ready;
    assign obs_snap_rx_seq_id     = snap_data.rx_seq_id;
    assign obs_snap_crossed       = snap_data.crossed_book;
    assign obs_best_bid_valid     = snap_data.best_bid_valid;
    assign obs_best_bid_price     = snap_data.best_bid_price;
    assign obs_best_bid_qty       = snap_data.best_bid_qty;
    assign obs_best_ask_valid     = snap_data.best_ask_valid;
    assign obs_best_ask_price     = snap_data.best_ask_price;
    assign obs_best_ask_qty       = snap_data.best_ask_qty;
    assign obs_risk_reject_reason = risk_reason_enum;

endmodule : t2t_top
