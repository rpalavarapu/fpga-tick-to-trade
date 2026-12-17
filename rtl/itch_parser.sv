//------------------------------------------------------------------------------
// File        : itch_parser.sv
// Description : Zero-bubble 64-bit streaming ITCH 5.0 parser.
//               Supports Add ('A','F'), Execute ('E'), Cancel ('X'),
//               Delete ('D'), and Replace ('U'). Other message types or
//               filtered stock_locate values are cleanly drained without bubbles.
//               Big-endian network byte order: in_data[63:56] = beat byte 0.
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

    // Parsed Event Output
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

    // Zero-bubble ready: only stall if output holding register is blocked
    assign in_ready = (!out_valid || out_ready);

    // Combinational speculative prefetch on Beat 2 once order_ref[23:0] arrives
    always_comb begin
        prefetch_valid     = 1'b0;
        prefetch_order_ref = {r_order_ref[63:24], in_data[63:40]};
        if ((state == BEAT_2) && in_valid && in_ready && !in_last) begin
            case (r_msg_type)
                MSG_ADD_ORDER,
                MSG_ADD_ORDER_MPID,
                MSG_ORDER_EXEC,
                MSG_ORDER_REPLACE: prefetch_valid = 1'b1;
                default:           prefetch_valid = 1'b0;
            endcase
        end
    end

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

    // Suppress unused signal lint warning on in_keep (packet boundaries come from in_last)
    logic _unused_keep;
    assign _unused_keep = &{1'b0, in_keep};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state             <= BEAT_0;
            out_valid         <= 1'b0;
            out_evt           <= '0;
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
            // Clear output valid once accepted unless overwritten below
            if (out_valid && out_ready) begin
                out_valid <= 1'b0;
            end

            if (in_valid && in_ready) begin
                if (in_last) begin
                    pkt_seq_cnt <= pkt_seq_cnt + 64'd1;
                    state       <= BEAT_0;
                end

                case (state)
                    BEAT_0: begin
                        r_msg_type        <= in_data[63:56];
                        r_stock_locate    <= in_data[55:40];
                        r_tracking_num    <= in_data[39:24];
                        r_timestamp[47:24] <= in_data[23:0];

                        if (in_last) begin
                            // Shortest supported ITCH message is 19 bytes (3 beats)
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
                        r_timestamp[23:0] <= in_data[63:40];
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
                            MSG_ORDER_DELETE: begin
                                if (in_last) begin
                                    out_valid             <= 1'b1;
                                    out_evt.evt_type      <= EVT_DELETE;
                                    out_evt.stock_locate  <= r_stock_locate;
                                    out_evt.tracking_num  <= r_tracking_num;
                                    out_evt.timestamp     <= r_timestamp;
                                    out_evt.order_ref     <= {r_order_ref[63:24], in_data[63:40]};
                                    out_evt.new_order_ref <= 64'd0;
                                    out_evt.is_bid        <= 1'b0;
                                    out_evt.qty           <= 32'd0;
                                    out_evt.price         <= 32'd0;
                                    out_evt.rx_seq_id     <= pkt_seq_cnt;
                                    stat_msgs_parsed      <= stat_msgs_parsed + 32'd1;
                                end else begin
                                    stat_parse_errors <= stat_parse_errors + 32'd1;
                                    state             <= BEAT_DRAIN;
                                end
                            end

                            MSG_ORDER_CANCEL: begin
                                r_qty <= in_data[39:8];
                                if (in_last) begin
                                    out_valid             <= 1'b1;
                                    out_evt.evt_type      <= EVT_CANCEL;
                                    out_evt.stock_locate  <= r_stock_locate;
                                    out_evt.tracking_num  <= r_tracking_num;
                                    out_evt.timestamp     <= r_timestamp;
                                    out_evt.order_ref     <= {r_order_ref[63:24], in_data[63:40]};
                                    out_evt.new_order_ref <= 64'd0;
                                    out_evt.is_bid        <= 1'b0;
                                    out_evt.qty           <= in_data[39:8];
                                    out_evt.price         <= 32'd0;
                                    out_evt.rx_seq_id     <= pkt_seq_cnt;
                                    stat_msgs_parsed      <= stat_msgs_parsed + 32'd1;
                                end else begin
                                    stat_parse_errors <= stat_parse_errors + 32'd1;
                                    state             <= BEAT_DRAIN;
                                end
                            end

                            MSG_ORDER_EXEC: begin
                                r_qty <= in_data[39:8];
                                if (in_last) begin
                                    stat_parse_errors <= stat_parse_errors + 32'd1;
                                end else begin
                                    state <= BEAT_3;
                                end
                            end

                            MSG_ADD_ORDER,
                            MSG_ADD_ORDER_MPID: begin
                                r_is_bid <= (in_data[39:32] == SIDE_BUY);
                                r_qty    <= in_data[31:0];
                                if (in_last) begin
                                    stat_parse_errors <= stat_parse_errors + 32'd1;
                                end else begin
                                    state <= BEAT_3;
                                end
                            end

                            MSG_ORDER_REPLACE: begin
                                r_new_order_ref[63:24] <= in_data[39:0];
                                if (in_last) begin
                                    stat_parse_errors <= stat_parse_errors + 32'd1;
                                end else begin
                                    state <= BEAT_3;
                                end
                            end

                            default: begin
                                if (!in_last) state <= BEAT_DRAIN;
                            end
                        endcase
                    end

                    BEAT_3: begin
                        case (r_msg_type)
                            MSG_ORDER_EXEC: begin
                                if (in_last) begin
                                    out_valid             <= 1'b1;
                                    out_evt.evt_type      <= EVT_EXEC;
                                    out_evt.stock_locate  <= r_stock_locate;
                                    out_evt.tracking_num  <= r_tracking_num;
                                    out_evt.timestamp     <= r_timestamp;
                                    out_evt.order_ref     <= r_order_ref;
                                    out_evt.new_order_ref <= 64'd0;
                                    out_evt.is_bid        <= 1'b0;
                                    out_evt.qty           <= r_qty;
                                    out_evt.price         <= 32'd0;
                                    out_evt.rx_seq_id     <= pkt_seq_cnt;
                                    stat_msgs_parsed      <= stat_msgs_parsed + 32'd1;
                                end else begin
                                    stat_parse_errors <= stat_parse_errors + 32'd1;
                                    state             <= BEAT_DRAIN;
                                end
                            end

                            MSG_ADD_ORDER,
                            MSG_ADD_ORDER_MPID: begin
                                // Bytes 24..31 = Stock symbol (locate already matched)
                                if (in_last) begin
                                    stat_parse_errors <= stat_parse_errors + 32'd1;
                                end else begin
                                    state <= BEAT_4;
                                end
                            end

                            MSG_ORDER_REPLACE: begin
                                r_new_order_ref[23:0] <= in_data[63:40];
                                r_qty                 <= in_data[39:8];
                                r_replace_px_msb      <= in_data[7:0];
                                if (in_last) begin
                                    stat_parse_errors <= stat_parse_errors + 32'd1;
                                end else begin
                                    state <= BEAT_4;
                                end
                            end

                            default: begin
                                if (!in_last) state <= BEAT_DRAIN;
                            end
                        endcase
                    end

                    BEAT_4: begin
                        case (r_msg_type)
                            MSG_ADD_ORDER,
                            MSG_ADD_ORDER_MPID: begin
                                if (in_last) begin
                                    out_valid             <= 1'b1;
                                    out_evt.evt_type      <= EVT_ADD;
                                    out_evt.stock_locate  <= r_stock_locate;
                                    out_evt.tracking_num  <= r_tracking_num;
                                    out_evt.timestamp     <= r_timestamp;
                                    out_evt.order_ref     <= r_order_ref;
                                    out_evt.new_order_ref <= 64'd0;
                                    out_evt.is_bid        <= r_is_bid;
                                    out_evt.qty           <= r_qty;
                                    out_evt.price         <= in_data[63:32];
                                    out_evt.rx_seq_id     <= pkt_seq_cnt;
                                    stat_msgs_parsed      <= stat_msgs_parsed + 32'd1;
                                end else begin
                                    state <= BEAT_DRAIN;
                                end
                            end

                            MSG_ORDER_REPLACE: begin
                                if (in_last) begin
                                    out_valid             <= 1'b1;
                                    out_evt.evt_type      <= EVT_REPLACE;
                                    out_evt.stock_locate  <= r_stock_locate;
                                    out_evt.tracking_num  <= r_tracking_num;
                                    out_evt.timestamp     <= r_timestamp;
                                    out_evt.order_ref     <= r_order_ref;
                                    out_evt.new_order_ref <= r_new_order_ref;
                                    out_evt.is_bid        <= 1'b0;
                                    out_evt.qty           <= r_qty;
                                    out_evt.price         <= {r_replace_px_msb, in_data[63:40]};
                                    out_evt.rx_seq_id     <= pkt_seq_cnt;
                                    stat_msgs_parsed      <= stat_msgs_parsed + 32'd1;
                                end else begin
                                    state <= BEAT_DRAIN;
                                    stat_parse_errors <= stat_parse_errors + 32'd1;
                                end
                            end

                            default: begin
                                if (!in_last) state <= BEAT_DRAIN;
                            end
                        endcase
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
