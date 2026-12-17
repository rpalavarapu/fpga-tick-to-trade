//------------------------------------------------------------------------------
// File        : t2t_assertions.sv
// Description : Runtime & Formal Verification Invariants (SVA / Immediate).
//               Verifies AXI-Stream handshake stability, kill-switch safety,
//               crossed-book consistency, and strict L2 price-level ordering.
//------------------------------------------------------------------------------
// synthesis translate_off
module t2t_assertions
    import itch_pkg::*;
#(
    parameter int BOOK_DEPTH = 32
) (
    input logic                        clk,
    input logic                        rst_n,

    // OUCH AXI-Stream Handshake Stability
    input logic                        m_ouch_valid,
    input logic                        m_ouch_ready,
    input logic [63:0]                 m_ouch_data,
    input logic [7:0]                  m_ouch_keep,
    input logic                        m_ouch_last,

    // Risk & Book Invariants
    input logic                        obs_kill_latched,
    input logic                        obs_snap_valid,
    input logic                        obs_snap_crossed,
    input logic                        obs_best_bid_valid,
    input logic [31:0]                 obs_best_bid_price,
    input logic                        obs_best_ask_valid,
    input logic [31:0]                 obs_best_ask_price,

    // Internal L2 Book Levels
    input book_level_t [BOOK_DEPTH-1:0] bid_levels,
    input book_level_t [BOOK_DEPTH-1:0] ask_levels
);

    logic        prev_stall;
    logic [63:0] prev_data;
    logic [7:0]  prev_keep;
    logic        prev_last;
    logic        ouch_in_frame;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            prev_stall    <= 1'b0;
            prev_data     <= 64'd0;
            prev_keep     <= 8'd0;
            prev_last     <= 1'b0;
            ouch_in_frame <= 1'b0;
        end else begin
            prev_stall <= m_ouch_valid && !m_ouch_ready;
            prev_data  <= m_ouch_data;
            prev_keep  <= m_ouch_keep;
            prev_last  <= m_ouch_last;

            if (m_ouch_valid && m_ouch_ready) begin
                ouch_in_frame <= !m_ouch_last;
            end

            // 1. AXI4-Stream Stability: stalled OUCH beat must hold valid/payload steady
            if (prev_stall) begin
                assert (m_ouch_valid) else $fatal(1, "SVA FAIL: m_ouch_valid dropped during stall");
                assert (m_ouch_data == prev_data) else $fatal(1, "SVA FAIL: m_ouch_data mutated during stall");
                assert (m_ouch_keep == prev_keep) else $fatal(1, "SVA FAIL: m_ouch_keep mutated during stall");
                assert (m_ouch_last == prev_last) else $fatal(1, "SVA FAIL: m_ouch_last mutated during stall");
            end

            // 2. Kill-Switch Safety: never start a new OUCH order while kill_latched is asserted
            if (obs_kill_latched && !ouch_in_frame) begin
                assert (!m_ouch_valid) else $fatal(1, "SVA FAIL: new OUCH frame started while kill_latched=1");
            end

            // 3. Crossed-Book Snapshot Consistency
            if (obs_snap_valid) begin
                assert (obs_snap_crossed == (obs_best_bid_valid && obs_best_ask_valid &&
                                             (obs_best_bid_price >= obs_best_ask_price)))
                    else $fatal(1, "SVA FAIL: obs_snap_crossed inconsistent with BBO");
            end

            // 4. Strict L2 Book Price Ordering
            for (int i = 0; i < BOOK_DEPTH - 1; i++) begin
                if (bid_levels[i].valid && bid_levels[i + 1].valid) begin
                    assert (bid_levels[i].price > bid_levels[i + 1].price)
                        else $fatal(1, "SVA FAIL: bid_levels not strictly descending");
                end
                if (ask_levels[i].valid && ask_levels[i + 1].valid) begin
                    assert (ask_levels[i].price < ask_levels[i + 1].price)
                        else $fatal(1, "SVA FAIL: ask_levels not strictly ascending");
                end
            end
        end
    end

endmodule : t2t_assertions
// synthesis translate_on
