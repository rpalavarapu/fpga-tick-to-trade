//------------------------------------------------------------------------------
// File        : itch_parser.sv
// Description : Zero-bubble, 0-cycle cut-through 64-bit streaming ITCH 5.0 parser.
//               Supports Add ('A','F'), Execute ('E'), Cancel ('X'),
//               Delete ('D'), and Replace ('U'). Other message types or
//               filtered stock_locate values are cleanly drained without bubbles.
//               On the in_last beat of a valid message, out_valid/out_evt are
//               driven combinationally (0-cycle bypass) with automatic holding-
//               register fallback if downstream is backpressured.
//------------------------------------------------------------------------------
module itch_parser
    import itch_pkg::*;
(
    input  logic        clk,
    input  logic        rst_n,

    // Configuration
    input  logic        cfg_filter_locate, // 1 = only emit matching cfg_stock_locate
    input  logic [15:0] cfg_stock_locate,

    // 64-bit Streaming ITCH 5.0 Input (one ITCH message per packet via in_last)
    input  logic        in_valid,
    output logic        in_ready,
    input  logic [63:0] in_data,
    input  logic [7:0]  in_keep,
    input  logic        in_last,

    // Parsed Event Output (0-cycle cut-through on in_last or held on stall)
    output logic         out_valid,
    input  logic         out_ready,
    output itch_parsed_t out_evt,

    // Speculative Cut-Through Prefetch Hint (Beat 2 -> Order Book)
    output logic         prefetch_valid,
    output logic [63:0]  prefetch_order_ref,

    // Telemetry Counters
    output logic [31:0] stat_msgs_parsed,
    output logic [31:0] stat_msgs_ignored,
    output logic [31:0] stat_parse_errors
);

    typedef enum logic [2:0] {
        BEAT_0     = 3'd0,
        BEAT_1     = 3'd1,
        BEAT_2     = 3'd2,
        BEAT_3     = 3'd3,
        BEAT_4     = 3'd4,
        BEAT_DRAIN = 3'd5
    } beat_state_e;

    beat_state_e state;

    // Staging registers for multi-beat field assembly
    logic [7:0]  r_msg_type;
    logic [15:0] r_stock_locate;
    logic [15:0] r_tracking_num;
    logic [47:0] r_timestamp;
    logic [63:0] r_order_ref;
    logic [63:0] r_new_order_ref;
    logic        r_is_bid;
    logic [31:0] r_qty;
    logic [7:0]  r_replace_px_msb;
    logic [63:0] pkt_seq_cnt;

    // Output holding register (only used when downstream stalls on in_last)
    logic         hold_valid;
    itch_parsed_t hold_evt;

    // Zero-bubble ready: independent of out_ready (uses hold_evt on stall)
    assign in_ready = !hold_valid;

    // Helper: check if opcode is a book-mutating message we process
    function automatic logic is_supported_msg(input logic [7:0] mtype);
        case (mtype)
            MSG_ADD_ORDER,
            MSG_ADD_ORDER_MPID,
            MSG_ORDER_EXEC,
            MSG_ORDER_CANCEL,
            MSG_ORDER_DELETE,
            MSG_ORDER_REPLACE: is_supported_msg = 1'b1;
            default:           is_supported_msg = 1'b0;
        endcase
    endfunction

    logic _unused_keep;
    assign _unused_keep = &{1'b0, in_keep};

    // -------------------------------------------------------------------------
    // Combinational 0-Cycle Cut-Through Output & Beat-2 Prefetch
    // -------------------------------------------------------------------------
    logic         comb_emit;
    itch_parsed_t comb_evt;

    always_comb begin
        prefetch_valid     = 1'b0;
        prefetch_order_ref = {r_order_ref[63:24], in_data[63:40]};
        comb_emit          = 1'b0;
        comb_evt           = '0;

        if (!hold_valid && in_valid) begin
            case (state)
                BEAT_2: begin
                    if (!in_last) begin
                        case (r_msg_type)
                            MSG_ADD_ORDER,
                            MSG_ADD_ORDER_MPID,
                            MSG_ORDER_EXEC,
                            MSG_ORDER_REPLACE: prefetch_valid = 1'b1;
                            default:           prefetch_valid = 1'b0;
                        endcase
                    end else begin
                        if (r_msg_type == MSG_ORDER_DELETE) begin
                            comb_emit              = 1'b1;
                            comb_evt.evt_type      = EVT_DELETE;
                            comb_evt.stock_locate  = r_stock_locate;
                            comb_evt.tracking_num  = r_tracking_num;
                            comb_evt.timestamp     = r_timestamp;
                            comb_evt.order_ref     = {r_order_ref[63:24], in_data[63:40]};
                            comb_evt.rx_seq_id     = pkt_seq_cnt;
                        end else if (r_msg_type == MSG_ORDER_CANCEL) begin
                            comb_emit              = 1'b1;
                            comb_evt.evt_type      = EVT_CANCEL;
                            comb_evt.stock_locate  = r_stock_locate;
                            comb_evt.tracking_num  = r_tracking_num;
                            comb_evt.timestamp     = r_timestamp;
                            comb_evt.order_ref     = {r_order_ref[63:24], in_data[63:40]};
                            comb_evt.qty           = in_data[39:8];
                            comb_evt.rx_seq_id     = pkt_seq_cnt;
                        end
                    end
                end

                BEAT_3: begin
                    if (in_last && (r_msg_type == MSG_ORDER_EXEC)) begin
                        comb_emit              = 1'b1;
                        comb_evt.evt_type      = EVT_EXEC;
                        comb_evt.stock_locate  = r_stock_locate;
                        comb_evt.tracking_num  = r_tracking_num;
                        comb_evt.timestamp     = r_timestamp;
                        comb_evt.order_ref     = r_order_ref;
                        comb_evt.qty           = r_qty;
                        comb_evt.rx_seq_id     = pkt_seq_cnt;
                    end
                end

                BEAT_4: begin
                    if (in_last) begin
                        if ((r_msg_type == MSG_ADD_ORDER) || (r_msg_type == MSG_ADD_ORDER_MPID)) begin
                            comb_emit              = 1'b1;
                            comb_evt.evt_type      = EVT_ADD;
                            comb_evt.stock_locate  = r_stock_locate;
                            comb_evt.tracking_num  = r_tracking_num;
                            comb_evt.timestamp     = r_timestamp;
                            comb_evt.order_ref     = r_order_ref;
                            comb_evt.is_bid        = r_is_bid;
                            comb_evt.qty           = r_qty;
                            comb_evt.price         = in_data[63:32];
                            comb_evt.rx_seq_id     = pkt_seq_cnt;
                        end else if (r_msg_type == MSG_ORDER_REPLACE) begin
                            comb_emit              = 1'b1;
                            comb_evt.evt_type      = EVT_REPLACE;
                            comb_evt.stock_locate  = r_stock_locate;
                            comb_evt.tracking_num  = r_tracking_num;
                            comb_evt.timestamp     = r_timestamp;
                            comb_evt.order_ref     = r_order_ref;
                            comb_evt.new_order_ref = r_new_order_ref;
                            comb_evt.qty           = r_qty;
                            comb_evt.price         = {r_replace_px_msb, in_data[63:40]};
                            comb_evt.rx_seq_id     = pkt_seq_cnt;
                        end
                    end
                end

                default: ;
            endcase
        end
    end

    assign out_valid = hold_valid || comb_emit;
    assign out_evt   = hold_valid ? hold_evt : comb_evt;

    // -------------------------------------------------------------------------
    // Sequential Beat Assembly & Holding Register Fallback
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state             <= BEAT_0;
            hold_valid        <= 1'b0;
            hold_evt          <= '0;
            r_msg_type        <= 8'd0;
            r_stock_locate    <= 16'd0;
            r_tracking_num    <= 16'd0;
            r_timestamp       <= 48'd0;
            r_order_ref       <= 64'd0;
            r_new_order_ref   <= 64'd0;
            r_is_bid          <= 1'b0;
            r_qty             <= 32'd0;
            r_replace_px_msb  <= 8'd0;
            pkt_seq_cnt       <= 64'd0;
            stat_msgs_parsed  <= 32'd0;
            stat_msgs_ignored <= 32'd0;
            stat_parse_errors <= 32'd0;
        end else begin
            if (hold_valid && out_ready) begin
                hold_valid <= 1'b0;
            end

            if (in_valid && in_ready) begin
                if (comb_emit) begin
                    stat_msgs_parsed <= stat_msgs_parsed + 32'd1;
                    if (!out_ready) begin
                        hold_valid <= 1'b1;
                        hold_evt   <= comb_evt;
                    end
                end

                if (in_last) begin
                    pkt_seq_cnt <= pkt_seq_cnt + 64'd1;
                    state       <= BEAT_0;
                end

                case (state)
                    BEAT_0: begin
                        r_msg_type         <= in_data[63:56];
                        r_stock_locate     <= in_data[55:40];
                        r_tracking_num     <= in_data[39:24];
                        r_timestamp[47:24] <= in_data[23:0];

                        if (in_last) begin
                            if (is_supported_msg(in_data[63:56])) begin
                                stat_parse_errors <= stat_parse_errors + 32'd1;
                            end else begin
                                stat_msgs_ignored <= stat_msgs_ignored + 32'd1;
                            end
                        end else if (!is_supported_msg(in_data[63:56]) ||
                                     (cfg_filter_locate && (in_data[55:40] != cfg_stock_locate))) begin
                            state <= BEAT_DRAIN;
                        end else begin
                            state <= BEAT_1;
                        end
                    end

                    BEAT_1: begin
                        r_timestamp[23:0]  <= in_data[63:40];
                        r_order_ref[63:24] <= in_data[39:0];
                        if (in_last) begin
                            stat_parse_errors <= stat_parse_errors + 32'd1;
                        end else begin
                            state <= BEAT_2;
                        end
                    end

                    BEAT_2: begin
                        r_order_ref[23:0] <= in_data[63:40];
                        case (r_msg_type)
                            MSG_ORDER_DELETE,
                            MSG_ORDER_CANCEL: begin
                                if (!in_last) begin
                                    stat_parse_errors <= stat_parse_errors + 32'd1;
                                    state             <= BEAT_DRAIN;
                                end
                            end
                            MSG_ORDER_EXEC: begin
                                r_qty <= in_data[39:8];
                                if (in_last) stat_parse_errors <= stat_parse_errors + 32'd1;
                                else         state             <= BEAT_3;
                            end
                            MSG_ADD_ORDER,
                            MSG_ADD_ORDER_MPID: begin
                                r_is_bid <= (in_data[39:32] == SIDE_BUY);
                                r_qty    <= in_data[31:0];
                                if (in_last) stat_parse_errors <= stat_parse_errors + 32'd1;
                                else         state             <= BEAT_3;
                            end
                            MSG_ORDER_REPLACE: begin
                                r_new_order_ref[63:24] <= in_data[39:0];
                                if (in_last) stat_parse_errors <= stat_parse_errors + 32'd1;
                                else         state             <= BEAT_3;
                            end
                            default: begin
                                if (!in_last) state <= BEAT_DRAIN;
                            end
                        endcase
                    end

                    BEAT_3: begin
                        case (r_msg_type)
                            MSG_ORDER_EXEC: begin
                                if (!in_last) begin
                                    stat_parse_errors <= stat_parse_errors + 32'd1;
                                    state             <= BEAT_DRAIN;
                                end
                            end
                            MSG_ADD_ORDER,
                            MSG_ADD_ORDER_MPID: begin
                                if (in_last) stat_parse_errors <= stat_parse_errors + 32'd1;
                                else         state             <= BEAT_4;
                            end
                            MSG_ORDER_REPLACE: begin
                                r_new_order_ref[23:0] <= in_data[63:40];
                                r_qty                 <= in_data[39:8];
                                r_replace_px_msb      <= in_data[7:0];
                                if (in_last) stat_parse_errors <= stat_parse_errors + 32'd1;
                                else         state             <= BEAT_4;
                            end
                            default: begin
                                if (!in_last) state <= BEAT_DRAIN;
                            end
                        endcase
                    end

                    BEAT_4: begin
                        if (!in_last) begin
                            state <= BEAT_DRAIN;
                            if (r_msg_type == MSG_ORDER_REPLACE) begin
                                stat_parse_errors <= stat_parse_errors + 32'd1;
                            end
                        end
                    end

                    BEAT_DRAIN: begin
                        if (in_last) begin
                            stat_msgs_ignored <= stat_msgs_ignored + 32'd1;
                        end
                    end

                    default: state <= BEAT_0;
                endcase
            end
        end
    end

endmodule : itch_parser
