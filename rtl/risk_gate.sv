//------------------------------------------------------------------------------
// File        : risk_gate.sv
// Description : Hard Pre-Trade Risk Gate & OUCH 5.0 Enter Order Serializer.
//               Enforces four deterministic hardware risk checks in 1 cycle:
//                 1. Latching Kill-Switch
//                 2. Max Order Size
//                 3. Projected Max Net Position (allows risk-reducing quotes)
//                 4. Exact Cycle-Accurate Sliding-Window Rate Limiter
//               Approved orders serialize into 36-byte OUCH 5.0 Enter Order
//               packets over a 64-bit streaming interface (5 beats).
//------------------------------------------------------------------------------
module risk_gate
    import ouch_pkg::*;
#(
    parameter int RATE_RING_DEPTH = 32 // Supports up to 32 orders/window
) (
    input  logic                 clk,
    input  logic                 rst_n,

    // Risk & OUCH Configuration
    input  logic                 cfg_kill_switch,
    input  logic                 cfg_kill_clear,
    input  logic [31:0]          cfg_max_order_size,
    input  logic [31:0]          cfg_max_position,
    input  logic [5:0]           cfg_max_orders_per_win, // 0 = disabled, max 32
    input  logic [31:0]          cfg_window_cycles,
    input  logic [63:0]          cfg_symbol,
    input  logic [31:0]          cfg_time_in_force,

    // Current Signed Net Inventory (Shares)
    input  logic signed [31:0]   net_position,

    // Order Intent Input
    input  logic                 in_valid,
    output logic                 in_ready,
    input  order_intent_t        in_intent,

    // 64-bit Streaming OUCH 5.0 Output
    output logic                 out_valid,
    input  logic                 out_ready,
    output logic [63:0]          out_data,
    output logic [7:0]           out_keep,
    output logic                 out_last,
    output logic [63:0]          out_rx_seq_id,
    output logic [31:0]          out_user_ref_num,

    // Risk Status & Telemetry
    output logic                 kill_latched,
    output logic                 risk_reject_valid,
    output risk_reason_e         risk_reject_reason,
    output logic [31:0]          stat_orders_passed,
    output logic [31:0]          stat_rejected_kill,
    output logic [31:0]          stat_rejected_size,
    output logic [31:0]          stat_rejected_pos,
    output logic [31:0]          stat_rejected_rate
);

    localparam int PTR_W = $clog2(RATE_RING_DEPTH);

    typedef enum logic [2:0] {
        ST_IDLE   = 3'd0,
        ST_BEAT_1 = 3'd1,
        ST_BEAT_2 = 3'd2,
        ST_BEAT_3 = 3'd3,
        ST_BEAT_4 = 3'd4
    } tx_state_e;

    tx_state_e state;

    // Free-running cycle counter & sliding-window timestamp ring buffer
    logic [63:0]      cycle_cnt;
    logic [63:0]      ts_ring [0:RATE_RING_DEPTH-1];
    logic [PTR_W-1:0] ring_wr_ptr;
    logic [31:0]      accepted_cnt;
    logic [31:0]      next_user_ref;

    // Latched OUCH frame fields for beats 1..4
    logic [15:0] r_qty_lo;
    logic [63:0] r_price_64;

    logic _unused_ts;
    assign _unused_ts = &{1'b0, in_intent.src_timestamp};

    // -------------------------------------------------------------------------
    // Combinational Pre-Trade Risk Evaluation (Single Cycle)
    // -------------------------------------------------------------------------
    logic               kill_active;
    logic               size_breach;
    logic signed [33:0] proj_pos;
    logic signed [33:0] max_pos_s;
    logic signed [33:0] min_pos_s;
    logic               pos_breach;
    logic [PTR_W-1:0]   k_idx;
    logic [63:0]        k_ts;
    logic               rate_breach;
    risk_reason_e       eval_reason;

    always_comb begin
        kill_active = cfg_kill_switch || kill_latched;
        size_breach = (in_intent.qty == 32'd0) || (in_intent.qty > cfg_max_order_size);

        max_pos_s = $signed({2'b00, cfg_max_position});
        min_pos_s = -max_pos_s;
        proj_pos  = in_intent.is_bid
                  ? ($signed({{2{net_position[31]}}, net_position}) + $signed({2'b00, in_intent.qty}))
                  : ($signed({{2{net_position[31]}}, net_position}) - $signed({2'b00, in_intent.qty}));
        pos_breach = (proj_pos > max_pos_s) || (proj_pos < min_pos_s);

        k_idx = ring_wr_ptr - cfg_max_orders_per_win[PTR_W-1:0];
        k_ts  = ts_ring[k_idx];
        rate_breach = (cfg_max_orders_per_win != 6'd0)
                   && (accepted_cnt >= {26'd0, cfg_max_orders_per_win})
                   && ((cycle_cnt - k_ts) < {32'd0, cfg_window_cycles});

        if (kill_active) begin
            eval_reason = RISK_KILL_SWITCH;
        end else if (size_breach) begin
            eval_reason = RISK_MAX_ORDER_SZ;
        end else if (pos_breach) begin
            eval_reason = RISK_MAX_POSITION;
        end else if (rate_breach) begin
            eval_reason = RISK_RATE_LIMIT;
        end else begin
            eval_reason = RISK_OK;
        end
    end

    assign in_ready = (state == ST_IDLE) && (!out_valid || out_ready);

    // -------------------------------------------------------------------------
    // Sequential Risk Gate & OUCH 5.0 Serializer
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state              <= ST_IDLE;
            cycle_cnt          <= 64'd0;
            ring_wr_ptr        <= '0;
            accepted_cnt       <= 32'd0;
            next_user_ref      <= 32'd1;
            r_qty_lo           <= 16'd0;
            r_price_64         <= 64'd0;
            out_valid          <= 1'b0;
            out_data           <= 64'd0;
            out_keep           <= 8'd0;
            out_last           <= 1'b0;
            out_rx_seq_id      <= 64'd0;
            out_user_ref_num   <= 32'd0;
            kill_latched       <= 1'b0;
            risk_reject_valid  <= 1'b0;
            risk_reject_reason <= RISK_OK;
            stat_orders_passed <= 32'd0;
            stat_rejected_kill <= 32'd0;
            stat_rejected_size <= 32'd0;
            stat_rejected_pos  <= 32'd0;
            stat_rejected_rate <= 32'd0;
            for (int i = 0; i < RATE_RING_DEPTH; i++) begin
                ts_ring[i] <= 64'd0;
            end
        end else begin
            cycle_cnt         <= cycle_cnt + 64'd1;
            risk_reject_valid <= 1'b0;

            if (cfg_kill_switch) begin
                kill_latched <= 1'b1;
            end else if (cfg_kill_clear) begin
                kill_latched <= 1'b0;
            end

            if (out_valid && out_ready) begin
                out_valid <= 1'b0;
                out_last  <= 1'b0;
            end

            case (state)
                ST_IDLE: begin
                    if (in_valid && in_ready) begin
                        if (eval_reason == RISK_OK) begin
                            logic [7:0] side_char;
                            side_char = in_intent.is_bid ? OUCH_SIDE_BUY : OUCH_SIDE_SELL;

                            // Record acceptance timestamp for sliding-window limiter
                            ts_ring[ring_wr_ptr] <= cycle_cnt;
                            ring_wr_ptr          <= ring_wr_ptr + {{(PTR_W-1){1'b0}}, 1'b1};
                            accepted_cnt         <= accepted_cnt + 32'd1;
                            stat_orders_passed   <= stat_orders_passed + 32'd1;

                            // Latch remaining payload for beats 1..4
                            r_qty_lo         <= in_intent.qty[15:0];
                            r_price_64       <= {32'd0, in_intent.price};
                            out_rx_seq_id    <= in_intent.rx_seq_id;
                            out_user_ref_num <= next_user_ref;
                            next_user_ref    <= next_user_ref + 32'd1;

                            // Emit Beat 0: [Type(1) | UserRefNum(4) | Side(1) | Qty[31:16](2)]
                            out_valid <= 1'b1;
                            out_data  <= {OUCH_MSG_ENTER_ORDER,
                                          next_user_ref,
                                          side_char,
                                          in_intent.qty[31:16]};
                            out_keep  <= 8'hFF;
                            out_last  <= 1'b0;
                            state     <= ST_BEAT_1;
                        end else begin
                            risk_reject_valid  <= 1'b1;
                            risk_reject_reason <= eval_reason;
                            case (eval_reason)
                                RISK_KILL_SWITCH:  stat_rejected_kill <= stat_rejected_kill + 32'd1;
                                RISK_MAX_ORDER_SZ: stat_rejected_size <= stat_rejected_size + 32'd1;
                                RISK_MAX_POSITION: stat_rejected_pos  <= stat_rejected_pos  + 32'd1;
                                RISK_RATE_LIMIT:   stat_rejected_rate <= stat_rejected_rate + 32'd1;
                                default: ;
                            endcase
                        end
                    end
                end

                ST_BEAT_1: begin
                    if (!out_valid || out_ready) begin
                        // Beat 1: [Qty[15:0](2) | Symbol[63:16](6)]
                        out_valid <= 1'b1;
                        out_data  <= {r_qty_lo, cfg_symbol[63:16]};
                        out_keep  <= 8'hFF;
                        out_last  <= 1'b0;
                        state     <= ST_BEAT_2;
                    end
                end

                ST_BEAT_2: begin
                    if (!out_valid || out_ready) begin
                        // Beat 2: [Symbol[15:0](2) | Price[63:16](6)]
                        out_valid <= 1'b1;
                        out_data  <= {cfg_symbol[15:0], r_price_64[63:16]};
                        out_keep  <= 8'hFF;
                        out_last  <= 1'b0;
                        state     <= ST_BEAT_3;
                    end
                end

                ST_BEAT_3: begin
                    if (!out_valid || out_ready) begin
                        // Beat 3: [Price[15:0](2) | TIF(4) | Display(1) | Capacity(1)]
                        out_valid <= 1'b1;
                        out_data  <= {r_price_64[15:0],
                                      cfg_time_in_force,
                                      OUCH_DISPLAY_VISIBLE,
                                      OUCH_CAP_PRINCIPAL};
                        out_keep  <= 8'hFF;
                        out_last  <= 1'b0;
                        state     <= ST_BEAT_4;
                    end
                end

                ST_BEAT_4: begin
                    if (!out_valid || out_ready) begin
                        // Beat 4: [ISO(1) | CrossType(1) | AppendLen(2) | Pad(4)]
                        out_valid <= 1'b1;
                        out_data  <= {OUCH_ISO_NO,
                                      OUCH_CROSS_NONE,
                                      16'h0000,
                                      32'h0000_0000};
                        out_keep  <= 8'hF0;
                        out_last  <= 1'b1;
                        state     <= ST_IDLE;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule : risk_gate
