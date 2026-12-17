//------------------------------------------------------------------------------
// File        : order_book.sv
// Description : Hardware L2 Order Book + 4-way Set-Associative Order-ID Table
//               with 16-entry Victim CAM and Speculative Cut-Through Prefetch.
//               Maintains BOOK_DEPTH sorted price levels per side and outputs
//               the Top-5 BBO/L2 snapshot on each valid book mutation.
//               Latency: 1 cycle (cut-through A/F/E), 2 cycles (D/X/Replace).
//------------------------------------------------------------------------------
module order_book
    import itch_pkg::*;
#(
    parameter int BOOK_DEPTH   = 32, // Internal sorted levels per side (>= TOP_LEVELS)
    parameter int HASH_BITS    = 9,  // 2^9 = 512 sets x 4 ways = 2048 tracked orders
    parameter int VICTIM_DEPTH = 16  // Fully-associative overflow CAM
) (
    input  logic           clk,
    input  logic           rst_n,

    // Parsed ITCH Event Input
    input  logic           in_valid,
    output logic           in_ready,
    input  itch_parsed_t   in_evt,

    // Speculative Cut-Through Prefetch Input (from itch_parser Beat 2)
    input  logic           prefetch_valid,
    input  logic [63:0]    prefetch_order_ref,

    // L2 Book Snapshot Output
    output logic           out_valid,
    input  logic           out_ready,
    output book_snapshot_t out_snap,

    // Telemetry Counters
    output logic [31:0]    stat_book_updates,
    output logic [31:0]    stat_order_misses,
    output logic [31:0]    stat_table_full,
    output logic [31:0]    stat_cut_through,
    output logic [31:0]    stat_vcam_spills
);

    localparam int NUM_SETS = (1 << HASH_BITS);
    localparam int NUM_WAYS = 4;
    localparam int VCAM_W   = $clog2(VICTIM_DEPTH);

    typedef struct packed {
        logic        is_bid;
        logic [63:0] order_ref;
        logic [31:0] price;
        logic [31:0] qty;
    } order_slot_t;

    typedef enum logic [1:0] {
        ST_IDLE        = 2'd0,
        ST_APPLY       = 2'd1,
        ST_REPLACE_INS = 2'd2
    } state_e;

    state_e state;

    // -------------------------------------------------------------------------
    // Order-ID Tracking Table (4-way Set-Associative + 16-entry Victim CAM)
    // -------------------------------------------------------------------------
    logic [NUM_WAYS-1:0]     slot_valid [0:NUM_SETS-1];
    order_slot_t             slot_data  [0:NUM_SETS-1][0:NUM_WAYS-1];
    logic [VICTIM_DEPTH-1:0] vcam_valid;
    order_slot_t             vcam_data  [0:VICTIM_DEPTH-1];

    // Sorted L2 Price Levels (Index 0 = Best Bid / Best Ask)
    book_level_t [BOOK_DEPTH-1:0] bid_levels;
    book_level_t [BOOK_DEPTH-1:0] ask_levels;

    // Latched transaction state
    itch_parsed_t                 r_evt;
    logic [HASH_BITS-1:0]         r_set_idx;
    logic [NUM_WAYS-1:0]          rd_valid;
    order_slot_t                  rd_slot [0:NUM_WAYS-1];

    // Speculative Cut-Through Prefetch Buffer
    logic                         pf_valid;
    logic [63:0]                  pf_order_ref;
    logic [HASH_BITS-1:0]         pf_set_idx;
    logic [NUM_WAYS-1:0]          pf_rd_valid;
    order_slot_t                  pf_rd_slot [0:NUM_WAYS-1];

    // Replace staging registers
    logic                         rep_is_bid;
    logic                         rep_found;
    logic [HASH_BITS-1:0]         rep_new_set;

    // -------------------------------------------------------------------------
    // XOR-Fold Hash Function for 64-bit Order Reference Numbers
    // -------------------------------------------------------------------------
    function automatic logic [HASH_BITS-1:0] hash_order_ref(input logic [63:0] ref_num);
        logic [HASH_BITS-1:0] h;
        h = '0;
        for (int b = 0; b < 64; b += HASH_BITS) begin
            for (int k = 0; k < HASH_BITS; k++) begin
                if ((b + k) < 64) begin
                    h[k] = h[k] ^ ref_num[b + k];
                end
            end
        end
        return h;
    endfunction

    // -------------------------------------------------------------------------
    // Pure Combinational L2 Level Insert / Add Helper
    // -------------------------------------------------------------------------
    function automatic book_level_t [BOOK_DEPTH-1:0] book_add_qty(
        input book_level_t [BOOK_DEPTH-1:0] cur,
        input logic                         is_bid,
        input logic [31:0]                  px,
        input logic [31:0]                  qty
    );
        book_level_t [BOOK_DEPTH-1:0] nxt;
        logic        hit;
        int          hit_idx;
        logic        ins;
        int          ins_idx;

        nxt     = cur;
        hit     = 1'b0;
        hit_idx = 0;
        ins     = 1'b0;
        ins_idx = 0;

        for (int i = 0; i < BOOK_DEPTH; i++) begin
            if (!hit && cur[i].valid && (cur[i].price == px)) begin
                hit     = 1'b1;
                hit_idx = i;
            end
        end

        if (hit) begin
            nxt[hit_idx].qty         = cur[hit_idx].qty + qty;
            nxt[hit_idx].order_count = cur[hit_idx].order_count + 16'd1;
        end else begin
            for (int i = 0; i < BOOK_DEPTH; i++) begin
                if (!ins) begin
                    if (!cur[i].valid ||
                        (is_bid ? (px > cur[i].price) : (px < cur[i].price))) begin
                        ins     = 1'b1;
                        ins_idx = i;
                    end
                end
            end

            if (ins) begin
                for (int j = 0; j < BOOK_DEPTH; j++) begin
                    if (j < ins_idx) begin
                        nxt[j] = cur[j];
                    end else if (j == ins_idx) begin
                        nxt[j].valid       = 1'b1;
                        nxt[j].price       = px;
                        nxt[j].qty         = qty;
                        nxt[j].order_count = 16'd1;
                    end else begin
                        nxt[j] = cur[j - 1];
                    end
                end
            end
        end
        return nxt;
    endfunction

    // -------------------------------------------------------------------------
    // Pure Combinational L2 Level Subtract / Delete Helper
    // -------------------------------------------------------------------------
    function automatic book_level_t [BOOK_DEPTH-1:0] book_sub_qty(
        input book_level_t [BOOK_DEPTH-1:0] cur,
        input logic [31:0]                  px,
        input logic [31:0]                  qty,
        input logic                         dec_order_cnt
    );
        book_level_t [BOOK_DEPTH-1:0] nxt;
        logic        hit;
        int          hit_idx;
        logic [31:0] rem_qty;

        nxt     = cur;
        hit     = 1'b0;
        hit_idx = 0;

        for (int i = 0; i < BOOK_DEPTH; i++) begin
            if (!hit && cur[i].valid && (cur[i].price == px)) begin
                hit     = 1'b1;
                hit_idx = i;
            end
        end

        if (hit) begin
            rem_qty = (cur[hit_idx].qty > qty) ? (cur[hit_idx].qty - qty) : 32'd0;
            if (rem_qty == 32'd0) begin
                for (int j = 0; j < BOOK_DEPTH; j++) begin
                    if (j < hit_idx) begin
                        nxt[j] = cur[j];
                    end else if (j < BOOK_DEPTH - 1) begin
                        nxt[j] = cur[j + 1];
                    end else begin
                        nxt[j] = '0;
                    end
                end
            end else begin
                nxt[hit_idx].qty = rem_qty;
                if (dec_order_cnt && (cur[hit_idx].order_count > 16'd0)) begin
                    nxt[hit_idx].order_count = cur[hit_idx].order_count - 16'd1;
                end
            end
        end
        return nxt;
    endfunction

    // -------------------------------------------------------------------------
    // Pack Top-5 Snapshot Helper
    // -------------------------------------------------------------------------
    function automatic book_snapshot_t build_snapshot(
        input book_level_t [BOOK_DEPTH-1:0] bids,
        input book_level_t [BOOK_DEPTH-1:0] asks,
        input logic [47:0]                  timestamp,
        input logic [15:0]                  stock_locate,
        input logic [63:0]                  rx_seq_id,
        input itch_evt_e                    trigger_evt
    );
        book_snapshot_t snap;
        snap                = '0;
        snap.timestamp      = timestamp;
        snap.stock_locate   = stock_locate;
        snap.rx_seq_id      = rx_seq_id;
        snap.trigger_evt    = trigger_evt;
        snap.best_bid_valid = bids[0].valid;
        snap.best_bid_price = bids[0].price;
        snap.best_bid_qty   = bids[0].qty;
        snap.best_ask_valid = asks[0].valid;
        snap.best_ask_price = asks[0].price;
        snap.best_ask_qty   = asks[0].qty;
        snap.crossed_book   = bids[0].valid && asks[0].valid && (bids[0].price >= asks[0].price);
        for (int k = 0; k < TOP_LEVELS; k++) begin
            snap.bids[k] = bids[k];
            snap.asks[k] = asks[k];
        end
        return snap;
    endfunction

    assign in_ready = (state == ST_IDLE) && (!out_valid || out_ready);

    // -------------------------------------------------------------------------
    // Shared Cut-Through / Normal Apply Mux + Parallel Hash & Victim CAM Lookup
    // -------------------------------------------------------------------------
    logic                 cut_through_hit;
    logic                 apply_now;
    itch_parsed_t         cur_evt;
    logic [HASH_BITS-1:0] cur_set_idx;
    logic [NUM_WAYS-1:0]  cur_rd_valid;
    order_slot_t          cur_rd_slot [0:NUM_WAYS-1];

    logic                 hit_found;
    logic                 hit_in_vcam;
    logic [1:0]           hit_way;
    logic [VCAM_W-1:0]    hit_vcam_idx;
    logic                 hit_is_bid;
    logic [31:0]          hit_price;
    logic [31:0]          hit_qty;
    logic                 free_found;
    logic [1:0]           free_way;
    logic                 vcam_free_found;
    logic [VCAM_W-1:0]    vcam_free_idx;

    always_comb begin
        cut_through_hit = (state == ST_IDLE)
                       && in_valid
                       && in_ready
                       && (in_evt.evt_type != EVT_NONE)
                       && pf_valid
                       && (pf_order_ref == in_evt.order_ref);

        apply_now = (state == ST_APPLY) || cut_through_hit;

        if (state == ST_IDLE) begin
            cur_evt      = in_evt;
            cur_set_idx  = pf_set_idx;
            cur_rd_valid = pf_rd_valid;
            for (int w = 0; w < NUM_WAYS; w++) begin
                cur_rd_slot[w] = pf_rd_slot[w];
            end
        end else begin
            cur_evt      = r_evt;
            cur_set_idx  = r_set_idx;
            cur_rd_valid = rd_valid;
            for (int w = 0; w < NUM_WAYS; w++) begin
                cur_rd_slot[w] = rd_slot[w];
            end
        end

        hit_found       = 1'b0;
        hit_in_vcam     = 1'b0;
        hit_way         = 2'd0;
        hit_vcam_idx    = '0;
        hit_is_bid      = 1'b0;
        hit_price       = 32'd0;
        hit_qty         = 32'd0;
        free_found      = 1'b0;
        free_way        = 2'd0;
        vcam_free_found = 1'b0;
        vcam_free_idx   = '0;

        for (int w = 0; w < NUM_WAYS; w++) begin
            if (!hit_found && cur_rd_valid[w] && (cur_rd_slot[w].order_ref == cur_evt.order_ref)) begin
                hit_found  = 1'b1;
                hit_way    = w[1:0];
                hit_is_bid = cur_rd_slot[w].is_bid;
                hit_price  = cur_rd_slot[w].price;
                hit_qty    = cur_rd_slot[w].qty;
            end
            if (!free_found && !cur_rd_valid[w]) begin
                free_found = 1'b1;
                free_way   = w[1:0];
            end
        end

        for (int v = 0; v < VICTIM_DEPTH; v++) begin
            if (!hit_found && vcam_valid[v] && (vcam_data[v].order_ref == cur_evt.order_ref)) begin
                hit_found    = 1'b1;
                hit_in_vcam  = 1'b1;
                hit_vcam_idx = v[VCAM_W-1:0];
                hit_is_bid   = vcam_data[v].is_bid;
                hit_price    = vcam_data[v].price;
                hit_qty      = vcam_data[v].qty;
            end
            if (!vcam_free_found && !vcam_valid[v]) begin
                vcam_free_found = 1'b1;
                vcam_free_idx   = v[VCAM_W-1:0];
            end
        end
    end

    logic _unused_tracking;
    assign _unused_tracking = &{1'b0, cur_evt.tracking_num};

    // -------------------------------------------------------------------------
    // Sequential Book State Machine
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state             <= ST_IDLE;
            out_valid         <= 1'b0;
            out_snap          <= '0;
            bid_levels        <= '0;
            ask_levels        <= '0;
            r_evt             <= '0;
            r_set_idx         <= '0;
            rd_valid          <= '0;
            pf_valid          <= 1'b0;
            pf_order_ref      <= 64'd0;
            pf_set_idx        <= '0;
            vcam_valid        <= '0;
            for (int w = 0; w < NUM_WAYS; w++) begin
                rd_slot[w]    <= '0;
                pf_rd_slot[w] <= '0;
            end
            pf_rd_valid       <= '0;
            for (int v = 0; v < VICTIM_DEPTH; v++) begin
                vcam_data[v] <= '0;
            end
            rep_is_bid        <= 1'b0;
            rep_found         <= 1'b0;
            rep_new_set       <= '0;
            stat_book_updates <= 32'd0;
            stat_order_misses <= 32'd0;
            stat_table_full   <= 32'd0;
            stat_cut_through  <= 32'd0;
            stat_vcam_spills  <= 32'd0;
            for (int s = 0; s < NUM_SETS; s++) begin
                slot_valid[s] <= '0;
            end
        end else begin
            if (out_valid && out_ready) begin
                out_valid <= 1'b0;
            end

            // Capture speculative prefetch only when idle and not colliding with an active write
            if ((state == ST_IDLE) && !in_valid && prefetch_valid) begin
                logic [HASH_BITS-1:0] p_idx;
                p_idx        = hash_order_ref(prefetch_order_ref);
                pf_valid     <= 1'b1;
                pf_order_ref <= prefetch_order_ref;
                pf_set_idx   <= p_idx;
                pf_rd_valid  <= slot_valid[p_idx];
                for (int w = 0; w < NUM_WAYS; w++) begin
                    pf_rd_slot[w] <= slot_data[p_idx][w];
                end
            end else if ((state == ST_IDLE) && in_valid && in_ready) begin
                pf_valid <= 1'b0;
            end

            if (apply_now) begin
                book_level_t [BOOK_DEPTH-1:0] nxt_bids;
                book_level_t [BOOK_DEPTH-1:0] nxt_asks;
                nxt_bids = bid_levels;
                nxt_asks = ask_levels;

                if (cut_through_hit) begin
                    stat_cut_through <= stat_cut_through + 32'd1;
                    r_evt            <= in_evt;
                    r_set_idx        <= pf_set_idx;
                end

                case (cur_evt.evt_type)
                    EVT_ADD: begin
                        if (cur_evt.qty > 32'd0) begin
                            if (!hit_found) begin
                                if (free_found) begin
                                    slot_valid[cur_set_idx][free_way]      <= 1'b1;
                                    slot_data[cur_set_idx][free_way].is_bid    <= cur_evt.is_bid;
                                    slot_data[cur_set_idx][free_way].order_ref <= cur_evt.order_ref;
                                    slot_data[cur_set_idx][free_way].price     <= cur_evt.price;
                                    slot_data[cur_set_idx][free_way].qty       <= cur_evt.qty;
                                end else if (vcam_free_found) begin
                                    vcam_valid[vcam_free_idx]           <= 1'b1;
                                    vcam_data[vcam_free_idx].is_bid     <= cur_evt.is_bid;
                                    vcam_data[vcam_free_idx].order_ref  <= cur_evt.order_ref;
                                    vcam_data[vcam_free_idx].price      <= cur_evt.price;
                                    vcam_data[vcam_free_idx].qty        <= cur_evt.qty;
                                    stat_vcam_spills                    <= stat_vcam_spills + 32'd1;
                                end else begin
                                    stat_table_full <= stat_table_full + 32'd1;
                                end
                            end

                            if (cur_evt.is_bid) begin
                                nxt_bids = book_add_qty(bid_levels, 1'b1, cur_evt.price, cur_evt.qty);
                            end else begin
                                nxt_asks = book_add_qty(ask_levels, 1'b0, cur_evt.price, cur_evt.qty);
                            end
                            bid_levels        <= nxt_bids;
                            ask_levels        <= nxt_asks;
                            out_snap          <= build_snapshot(nxt_bids, nxt_asks, cur_evt.timestamp, cur_evt.stock_locate, cur_evt.rx_seq_id, cur_evt.evt_type);
                            out_valid         <= 1'b1;
                            stat_book_updates <= stat_book_updates + 32'd1;
                        end
                        state <= ST_IDLE;
                    end

                    EVT_EXEC,
                    EVT_CANCEL: begin
                        if (hit_found) begin
                            logic [31:0] d_qty;
                            logic [31:0] rem_qty;
                            logic        fully_gone;

                            d_qty      = (cur_evt.qty >= hit_qty) ? hit_qty : cur_evt.qty;
                            rem_qty    = hit_qty - d_qty;
                            fully_gone = (rem_qty == 32'd0);

                            if (hit_in_vcam) begin
                                if (fully_gone) begin
                                    vcam_valid[hit_vcam_idx] <= 1'b0;
                                end else begin
                                    vcam_data[hit_vcam_idx].qty <= rem_qty;
                                end
                            end else begin
                                if (fully_gone) begin
                                    slot_valid[cur_set_idx][hit_way] <= 1'b0;
                                end else begin
                                    slot_data[cur_set_idx][hit_way].qty <= rem_qty;
                                end
                            end

                            if (hit_is_bid) begin
                                nxt_bids = book_sub_qty(bid_levels, hit_price, d_qty, fully_gone);
                            end else begin
                                nxt_asks = book_sub_qty(ask_levels, hit_price, d_qty, fully_gone);
                            end
                            bid_levels        <= nxt_bids;
                            ask_levels        <= nxt_asks;
                            out_snap          <= build_snapshot(nxt_bids, nxt_asks, cur_evt.timestamp, cur_evt.stock_locate, cur_evt.rx_seq_id, cur_evt.evt_type);
                            out_valid         <= 1'b1;
                            stat_book_updates <= stat_book_updates + 32'd1;
                        end else begin
                            stat_order_misses <= stat_order_misses + 32'd1;
                        end
                        state <= ST_IDLE;
                    end

                    EVT_DELETE: begin
                        if (hit_found) begin
                            if (hit_in_vcam) begin
                                vcam_valid[hit_vcam_idx] <= 1'b0;
                            end else begin
                                slot_valid[cur_set_idx][hit_way] <= 1'b0;
                            end

                            if (hit_is_bid) begin
                                nxt_bids = book_sub_qty(bid_levels, hit_price, hit_qty, 1'b1);
                            end else begin
                                nxt_asks = book_sub_qty(ask_levels, hit_price, hit_qty, 1'b1);
                            end
                            bid_levels        <= nxt_bids;
                            ask_levels        <= nxt_asks;
                            out_snap          <= build_snapshot(nxt_bids, nxt_asks, cur_evt.timestamp, cur_evt.stock_locate, cur_evt.rx_seq_id, cur_evt.evt_type);
                            out_valid         <= 1'b1;
                            stat_book_updates <= stat_book_updates + 32'd1;
                        end else begin
                            stat_order_misses <= stat_order_misses + 32'd1;
                        end
                        state <= ST_IDLE;
                    end

                    EVT_REPLACE: begin
                        logic [HASH_BITS-1:0] new_idx;
                        new_idx = hash_order_ref(cur_evt.new_order_ref);
                        if (hit_found) begin
                            if (hit_in_vcam) begin
                                vcam_valid[hit_vcam_idx] <= 1'b0;
                            end else begin
                                slot_valid[cur_set_idx][hit_way] <= 1'b0;
                            end

                            if (hit_is_bid) begin
                                nxt_bids = book_sub_qty(bid_levels, hit_price, hit_qty, 1'b1);
                            end else begin
                                nxt_asks = book_sub_qty(ask_levels, hit_price, hit_qty, 1'b1);
                            end
                            bid_levels  <= nxt_bids;
                            ask_levels  <= nxt_asks;
                            rep_is_bid  <= hit_is_bid;
                            rep_found   <= 1'b1;
                            rep_new_set <= new_idx;

                            if (!hit_in_vcam && (new_idx == cur_set_idx)) begin
                                logic [NUM_WAYS-1:0] masked_v;
                                masked_v          = cur_rd_valid;
                                masked_v[hit_way] = 1'b0;
                                rd_valid          <= masked_v;
                                for (int w = 0; w < NUM_WAYS; w++) begin
                                    rd_slot[w] <= slot_data[new_idx][w];
                                end
                            end else begin
                                rd_valid <= slot_valid[new_idx];
                                for (int w = 0; w < NUM_WAYS; w++) begin
                                    rd_slot[w] <= slot_data[new_idx][w];
                                end
                            end
                            state <= ST_REPLACE_INS;
                        end else begin
                            stat_order_misses <= stat_order_misses + 32'd1;
                            state             <= ST_IDLE;
                        end
                    end

                    default: state <= ST_IDLE;
                endcase
            end else if (state == ST_IDLE) begin
                if (in_valid && in_ready && (in_evt.evt_type != EVT_NONE)) begin
                    logic [HASH_BITS-1:0] idx;
                    idx       = hash_order_ref(in_evt.order_ref);
                    r_evt     <= in_evt;
                    r_set_idx <= idx;
                    rd_valid  <= slot_valid[idx];
                    for (int w = 0; w < NUM_WAYS; w++) begin
                        rd_slot[w] <= slot_data[idx][w];
                    end
                    state <= ST_APPLY;
                end
            end else if (state == ST_REPLACE_INS) begin
                book_level_t [BOOK_DEPTH-1:0] nxt_bids;
                book_level_t [BOOK_DEPTH-1:0] nxt_asks;
                logic        ins_free_found;
                logic [1:0]  ins_free_way;

                nxt_bids       = bid_levels;
                nxt_asks       = ask_levels;
                ins_free_found = 1'b0;
                ins_free_way   = 2'd0;

                for (int w = 0; w < NUM_WAYS; w++) begin
                    if (!ins_free_found && !rd_valid[w]) begin
                        ins_free_found = 1'b1;
                        ins_free_way   = w[1:0];
                    end
                end

                if (rep_found && (r_evt.qty > 32'd0)) begin
                    if (ins_free_found) begin
                        slot_valid[rep_new_set][ins_free_way]           <= 1'b1;
                        slot_data[rep_new_set][ins_free_way].is_bid     <= rep_is_bid;
                        slot_data[rep_new_set][ins_free_way].order_ref  <= r_evt.new_order_ref;
                        slot_data[rep_new_set][ins_free_way].price      <= r_evt.price;
                        slot_data[rep_new_set][ins_free_way].qty        <= r_evt.qty;
                    end else if (vcam_free_found) begin
                        vcam_valid[vcam_free_idx]           <= 1'b1;
                        vcam_data[vcam_free_idx].is_bid     <= rep_is_bid;
                        vcam_data[vcam_free_idx].order_ref  <= r_evt.new_order_ref;
                        vcam_data[vcam_free_idx].price      <= r_evt.price;
                        vcam_data[vcam_free_idx].qty        <= r_evt.qty;
                        stat_vcam_spills                    <= stat_vcam_spills + 32'd1;
                    end else begin
                        stat_table_full <= stat_table_full + 32'd1;
                    end

                    if (rep_is_bid) begin
                        nxt_bids = book_add_qty(bid_levels, 1'b1, r_evt.price, r_evt.qty);
                    end else begin
                        nxt_asks = book_add_qty(ask_levels, 1'b0, r_evt.price, r_evt.qty);
                    end
                    bid_levels        <= nxt_bids;
                    ask_levels        <= nxt_asks;
                    out_snap          <= build_snapshot(nxt_bids, nxt_asks, r_evt.timestamp, r_evt.stock_locate, r_evt.rx_seq_id, r_evt.evt_type);
                    out_valid         <= 1'b1;
                    stat_book_updates <= stat_book_updates + 32'd1;
                end
                state <= ST_IDLE;
            end
        end
    end

endmodule : order_book
