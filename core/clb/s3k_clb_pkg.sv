package s3k_clb_pkg;

  localparam logic [6:0] OpcodeCustom0 = 7'b0001011;

  localparam logic [2:0] FunctMclbFill    = 3'b000;
  localparam logic [2:0] FunctMclbFlush   = 3'b001;
  localparam logic [2:0] FunctMclbRead    = 3'b010;
  localparam logic [2:0] FunctMclbInvalid = 3'b011;
  localparam logic [2:0] FunctUclbRevoke  = 3'b100;
  localparam logic [2:0] FunctUclbGet     = 3'b101;
  localparam logic [2:0] FunctUclbDelete  = 3'b110;

  localparam logic [11:0] CSR_MCLB_CTL         = 12'h7c0;
  localparam logic [11:0] CSR_MCTABLE_BASE     = 12'h7c1;
  localparam logic [11:0] CSR_MCLB_SETUP_BASE  = 12'h7c2;
  localparam logic [11:0] CSR_MCLB_SETUP_LIMIT = 12'h7c3;
  localparam logic [11:0] CSR_MCLB_SETUP_META  = 12'h7c4;
  localparam logic [11:0] CSR_UCLB_CFR_BASE    = 12'hcc0;
  localparam logic [11:0] CSR_UCLB_CFR_LIMIT   = 12'hcc1;
  localparam logic [11:0] CSR_UCLB_CFR_META    = 12'hcc2;

  localparam logic [1:0] PrivU = 2'b00;
  localparam logic [1:0] PrivM = 2'b11;

  localparam logic [2:0] PermR = 3'b001;
  localparam logic [2:0] PermW = 3'b010;
  localparam logic [2:0] PermX = 3'b100;

  localparam logic [63:0] ErrorValue   = 64'hffff_ffff_ffff_ffff;
  localparam logic [5:0]  IllegalInstr  = 6'd2;
  localparam logic [5:0]  ClbMissCause = 6'd24;

  // Cached capability entry stored in the hardware CLB table. The software
  // replacement policy selects the physical line; hardware only checks owner,
  // bounds, and permissions against LSU accesses.
  typedef struct packed {
    logic        valid;  // Line contains a usable cached capability.
    logic [15:0] pid;    // S3K process that owns this cached capability.
    logic [10:0] index;  // Logical capability-table index.
    logic [8:0]  cfree;  // Remaining child-capability budget.
    logic [8:0]  csize;  // Initial child-capability budget.
    logic [2:0]  perms;  // Cached memory permission bits.
    logic [63:0] base;   // Inclusive byte address lower bound.
    logic [63:0] limit;  // Exclusive byte address upper bound.
  } clb_line_t;

  // CLB table command operation. The command unit serializes all CLB
  // instruction-side table probes and updates through this single port.
  typedef enum logic [3:0] {
    ClbTableCmdNone,
    ClbTableCmdLookupIndex,
    ClbTableCmdReadLine,
    ClbTableCmdFillLine,
    ClbTableCmdFlushAll,
    ClbTableCmdInvalidateLine,
    ClbTableCmdInvalidateIndex,
    ClbTableCmdInvalidateIndexPid,
    ClbTableCmdUpdateCfree
  } clb_table_cmd_op_e;

  // Command-side CLB table request. Not every field is consumed by every
  // operation: line selects physical CLB lines, index/pid select logical
  // capability entries, cfree updates cached parent metadata, and entry carries
  // a complete replacement line for mclb.fill.
  typedef struct packed {
    logic              valid;  // Request is valid this cycle.
    clb_table_cmd_op_e op;     // Table operation to perform.
    logic [15:0]       line;   // Physical CLB line selector.
    logic [10:0]       index;  // Logical capability-table index.
    logic [15:0]       pid;    // S3K process identifier.
    logic [8:0]        cfree;  // Replacement cfree value.
    clb_line_t         entry;  // Full line payload for fill operations.
  } clb_table_cmd_req_t;

  // Command-side CLB table response for lookup and read operations.
  typedef struct packed {
    logic      hit;    // Requested line or logical entry was present.
    clb_line_t entry;  // Matching cached capability.
  } clb_table_cmd_resp_t;

  // Decoded CLB operation selected by the instruction decoder. This enum is
  // used between the CLB FU and the CLB unit instead of carrying funct3.
  typedef enum logic [2:0] {
    ClbCmdMFill,
    ClbCmdMFlush,
    ClbCmdMRead,
    ClbCmdMInvalid,
    ClbCmdURevoke,
    ClbCmdUGet,
    ClbCmdUDelete
  } clb_cmd_op_e;

  // Request issued by the CLB functional unit after scoreboard issue. It
  // contains the decoded operation, architectural operands, current privilege
  // state, and CSR-provided CLB setup values needed by the command unit.
  typedef struct packed {
    clb_cmd_op_e op;           // Decoded CLB command.
    logic [4:0]  rd;           // Destination register encoded by the instruction.
    logic [4:0]  rs1;          // Source register encoded by the instruction.
    logic [63:0] rs1_value;    // Register value used as line or table index.
    logic [1:0]  priv;         // Privilege level observed when the command issues.
    logic [15:0] pid;          // Current S3K process identifier.
    logic [63:0] ctable_base;  // Base address of the in-memory capability table.
    logic [63:0] setup_base;   // Staged base bound for mclb.fill.
    logic [63:0] setup_limit;  // Staged limit bound for mclb.fill.
    logic [31:0] setup_meta;   // Staged packed metadata for mclb.fill.
  } clb_cmd_req_t;

  // Command response returned to the CLB FU. The FU converts this into
  // scoreboard writeback and exception signals.
  typedef struct packed {
    logic [63:0] result;   // Register writeback data.
    logic        we;       // Register writeback enable.
    logic        exc;      // Command raises a synchronous exception.
    logic [5:0]  exccode;  // Exception cause code used when exc is asserted.
  } clb_cmd_resp_t;

  // Combinational LSU access-check request. The LSU presents every enabled
  // U-mode load/store here before the memory operation is allowed to proceed.
  typedef struct packed {
    logic        valid;  // Request is valid this cycle.
    logic [15:0] pid;    // Current S3K process identifier.
    logic [63:0] addr;   // First byte address of the LSU access.
    logic [1:0]  size;   // CVA6 LSU transfer-size encoding.
    logic        write;  // Access is a store when set, otherwise a load.
  } clb_access_req_t;

  // Combinational LSU access-check response. A hit means that one cached line
  // covers the complete transfer; perm_ok additionally checks read/write bits.
  typedef struct packed {
    logic      hit;      // Complete access range is covered by a CLB line.
    logic      perm_ok;  // Covered line permits the requested access type.
    clb_line_t entry;    // Matching line selected for debug and optional use.
  } clb_access_resp_t;

  // Update channel from the CLB unit into the CSR regfile for user-visible
  // capability fetch registers. It is asserted after successful mclb.read,
  // uclb.get, and uclb.delete operations.
  typedef struct packed {
    logic        we;     // Write the CFR CSRs this cycle.
    logic [63:0] base;   // New CFR base value.
    logic [63:0] limit;  // New CFR limit value.
    logic [31:0] meta;   // New packed CFR metadata value.
  } clb_cfr_update_t;

  function automatic logic is_clb_funct(input logic [2:0] funct3);
    unique case (funct3)
      FunctMclbFill,
      FunctMclbFlush,
      FunctMclbRead,
      FunctMclbInvalid,
      FunctUclbRevoke,
      FunctUclbGet,
      FunctUclbDelete: is_clb_funct = 1'b1;
      default:         is_clb_funct = 1'b0;
    endcase
  endfunction

  function automatic logic is_clb_custom_instr(input logic [31:0] instr);
    is_clb_custom_instr = (instr[6:0] == OpcodeCustom0) &&
                          (instr[31:25] == 7'b0) &&
                          (instr[24:20] == 5'b0) &&
                          is_clb_funct(instr[14:12]);
  endfunction

  function automatic logic clb_instr_has_writeback(input logic [2:0] funct3);
    unique case (funct3)
      FunctMclbRead,
      FunctUclbRevoke,
      FunctUclbGet,
      FunctUclbDelete: clb_instr_has_writeback = 1'b1;
      default:         clb_instr_has_writeback = 1'b0;
    endcase
  endfunction

  function automatic logic [31:0] pack_meta(
    input logic [10:0] cap_index,
    input logic [8:0]  cap_free,
    input logic [8:0]  cap_size,
    input logic [2:0]  perms
  );
    pack_meta = {cap_index, cap_free, cap_size, perms};
  endfunction

  function automatic logic [63:0] cap_base_from_range(input logic [63:0] range_word);
    cap_base_from_range = {32'b0, range_word[31:0]};
  endfunction

  function automatic logic [63:0] cap_size_from_range(input logic [63:0] range_word);
    cap_size_from_range = {32'b0, range_word[63:32]};
  endfunction

  function automatic logic [31:0] cap_meta_from_metadata(
    input logic [10:0] index,
    input logic [63:0] metadata_word
  );
    cap_meta_from_metadata = pack_meta(index, metadata_word[31:16],
                                       metadata_word[47:32], metadata_word[58:56]);
  endfunction

endpackage
