//------------------------------------------------------------------------------
// File        : itch_pkg.sv
// Description : Nasdaq TotalView-ITCH 5.0 protocol constants, opcodes,
//               message byte lengths, and internal parsed event structs.
//               All wire fields are Big-Endian (network byte order) with
//               byte 0 mapped to data[63:56] on the 64-bit streaming bus.
//------------------------------------------------------------------------------
/* verilator lint_off UNUSEDPARAM */
package itch_pkg;

    // -------------------------------------------------------------------------
    // ITCH 5.0 Message Type Opcodes (ASCII)
    // -------------------------------------------------------------------------
    localparam logic [7:0] MSG_SYSTEM_EVENT   = 8'h53; // 'S' (12 bytes)
    localparam logic [7:0] MSG_STOCK_DIR      = 8'h52; // 'R' (39 bytes)
    localparam logic [7:0] MSG_ADD_ORDER      = 8'h41; // 'A' (36 bytes)
    localparam logic [7:0] MSG_ADD_ORDER_MPID = 8'h46; // 'F' (40 bytes)
    localparam logic [7:0] MSG_ORDER_EXEC     = 8'h45; // 'E' (31 bytes)
    localparam logic [7:0] MSG_ORDER_EXEC_PX  = 8'h43; // 'C' (36 bytes)
    localparam logic [7:0] MSG_ORDER_CANCEL   = 8'h58; // 'X' (23 bytes)
    localparam logic [7:0] MSG_ORDER_DELETE   = 8'h44; // 'D' (19 bytes)
    localparam logic [7:0] MSG_ORDER_REPLACE  = 8'h55; // 'U' (35 bytes)

    // -------------------------------------------------------------------------
    // Side Indicators (ASCII)
    // -------------------------------------------------------------------------
    localparam logic [7:0] SIDE_BUY  = 8'h42; // 'B'
    localparam logic [7:0] SIDE_SELL = 8'h53; // 'S'

    // -------------------------------------------------------------------------
    // Internal Normalized Event Opcodes
    // -------------------------------------------------------------------------
    typedef enum logic [2:0] {
        EVT_NONE    = 3'd0,
        EVT_ADD     = 3'd1,
        EVT_EXEC    = 3'd2,
        EVT_CANCEL  = 3'd3,
        EVT_DELETE  = 3'd4,
        EVT_REPLACE = 3'd5
    } itch_evt_e;

    // -------------------------------------------------------------------------
    // Parsed ITCH Event Struct (Parser -> Order Book)
    // Prices are unsigned 32-bit fixed-point (1e-4 USD, e.g. $100.00 = 1000000).
    // -------------------------------------------------------------------------
    typedef struct packed {
        itch_evt_e    evt_type;
        logic [15:0]  stock_locate;
        logic [15:0]  tracking_num;
        logic [47:0]  timestamp;      // Nanoseconds since midnight
        logic [63:0]  order_ref;      // Original order ref for U/E/X/D, new for A/F
        logic [63:0]  new_order_ref;  // Replacement order ref (valid for EVT_REPLACE)
        logic         is_bid;         // 1 = Buy ('B'), 0 = Sell ('S')
        logic [31:0]  qty;            // Shares (add, exec, cancel, or new replace qty)
        logic [31:0]  price;          // 1e-4 USD fixed-point (valid for A/F/U)
        logic [63:0]  rx_seq_id;      // Hardware arrival sequence ID for latency tracking
    } itch_parsed_t;

    // -------------------------------------------------------------------------
    // Order Book L2 Price Level Struct (Top-5 exposed downstream)
    // -------------------------------------------------------------------------
    localparam int TOP_LEVELS = 5;

    typedef struct packed {
        logic        valid;
        logic [31:0] price;
        logic [31:0] qty;
        logic [15:0] order_count;
    } book_level_t;

    // -------------------------------------------------------------------------
    // Order Book Snapshot Struct (Order Book -> MM Strategy)
    // -------------------------------------------------------------------------
    typedef struct packed {
        logic [47:0]  timestamp;
        logic [15:0]  stock_locate;
        logic [63:0]  rx_seq_id;
        itch_evt_e    trigger_evt;
        logic         crossed_book;    // best_bid_valid && best_ask_valid && bid >= ask
        logic         best_bid_valid;
        logic [31:0]  best_bid_price;
        logic [31:0]  best_bid_qty;
        logic         best_ask_valid;
        logic [31:0]  best_ask_price;
        logic [31:0]  best_ask_qty;
        book_level_t [TOP_LEVELS-1:0] bids; // Index 0 = Best Bid
        book_level_t [TOP_LEVELS-1:0] asks; // Index 0 = Best Ask
    } book_snapshot_t;

endpackage : itch_pkg
/* verilator lint_on UNUSEDPARAM */
