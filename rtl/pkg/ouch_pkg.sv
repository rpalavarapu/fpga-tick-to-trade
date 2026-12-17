//------------------------------------------------------------------------------
// File        : ouch_pkg.sv
// Description : Nasdaq OUCH 5.0 Order Entry protocol constants, internal order
//               intent struct, risk rejection codes, and 36-byte Enter Order
//               wire layout (Big-Endian on 64-bit streaming output).
//------------------------------------------------------------------------------
/* verilator lint_off UNUSEDPARAM */
package ouch_pkg;

    // -------------------------------------------------------------------------
    // OUCH 5.0 Message Types & Constants
    // -------------------------------------------------------------------------
    localparam logic [7:0] OUCH_MSG_ENTER_ORDER = 8'h4F; // 'O' (36 bytes base)
    localparam logic [7:0] OUCH_SIDE_BUY        = 8'h42; // 'B'
    localparam logic [7:0] OUCH_SIDE_SELL       = 8'h53; // 'S'
    localparam logic [7:0] OUCH_DISPLAY_VISIBLE = 8'h59; // 'Y'
    localparam logic [7:0] OUCH_CAP_PRINCIPAL   = 8'h50; // 'P'
    localparam logic [7:0] OUCH_ISO_NO          = 8'h4E; // 'N'
    localparam logic [7:0] OUCH_CROSS_NONE      = 8'h4E; // 'N'
    localparam logic [31:0] OUCH_TIF_IOC        = 32'd0; // Immediate-Or-Cancel
    localparam logic [31:0] OUCH_TIF_DAY        = 32'd99999;

    // -------------------------------------------------------------------------
    // Internal Order Intent (MM Strategy -> Risk Gate)
    // -------------------------------------------------------------------------
    typedef struct packed {
        logic        is_bid;          // 1 = Buy, 0 = Sell
        logic [31:0] price;           // Fixed-point 1e-4 USD
        logic [31:0] qty;             // Shares
        logic [47:0] src_timestamp;   // Triggering ITCH timestamp
        logic [63:0] rx_seq_id;       // Hardware arrival sequence ID
    } order_intent_t;

    // -------------------------------------------------------------------------
    // Risk Gate Rejection Reason Bitmask
    // -------------------------------------------------------------------------
    typedef enum logic [2:0] {
        RISK_OK            = 3'd0,
        RISK_KILL_SWITCH   = 3'd1,
        RISK_MAX_ORDER_SZ  = 3'd2,
        RISK_MAX_POSITION  = 3'd3,
        RISK_RATE_LIMIT    = 3'd4
    } risk_reason_e;

    // -------------------------------------------------------------------------
    // OUCH 5.0 Enter Order Base Packet (36 bytes -> 5 x 64-bit beats)
    //
    // Byte Layout (Big-Endian):
    //   [0]      Message Type ('O' = 0x4F)
    //   [1..4]   UserRefNum (uint32)
    //   [5]      Side ('B' / 'S')
    //   [6..9]   Quantity (uint32)
    //   [10..17] Symbol (8-byte ASCII, space-padded)
    //   [18..25] Price (uint64, fixed-point 1e-4 USD)
    //   [26..29] TimeInForce (uint32)
    //   [30]     Display ('Y')
    //   [31]     Capacity ('P')
    //   [32]     IntermarketSweepEligibility ('N')
    //   [33]     CrossType ('N')
    //   [34..35] AppendageLength (uint16 = 0)
    // -------------------------------------------------------------------------
    localparam int OUCH_ENTER_BYTES = 36;
    localparam int OUCH_ENTER_BEATS = 5;

    typedef struct packed {
        logic [7:0]  msg_type;
        logic [31:0] user_ref_num;
        logic [7:0]  side;
        logic [31:0] qty;
        logic [63:0] symbol;
        logic [63:0] price;
        logic [31:0] time_in_force;
        logic [7:0]  display;
        logic [7:0]  capacity;
        logic [7:0]  iso_flag;
        logic [7:0]  cross_type;
        logic [15:0] appendage_len;
    } ouch_enter_order_t; // 36 bytes = 288 bits

endpackage : ouch_pkg
/* verilator lint_on UNUSEDPARAM */
