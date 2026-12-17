//------------------------------------------------------------------------------
// File        : t2t_soc_top.sv
// Description : Full Network & Host Control SoC Wrapper for the T2T Engine:
//               - moldudp64_rx : 64-bit UDP/MoldUDP64 depacketizer
//               - t2t_csr      : AXI4-Lite slave control & telemetry registers
//               - t2t_top      : Core Tick-to-Trade pipeline
//               - HW Timestamp : Cycle-accurate ingress-to-egress latency tracker
//------------------------------------------------------------------------------
module t2t_soc_top #(
    parameter int BOOK_DEPTH      = 32,
    parameter int HASH_BITS       = 9,
    parameter int RATE_RING_DEPTH = 32
) (
    input  logic               clk,
    input  logic               rst_n,

    // 64-bit Streaming UDP Payload Input (MoldUDP64, active when CTRL[5]=1)
    input  logic               s_udp_valid,
    output logic               s_udp_ready,
    input  logic [63:0]        s_udp_data,
    input  logic [7:0]         s_udp_keep,
    input  logic               s_udp_last,

    // 64-bit Direct Framed ITCH 5.0 Input (active when CTRL[5]=0)
    input  logic               s_itch_valid,
    output logic               s_itch_ready,
    input  logic [63:0]        s_itch_data,
    input  logic [7:0]         s_itch_keep,
    input  logic               s_itch_last,

    // 64-bit Streaming OUCH 5.0 Enter Order Output
    output logic               m_ouch_valid,
    input  logic               m_ouch_ready,
    output logic [63:0]        m_ouch_data,
    output logic [7:0]         m_ouch_keep,
    output logic               m_ouch_last,
    output logic [63:0]        m_ouch_rx_seq_id,
    output logic [31:0]        m_ouch_user_ref_num,

    // Execution / Fill Feedback
    input  logic               fill_valid,
    input  logic               fill_is_bid,
    input  logic [31:0]        fill_qty,

    // AXI4-Lite Slave Control & Telemetry Interface
    input  logic [7:0]         s_axil_awaddr,
    input  logic               s_axil_awvalid,
    output logic               s_axil_awready,
    input  logic [31:0]        s_axil_wdata,
    input  logic [3:0]         s_axil_wstrb,
    input  logic               s_axil_wvalid,
    output logic               s_axil_wready,
    output logic [1:0]         s_axil_bresp,
    output logic               s_axil_bvalid,
    input  logic               s_axil_bready,

    input  logic [7:0]         s_axil_araddr,
    input  logic               s_axil_arvalid,
    output logic               s_axil_arready,
    output logic [31:0]        s_axil_rdata,
    output logic [1:0]         s_axil_rresp,
    output logic               s_axil_rvalid,
    input  logic               s_axil_rready,

    // Observability Taps
    output logic               obs_snap_valid,
    output logic [63:0]        obs_snap_rx_seq_id,
    output logic               obs_snap_crossed,
    output logic               obs_best_bid_valid,
    output logic [31:0]        obs_best_bid_price,
    output logic [31:0]        obs_best_bid_qty,
    output logic               obs_best_ask_valid,
    output logic [31:0]        obs_best_ask_price,
    output logic [31:0]        obs_best_ask_qty,
    output logic signed [31:0] net_position_o,
    output logic               obs_kill_latched,
    output logic               obs_risk_reject_valid,
    output logic [2:0]         obs_risk_reject_reason,
    output logic [31:0]        hw_last_t2t_cycles,
    output logic [31:0]        hw_min_t2t_cycles,
    output logic [31:0]        hw_max_t2t_cycles
);

    // CSR Configuration Wires
    logic               cfg_strat_enable;
    logic               cfg_emit_on_change_only;
    logic               cfg_filter_locate;
    logic               cfg_kill_switch;
    logic               cfg_kill_clear;
    logic               cfg_use_mold_rx;
    logic [15:0]        cfg_stock_locate;
    logic [31:0]        cfg_half_spread;
    logic [15:0]        cfg_skew_q8;
    logic [15:0]        cfg_obi_weight_q8;
    logic [31:0]        cfg_quote_size;
    logic [31:0]        cfg_min_spread;
    logic [31:0]        cfg_max_order_size;
    logic [31:0]        cfg_max_position;
    logic [5:0]         cfg_max_orders_per_win;
    logic [31:0]        cfg_window_cycles;
    logic [63:0]        cfg_symbol;
    logic [31:0]        cfg_time_in_force;
    logic               cfg_pos_set_valid;
    logic signed [31:0] cfg_pos_set_val;

    // Telemetry Wires
    logic [31:0] stat_msgs_parsed;
    logic [31:0] stat_msgs_ignored;
    logic [31:0] stat_parse_errors;
    logic [31:0] stat_book_updates;
    logic [31:0] stat_order_misses;
    logic [31:0] stat_table_full;
    logic [31:0] stat_cut_through;
    logic [31:0] stat_vcam_spills;
    logic [31:0] stat_quotes_generated;
    logic [31:0] stat_crossed_skips;
    logic [31:0] stat_orders_passed;
    logic [31:0] stat_rejected_kill;
    logic [31:0] stat_rejected_size;
    logic [31:0] stat_rejected_pos;
    logic [31:0] stat_rejected_rate;
    logic [31:0] stat_udp_packets;
    logic [31:0] stat_mold_msgs;
    logic [31:0] stat_mold_seq_gaps;

    logic _unused_stats;
    assign _unused_stats = &{1'b0, stat_msgs_ignored, stat_parse_errors, stat_order_misses,
                             stat_table_full, stat_quotes_generated, stat_crossed_skips,
                             stat_udp_packets};

    // MoldUDP64 RX -> Core ITCH Mux
    logic        mold_itch_valid;
    logic        mold_itch_ready;
    logic [63:0] mold_itch_data;
    logic [7:0]  mold_itch_keep;
    logic        mold_itch_last;

    logic        mux_itch_valid;
    logic        mux_itch_ready;
    logic [63:0] mux_itch_data;
    logic [7:0]  mux_itch_keep;
    logic        mux_itch_last;

    moldudp64_rx u_moldudp64_rx (
        .clk                (clk),
        .rst_n              (rst_n),
        .s_udp_valid        (s_udp_valid),
        .s_udp_ready        (s_udp_ready),
        .s_udp_data         (s_udp_data),
        .s_udp_keep         (s_udp_keep),
        .s_udp_last         (s_udp_last),
        .m_itch_valid       (mold_itch_valid),
        .m_itch_ready       (mold_itch_ready),
        .m_itch_data        (mold_itch_data),
        .m_itch_keep        (mold_itch_keep),
        .m_itch_last        (mold_itch_last),
        .stat_udp_packets   (stat_udp_packets),
        .stat_mold_msgs     (stat_mold_msgs),
        .stat_mold_seq_gaps (stat_mold_seq_gaps)
    );

    assign mux_itch_valid  = cfg_use_mold_rx ? mold_itch_valid : s_itch_valid;
    assign mux_itch_data   = cfg_use_mold_rx ? mold_itch_data  : s_itch_data;
    assign mux_itch_keep   = cfg_use_mold_rx ? mold_itch_keep  : s_itch_keep;
    assign mux_itch_last   = cfg_use_mold_rx ? mold_itch_last  : s_itch_last;
    assign mold_itch_ready = cfg_use_mold_rx ? mux_itch_ready  : 1'b0;
    assign s_itch_ready    = cfg_use_mold_rx ? 1'b0            : mux_itch_ready;

    // -------------------------------------------------------------------------
    // Hardware Ingress-to-Egress Timestamping Engine
    // -------------------------------------------------------------------------
    logic [31:0] hw_cycle_cnt;
    logic [31:0] rx_ts_table [0:63];
    logic [63:0] hw_rx_seq;
    logic        ouch_in_frame;
    logic        ts_any_measured;
    logic [63:0] last_measured_seq;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hw_cycle_cnt       <= 32'd0;
            hw_rx_seq          <= 64'd0;
            ouch_in_frame      <= 1'b0;
            ts_any_measured    <= 1'b0;
            last_measured_seq  <= 64'd0;
            hw_last_t2t_cycles <= 32'd0;
            hw_min_t2t_cycles  <= 32'hFFFF_FFFF;
            hw_max_t2t_cycles  <= 32'd0;
            for (int i = 0; i < 64; i++) begin
                rx_ts_table[i] <= 32'd0;
            end
        end else begin
            hw_cycle_cnt <= hw_cycle_cnt + 32'd1;

            if (mux_itch_valid && mux_itch_ready && mux_itch_last) begin
                rx_ts_table[hw_rx_seq[5:0]] <= hw_cycle_cnt;
                hw_rx_seq                   <= hw_rx_seq + 64'd1;
            end

            if (m_ouch_valid && m_ouch_ready) begin
                if (!ouch_in_frame) begin
                    logic [31:0] lat;
                    lat = hw_cycle_cnt - rx_ts_table[m_ouch_rx_seq_id[5:0]];
                    hw_last_t2t_cycles <= lat;

                    if (!ts_any_measured || (m_ouch_rx_seq_id != last_measured_seq)) begin
                        ts_any_measured   <= 1'b1;
                        last_measured_seq <= m_ouch_rx_seq_id;
                        if (lat < hw_min_t2t_cycles) hw_min_t2t_cycles <= lat;
                        if (lat > hw_max_t2t_cycles) hw_max_t2t_cycles <= lat;
                    end
                end
                ouch_in_frame <= !m_ouch_last;
            end
        end
    end

    // -------------------------------------------------------------------------
    // AXI4-Lite CSR Control & Telemetry Plane
    // -------------------------------------------------------------------------
    t2t_csr u_t2t_csr (
        .clk                     (clk),
        .rst_n                   (rst_n),
        .s_axil_awaddr           (s_axil_awaddr),
        .s_axil_awvalid          (s_axil_awvalid),
        .s_axil_awready          (s_axil_awready),
        .s_axil_wdata            (s_axil_wdata),
        .s_axil_wstrb            (s_axil_wstrb),
        .s_axil_wvalid           (s_axil_wvalid),
        .s_axil_wready           (s_axil_wready),
        .s_axil_bresp            (s_axil_bresp),
        .s_axil_bvalid           (s_axil_bvalid),
        .s_axil_bready           (s_axil_bready),
        .s_axil_araddr           (s_axil_araddr),
        .s_axil_arvalid          (s_axil_arvalid),
        .s_axil_arready          (s_axil_arready),
        .s_axil_rdata            (s_axil_rdata),
        .s_axil_rresp            (s_axil_rresp),
        .s_axil_rvalid           (s_axil_rvalid),
        .s_axil_rready           (s_axil_rready),
        .cfg_strat_enable        (cfg_strat_enable),
        .cfg_emit_on_change_only (cfg_emit_on_change_only),
        .cfg_filter_locate       (cfg_filter_locate),
        .cfg_kill_switch         (cfg_kill_switch),
        .cfg_kill_clear          (cfg_kill_clear),
        .cfg_use_mold_rx         (cfg_use_mold_rx),
        .cfg_stock_locate        (cfg_stock_locate),
        .cfg_half_spread         (cfg_half_spread),
        .cfg_skew_q8             (cfg_skew_q8),
        .cfg_obi_weight_q8       (cfg_obi_weight_q8),
        .cfg_quote_size          (cfg_quote_size),
        .cfg_min_spread          (cfg_min_spread),
        .cfg_max_order_size      (cfg_max_order_size),
        .cfg_max_position        (cfg_max_position),
        .cfg_max_orders_per_win  (cfg_max_orders_per_win),
        .cfg_window_cycles       (cfg_window_cycles),
        .cfg_symbol              (cfg_symbol),
        .cfg_time_in_force       (cfg_time_in_force),
        .cfg_pos_set_valid       (cfg_pos_set_valid),
        .cfg_pos_set_val         (cfg_pos_set_val),
        .obs_kill_latched        (obs_kill_latched),
        .obs_snap_crossed        (obs_snap_crossed),
        .net_position_i          (net_position_o),
        .stat_msgs_parsed        (stat_msgs_parsed),
        .stat_book_updates       (stat_book_updates),
        .stat_orders_passed      (stat_orders_passed),
        .stat_rejected_kill      (stat_rejected_kill),
        .stat_rejected_size      (stat_rejected_size),
        .stat_rejected_pos       (stat_rejected_pos),
        .stat_rejected_rate      (stat_rejected_rate),
        .stat_cut_through        (stat_cut_through),
        .stat_vcam_spills        (stat_vcam_spills),
        .stat_mold_msgs          (stat_mold_msgs),
        .stat_mold_seq_gaps      (stat_mold_seq_gaps),
        .hw_last_t2t_cycles      (hw_last_t2t_cycles),
        .hw_min_t2t_cycles       (hw_min_t2t_cycles),
        .hw_max_t2t_cycles       (hw_max_t2t_cycles)
    );

    // -------------------------------------------------------------------------
    // Core Tick-to-Trade Engine
    // -------------------------------------------------------------------------
    t2t_top #(
        .BOOK_DEPTH      (BOOK_DEPTH),
        .HASH_BITS       (HASH_BITS),
        .RATE_RING_DEPTH (RATE_RING_DEPTH)
    ) u_t2t_top (
        .clk                     (clk),
        .rst_n                   (rst_n),
        .s_itch_valid            (mux_itch_valid),
        .s_itch_ready            (mux_itch_ready),
        .s_itch_data             (mux_itch_data),
        .s_itch_keep             (mux_itch_keep),
        .s_itch_last             (mux_itch_last),
        .m_ouch_valid            (m_ouch_valid),
        .m_ouch_ready            (m_ouch_ready),
        .m_ouch_data             (m_ouch_data),
        .m_ouch_keep             (m_ouch_keep),
        .m_ouch_last             (m_ouch_last),
        .m_ouch_rx_seq_id        (m_ouch_rx_seq_id),
        .m_ouch_user_ref_num     (m_ouch_user_ref_num),
        .fill_valid              (fill_valid),
        .fill_is_bid             (fill_is_bid),
        .fill_qty                (fill_qty),
        .cfg_pos_set_valid       (cfg_pos_set_valid),
        .cfg_pos_set_val         (cfg_pos_set_val),
        .net_position_o          (net_position_o),
        .cfg_filter_locate       (cfg_filter_locate),
        .cfg_stock_locate        (cfg_stock_locate),
        .cfg_strat_enable        (cfg_strat_enable),
        .cfg_emit_on_change_only (cfg_emit_on_change_only),
        .cfg_half_spread         (cfg_half_spread),
        .cfg_skew_q8             (cfg_skew_q8),
        .cfg_obi_weight_q8       (cfg_obi_weight_q8),
        .cfg_quote_size          (cfg_quote_size),
        .cfg_min_spread          (cfg_min_spread),
        .cfg_kill_switch         (cfg_kill_switch),
        .cfg_kill_clear          (cfg_kill_clear),
        .cfg_max_order_size      (cfg_max_order_size),
        .cfg_max_position        (cfg_max_position),
        .cfg_max_orders_per_win  (cfg_max_orders_per_win),
        .cfg_window_cycles       (cfg_window_cycles),
        .cfg_symbol              (cfg_symbol),
        .cfg_time_in_force       (cfg_time_in_force),
        .obs_snap_valid          (obs_snap_valid),
        .obs_snap_rx_seq_id      (obs_snap_rx_seq_id),
        .obs_snap_crossed        (obs_snap_crossed),
        .obs_best_bid_valid      (obs_best_bid_valid),
        .obs_best_bid_price      (obs_best_bid_price),
        .obs_best_bid_qty        (obs_best_bid_qty),
        .obs_best_ask_valid      (obs_best_ask_valid),
        .obs_best_ask_price      (obs_best_ask_price),
        .obs_best_ask_qty        (obs_best_ask_qty),
        .obs_kill_latched        (obs_kill_latched),
        .obs_risk_reject_valid   (obs_risk_reject_valid),
        .obs_risk_reject_reason  (obs_risk_reject_reason),
        .stat_msgs_parsed        (stat_msgs_parsed),
        .stat_msgs_ignored       (stat_msgs_ignored),
        .stat_parse_errors       (stat_parse_errors),
        .stat_book_updates       (stat_book_updates),
        .stat_order_misses       (stat_order_misses),
        .stat_table_full         (stat_table_full),
        .stat_cut_through        (stat_cut_through),
        .stat_vcam_spills        (stat_vcam_spills),
        .stat_quotes_generated   (stat_quotes_generated),
        .stat_crossed_skips      (stat_crossed_skips),
        .stat_orders_passed      (stat_orders_passed),
        .stat_rejected_kill      (stat_rejected_kill),
        .stat_rejected_size      (stat_rejected_size),
        .stat_rejected_pos       (stat_rejected_pos),
        .stat_rejected_rate      (stat_rejected_rate)
    );

`ifdef VERILATOR
    t2t_assertions #(
        .BOOK_DEPTH (BOOK_DEPTH)
    ) u_t2t_assertions (
        .clk                (clk),
        .rst_n              (rst_n),
        .m_ouch_valid       (m_ouch_valid),
        .m_ouch_ready       (m_ouch_ready),
        .m_ouch_data        (m_ouch_data),
        .m_ouch_keep        (m_ouch_keep),
        .m_ouch_last        (m_ouch_last),
        .obs_kill_latched   (obs_kill_latched),
        .obs_snap_valid     (obs_snap_valid),
        .obs_snap_crossed   (obs_snap_crossed),
        .obs_best_bid_valid (obs_best_bid_valid),
        .obs_best_bid_price (obs_best_bid_price),
        .obs_best_ask_valid (obs_best_ask_valid),
        .obs_best_ask_price (obs_best_ask_price),
        .bid_levels         (u_t2t_top.u_order_book.bid_levels),
        .ask_levels         (u_t2t_top.u_order_book.ask_levels)
    );
`endif

endmodule : t2t_soc_top
