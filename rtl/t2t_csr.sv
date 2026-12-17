//------------------------------------------------------------------------------
// File        : t2t_csr.sv
// Description : AXI4-Lite Slave Control & Telemetry Register File (CSR).
//               Provides host runtime configuration for parser, strategy,
//               risk gate, MoldUDP64 muxing, and read-only hardware latency
//               & packet telemetry counters.
//------------------------------------------------------------------------------
module t2t_csr (
    input  logic               clk,
    input  logic               rst_n,

    // AXI4-Lite Slave Interface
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

    // Configuration Outputs
    output logic               cfg_strat_enable,
    output logic               cfg_emit_on_change_only,
    output logic               cfg_filter_locate,
    output logic               cfg_kill_switch,
    output logic               cfg_kill_clear,
    output logic               cfg_use_mold_rx,
    output logic [15:0]        cfg_stock_locate,
    output logic [31:0]        cfg_half_spread,
    output logic [15:0]        cfg_skew_q8,
    output logic [15:0]        cfg_obi_weight_q8,
    output logic [31:0]        cfg_quote_size,
    output logic [31:0]        cfg_min_spread,
    output logic [31:0]        cfg_max_order_size,
    output logic [31:0]        cfg_max_position,
    output logic [5:0]         cfg_max_orders_per_win,
    output logic [31:0]        cfg_window_cycles,
    output logic [63:0]        cfg_symbol,
    output logic [31:0]        cfg_time_in_force,
    output logic               cfg_pos_set_valid,
    output logic signed [31:0] cfg_pos_set_val,

    // Read-Only Status & Telemetry Inputs
    input  logic               obs_kill_latched,
    input  logic               obs_snap_crossed,
    input  logic signed [31:0] net_position_i,
    input  logic [31:0]        stat_msgs_parsed,
    input  logic [31:0]        stat_book_updates,
    input  logic [31:0]        stat_orders_passed,
    input  logic [31:0]        stat_rejected_kill,
    input  logic [31:0]        stat_rejected_size,
    input  logic [31:0]        stat_rejected_pos,
    input  logic [31:0]        stat_rejected_rate,
    input  logic [31:0]        stat_cut_through,
    input  logic [31:0]        stat_vcam_spills,
    input  logic [31:0]        stat_mold_msgs,
    input  logic [31:0]        stat_mold_seq_gaps,
    input  logic [31:0]        hw_last_t2t_cycles,
    input  logic [31:0]        hw_min_t2t_cycles,
    input  logic [31:0]        hw_max_t2t_cycles
);

    logic _unused_wstrb;
    assign _unused_wstrb = &{1'b0, s_axil_wstrb};

    // Write address / data latch
    logic       aw_seen;
    logic [7:0] aw_addr_r;
    logic       w_seen;
    logic [31:0] w_data_r;

    assign s_axil_awready = !aw_seen && !s_axil_bvalid;
    assign s_axil_wready  = !w_seen  && !s_axil_bvalid;
    assign s_axil_bresp   = 2'b00; // OKAY

    assign s_axil_arready = !s_axil_rvalid;
    assign s_axil_rresp   = 2'b00; // OKAY

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            aw_seen                 <= 1'b0;
            aw_addr_r               <= 8'd0;
            w_seen                  <= 1'b0;
            w_data_r                <= 32'd0;
            s_axil_bvalid           <= 1'b0;
            s_axil_rvalid           <= 1'b0;
            s_axil_rdata            <= 32'd0;

            cfg_strat_enable        <= 1'b1;
            cfg_emit_on_change_only <= 1'b1;
            cfg_filter_locate       <= 1'b1;
            cfg_kill_switch         <= 1'b0;
            cfg_kill_clear          <= 1'b0;
            cfg_use_mold_rx         <= 1'b0;
            cfg_stock_locate        <= 16'd1;
            cfg_half_spread         <= 32'd100;
            cfg_skew_q8             <= 16'd256;
            cfg_obi_weight_q8       <= 16'd0;
            cfg_quote_size          <= 32'd50;
            cfg_min_spread          <= 32'd0;
            cfg_max_order_size      <= 32'd500;
            cfg_max_position        <= 32'd1000;
            cfg_max_orders_per_win  <= 6'd0;
            cfg_window_cycles       <= 32'd100;
            cfg_symbol              <= 64'h4141504C_20202020; // "AAPL    "
            cfg_time_in_force       <= 32'd0;
            cfg_pos_set_valid       <= 1'b0;
            cfg_pos_set_val         <= 32'sd0;
        end else begin
            // Self-clearing single-cycle pulses
            cfg_kill_clear    <= 1'b0;
            cfg_pos_set_valid <= 1'b0;

            if (s_axil_bvalid && s_axil_bready) begin
                s_axil_bvalid <= 1'b0;
            end
            if (s_axil_rvalid && s_axil_rready) begin
                s_axil_rvalid <= 1'b0;
            end

            // Capture AXI4-Lite write address and data
            if (s_axil_awvalid && s_axil_awready) begin
                aw_seen   <= 1'b1;
                aw_addr_r <= s_axil_awaddr;
            end
            if (s_axil_wvalid && s_axil_wready) begin
                w_seen   <= 1'b1;
                w_data_r <= s_axil_wdata;
            end

            if ((aw_seen || (s_axil_awvalid && s_axil_awready)) &&
                (w_seen  || (s_axil_wvalid  && s_axil_wready))  && !s_axil_bvalid) begin
                logic [7:0]  wr_addr;
                logic [31:0] wr_data;
                wr_addr = aw_seen ? aw_addr_r : s_axil_awaddr;
                wr_data = w_seen  ? w_data_r  : s_axil_wdata;

                aw_seen       <= 1'b0;
                w_seen        <= 1'b0;
                s_axil_bvalid <= 1'b1;

                case (wr_addr)
                    8'h00: begin
                        cfg_strat_enable        <= wr_data[0];
                        cfg_emit_on_change_only <= wr_data[1];
                        cfg_filter_locate       <= wr_data[2];
                        cfg_kill_switch         <= wr_data[3];
                        cfg_kill_clear          <= wr_data[4];
                        cfg_use_mold_rx         <= wr_data[5];
                    end
                    8'h04: cfg_stock_locate       <= wr_data[15:0];
                    8'h08: cfg_half_spread        <= wr_data;
                    8'h0C: cfg_skew_q8            <= wr_data[15:0];
                    8'h10: cfg_quote_size         <= wr_data;
                    8'h14: cfg_min_spread         <= wr_data;
                    8'h18: cfg_max_order_size     <= wr_data;
                    8'h1C: cfg_max_position       <= wr_data;
                    8'h20: cfg_max_orders_per_win <= wr_data[5:0];
                    8'h24: cfg_window_cycles      <= wr_data;
                    8'h28: cfg_symbol[63:32]      <= wr_data;
                    8'h2C: cfg_symbol[31:0]       <= wr_data;
                    8'h30: cfg_time_in_force      <= wr_data;
                    8'h34: begin
                        cfg_pos_set_valid <= 1'b1;
                        cfg_pos_set_val   <= $signed(wr_data);
                    end
                    8'h38: cfg_obi_weight_q8 <= wr_data[15:0];
                    default: ;
                endcase
            end

            // AXI4-Lite Read Channel
            if (s_axil_arvalid && s_axil_arready) begin
                s_axil_rvalid <= 1'b1;
                case (s_axil_araddr)
                    8'h00: s_axil_rdata <= {26'd0, cfg_use_mold_rx, 1'b0, cfg_kill_switch,
                                            cfg_filter_locate, cfg_emit_on_change_only, cfg_strat_enable};
                    8'h04: s_axil_rdata <= {16'd0, cfg_stock_locate};
                    8'h08: s_axil_rdata <= cfg_half_spread;
                    8'h0C: s_axil_rdata <= {16'd0, cfg_skew_q8};
                    8'h10: s_axil_rdata <= cfg_quote_size;
                    8'h14: s_axil_rdata <= cfg_min_spread;
                    8'h18: s_axil_rdata <= cfg_max_order_size;
                    8'h1C: s_axil_rdata <= cfg_max_position;
                    8'h20: s_axil_rdata <= {26'd0, cfg_max_orders_per_win};
                    8'h24: s_axil_rdata <= cfg_window_cycles;
                    8'h28: s_axil_rdata <= cfg_symbol[63:32];
                    8'h2C: s_axil_rdata <= cfg_symbol[31:0];
                    8'h30: s_axil_rdata <= cfg_time_in_force;
                    8'h38: s_axil_rdata <= {16'd0, cfg_obi_weight_q8};
                    8'h40: s_axil_rdata <= {30'd0, obs_snap_crossed, obs_kill_latched};
                    8'h44: s_axil_rdata <= $unsigned(net_position_i);
                    8'h48: s_axil_rdata <= stat_msgs_parsed;
                    8'h4C: s_axil_rdata <= stat_book_updates;
                    8'h50: s_axil_rdata <= stat_orders_passed;
                    8'h54: s_axil_rdata <= stat_rejected_kill;
                    8'h58: s_axil_rdata <= stat_rejected_size;
                    8'h5C: s_axil_rdata <= stat_rejected_pos;
                    8'h60: s_axil_rdata <= stat_rejected_rate;
                    8'h64: s_axil_rdata <= stat_cut_through;
                    8'h68: s_axil_rdata <= stat_vcam_spills;
                    8'h6C: s_axil_rdata <= stat_mold_msgs;
                    8'h70: s_axil_rdata <= stat_mold_seq_gaps;
                    8'h74: s_axil_rdata <= hw_last_t2t_cycles;
                    8'h78: s_axil_rdata <= hw_min_t2t_cycles;
                    8'h7C: s_axil_rdata <= hw_max_t2t_cycles;
                    default: s_axil_rdata <= 32'hDEAD_BEEF;
                endcase
            end
        end
    end

endmodule : t2t_csr
