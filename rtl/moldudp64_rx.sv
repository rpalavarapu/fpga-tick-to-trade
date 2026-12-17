//------------------------------------------------------------------------------
// File        : moldudp64_rx.sv
// Description : 64-bit Streaming MoldUDP64 (UDP Payload) Depacketizer.
//               Strips the 20-byte Nasdaq MoldUDP64 header:
//                 [0..9]   Session (10B)
//                 [10..17] Sequence Number (8B BE)
//                 [18..19] Message Count (2B BE)
//               Tracks sequence gaps, parses each 2-byte big-endian message
//               length prefix, and barrel-aligns each ITCH 5.0 payload onto
//               a 64-bit framed stream (m_itch_data[63:56] = msg byte 0).
//------------------------------------------------------------------------------
module moldudp64_rx (
    input  logic        clk,
    input  logic        rst_n,

    // 64-bit Streaming UDP Payload Input
    input  logic        s_udp_valid,
    output logic        s_udp_ready,
    input  logic [63:0] s_udp_data,
    input  logic [7:0]  s_udp_keep,
    input  logic        s_udp_last,

    // Aligned 64-bit Framed ITCH 5.0 Output
    output logic        m_itch_valid,
    input  logic        m_itch_ready,
    output logic [63:0] m_itch_data,
    output logic [7:0]  m_itch_keep,
    output logic        m_itch_last,

    // Telemetry
    output logic [31:0] stat_udp_packets,
    output logic [31:0] stat_mold_msgs,
    output logic [31:0] stat_mold_seq_gaps
);

    typedef enum logic [2:0] {
        ST_HDR   = 3'd0,
        ST_LEN   = 3'd1,
        ST_MSG   = 3'd2,
        ST_DRAIN = 3'd3
    } state_e;

    state_e state;

    // 24-byte sliding byte buffer (index 0 is oldest byte)
    logic [7:0]  buf_bytes [0:23];
    logic [4:0]  buf_len;
    logic        udp_eof; // 1 once s_udp_last of current datagram has been absorbed

    logic [15:0] msg_rem;
    logic [15:0] byte_rem;
    logic        seq_init;
    logic [63:0] exp_seq_num;

    // Count valid bytes in s_udp_keep (contiguous MSB-first: 8'hFF -> 8, 8'hF0 -> 4)
    function automatic logic [3:0] count_keep(input logic [7:0] k);
        logic [3:0] c;
        c = 4'd0;
        for (int i = 0; i < 8; i++) begin
            if (k[7 - i]) c = c + 4'd1;
        end
        return c;
    endfunction

    logic [3:0] in_bytes_cnt;
    assign in_bytes_cnt = count_keep(s_udp_keep);

    // Accept UDP beat when we have >= 8 bytes free in our 24-byte buffer and not holding EOF
    assign s_udp_ready = !udp_eof && (buf_len <= 5'd16);

    // Combinational output logic: we can emit an ITCH beat in ST_MSG when enough bytes
    // are buffered (either >= 8 bytes or >= byte_rem)
    logic [3:0] emit_n;
    logic       can_emit;
    logic       emit_last;

    always_comb begin
        emit_n    = (byte_rem >= 16'd8) ? 4'd8 : byte_rem[3:0];
        can_emit  = (state == ST_MSG) && (byte_rem > 16'd0) && ({11'd0, buf_len} >= {12'd0, emit_n});
        emit_last = (byte_rem <= 16'd8);

        m_itch_valid = can_emit;
        m_itch_last  = can_emit && emit_last;
        m_itch_data  = 64'd0;
        m_itch_keep  = 8'd0;
        if (can_emit) begin
            for (int j = 0; j < 8; j++) begin
                if (j[3:0] < emit_n) begin
                    m_itch_data[(7 - j) * 8 +: 8] = buf_bytes[j];
                    m_itch_keep[7 - j]             = 1'b1;
                end
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state              <= ST_HDR;
            buf_len            <= 5'd0;
            udp_eof            <= 1'b0;
            msg_rem            <= 16'd0;
            byte_rem           <= 16'd0;
            seq_init           <= 1'b0;
            exp_seq_num        <= 64'd0;
            stat_udp_packets   <= 32'd0;
            stat_mold_msgs     <= 32'd0;
            stat_mold_seq_gaps <= 32'd0;
            for (int i = 0; i < 24; i++) begin
                buf_bytes[i] <= 8'd0;
            end
        end else begin
            logic [4:0]  consume_n;
            logic        do_push;
            logic [4:0]  after_consume_len;
            logic [7:0]  nxt_bytes [0:23];
            logic [4:0]  nxt_len;
            logic        nxt_eof;

            consume_n = 5'd0;
            do_push   = s_udp_valid && s_udp_ready;
            nxt_eof   = udp_eof;

            // 1. Determine how many bytes are consumed this cycle
            case (state)
                ST_HDR: begin
                    if (buf_len >= 5'd20) begin
                        logic [63:0] rx_seq;
                        logic [15:0] rx_cnt;
                        rx_seq = {buf_bytes[10], buf_bytes[11], buf_bytes[12], buf_bytes[13],
                                  buf_bytes[14], buf_bytes[15], buf_bytes[16], buf_bytes[17]};
                        rx_cnt = {buf_bytes[18], buf_bytes[19]};

                        consume_n        = 5'd20;
                        msg_rem          <= rx_cnt;
                        stat_udp_packets <= stat_udp_packets + 32'd1;

                        if (seq_init && (rx_seq != exp_seq_num)) begin
                            stat_mold_seq_gaps <= stat_mold_seq_gaps + 32'd1;
                        end
                        seq_init    <= 1'b1;
                        exp_seq_num <= rx_seq + {48'd0, rx_cnt};

                        if (rx_cnt == 16'd0) begin
                            state <= ST_DRAIN;
                        end else begin
                            state <= ST_LEN;
                        end
                    end
                end

                ST_LEN: begin
                    if (buf_len >= 5'd2) begin
                        logic [15:0] mlen;
                        mlen      = {buf_bytes[0], buf_bytes[1]};
                        consume_n = 5'd2;
                        byte_rem  <= mlen;
                        if (mlen == 16'd0) begin
                            if (msg_rem <= 16'd1) begin
                                state <= ST_DRAIN;
                            end else begin
                                msg_rem <= msg_rem - 16'd1;
                            end
                        end else begin
                            state <= ST_MSG;
                        end
                    end
                end

                ST_MSG: begin
                    if (m_itch_valid && m_itch_ready) begin
                        consume_n = {1'b0, emit_n};
                        if (emit_last) begin
                            byte_rem       <= 16'd0;
                            stat_mold_msgs <= stat_mold_msgs + 32'd1;
                            if (msg_rem <= 16'd1) begin
                                msg_rem <= 16'd0;
                                state   <= ST_DRAIN;
                            end else begin
                                msg_rem <= msg_rem - 16'd1;
                                state   <= ST_LEN;
                            end
                        end else begin
                            byte_rem <= byte_rem - {12'd0, emit_n};
                        end
                    end
                end

                ST_DRAIN: begin
                    // Wait for udp_eof and discard any trailing padding bytes
                    if (udp_eof || do_push) begin
                        consume_n = buf_len;
                    end
                end

                default: state <= ST_HDR;
            endcase

            // 2. Shift out consumed bytes
            for (int i = 0; i < 24; i++) begin
                if (i + int'(consume_n) < 24) begin
                    nxt_bytes[i] = buf_bytes[i + int'(consume_n)];
                end else begin
                    nxt_bytes[i] = 8'd0;
                end
            end
            after_consume_len = buf_len - consume_n;

            // 3. Append newly accepted UDP beat bytes
            if (do_push) begin
                for (int j = 0; j < 8; j++) begin
                    if (j[3:0] < in_bytes_cnt) begin
                        nxt_bytes[int'(after_consume_len) + j] = s_udp_data[(7 - j) * 8 +: 8];
                    end
                end
                nxt_len = after_consume_len + {1'b0, in_bytes_cnt};
                if (s_udp_last) begin
                    nxt_eof = 1'b1;
                end
            end else begin
                nxt_len = after_consume_len;
            end

            // 4. Reset to ST_HDR once ST_DRAIN has seen EOF and drained buffer
            if ((state == ST_DRAIN) && nxt_eof && (nxt_len == 5'd0)) begin
                nxt_eof = 1'b0;
                state   <= ST_HDR;
            end

            buf_len <= nxt_len;
            udp_eof <= nxt_eof;
            for (int i = 0; i < 24; i++) begin
                buf_bytes[i] <= nxt_bytes[i];
            end
        end
    end

endmodule : moldudp64_rx
