// S3K CLB command unit. This module owns the CLB table, executes committed
// mclb/uclb commands, and issues memory requests for capability-table walks.
module s3k_clb_unit
  import ariane_pkg::*;
  import s3k_clb_pkg::*;
#(
  // Number of hardware CLB lines managed by the table.
  parameter int unsigned NumLines = 8
) (
  // Subsystem Clock - SUBSYSTEM
  input  logic clk_i,
  // Asynchronous reset active low - SUBSYSTEM
  input  logic rst_ni,

  // Committed CLB command - CLB_FU
  input  clb_cmd_req_t  cmd_i,
  // CLB command is valid - CLB_FU
  input  logic          cmd_valid_i,
  // CLB command unit can accept a new command - CLB_FU
  output logic          cmd_ready_o,
  // CLB command response - CLB_FU
  output clb_cmd_resp_t cmd_resp_o,
  // CLB command response is valid - CLB_FU
  output logic          cmd_resp_valid_o,

  // CFR CSR update channel - CSR_REGFILE
  output clb_cfr_update_t cfr_update_o,

  // Combinational LSU access-check request - LSU
  input  clb_access_req_t  access_req_i,
  // Combinational LSU access-check response - LSU
  output clb_access_resp_t access_resp_o,

  // Capability-table memory request - DCACHE
  output dcache_req_i_t dcache_req_o,
  // Capability-table memory response - DCACHE
  input  dcache_req_o_t dcache_resp_i,

  // A younger timer-interrupt exception entry is already queued behind the current commit head
  input  logic          revoke_irq_behind_i
);

  localparam int unsigned LineSelectWidth = (NumLines > 1) ? $clog2(NumLines) : 1;

  // Memory-backed uclb.get/uclb.delete operations read capability metadata and
  // address-range words. uclb.delete additionally writes the modified words
  // back, while uclb.revoke walks and updates metadata words only.
  typedef enum logic [3:0] {
    StateIdle,           // No memory command in flight; accept one command.
    StateReadMetaReq,    // Request capability metadata from the table.
    StateReadMetaWait,   // Wait for metadata read data.
    StateReadRangeReq,   // Request capability address range from the table.
    StateReadRangeWait,  // Wait for range read data and finish decode.
    StateWriteMetaReq,   // Write deleted metadata back to the table.
    StateWriteRangeReq,  // Write range back and complete delete.
    StateReadChildMetaReq,   // Request the next child metadata for revoke.
    StateReadChildMetaWait,  // Wait for the child metadata read data.
    StateWriteChildMetaReq,  // Invalidate the child owner for revoke.
    StateWriteParentMetaReq  // Write reclaimed parent cfree for revoke and
                             // decide whether to continue or return.
  } state_e;

  // Tracks which memory-backed command is being serviced by the FSM.
  typedef enum logic [1:0] {
    MemOpNone,   // No memory operation is active.
    MemOpGet,    // uclb.get missed in the hardware table.
    MemOpDelete, // uclb.delete is reading and clearing a table entry.
    MemOpRevoke  // uclb.revoke reclaims a subtree until completion or timer-interrupt yield.
  } mem_op_e;

  state_e state_q;
  mem_op_e mem_op_q;

  // Command fields that must survive across the multi-cycle memory sequence.
  clb_cmd_req_t pending_cmd_q;
  logic [10:0]  pending_index_q;
  logic [15:0]  pending_pid_q;
  logic [63:0]  pending_addr_q;
  // Capability table data captured between metadata/range requests.
  logic [63:0]  read_meta_q;
  logic [63:0]  read_child_meta_q;
  logic [63:0]  write_meta_q;
  logic [63:0]  write_range_q;
  logic [63:0]  write_parent_meta_q;
  logic [10:0]  revoke_child_index_q;
  logic [11:0]  revoke_child_index_sum;
  logic [11:0]  revoke_next_child_index_sum;
  logic [15:0]  revoke_remaining_q;
  // Pulsed one cycle after a D$ grant to validate the outstanding tag.
  logic         tag_valid_q;

  // Registered response and CFR update pulses returned to the FU/CSR regfile.
  clb_cmd_resp_t    resp_q;
  logic             resp_valid_q;
  clb_cfr_update_t  cfr_update_q;

  logic cmd_fire;

  // Serialized command-side CLB table access. CLB instructions and internal
  // delete/revoke maintenance do not issue concurrently.
  clb_table_cmd_req_t  table_cmd_req;
  clb_table_cmd_resp_t table_cmd_resp;

  // Combinational access-check response used by the LSU.
  logic table_access_hit;
  logic table_access_perm_ok;
  clb_line_t table_access_entry;

  // The unit accepts a new command only when no multi-cycle memory operation is
  // active. Responses are one-cycle pulses stored in resp_q/resp_valid_q.
  assign cmd_ready_o       = (state_q == StateIdle);
  assign cmd_fire          = cmd_valid_i && cmd_ready_o;
  assign cmd_resp_o        = resp_q;
  assign cmd_resp_valid_o  = resp_valid_q;
  assign cfr_update_o      = cfr_update_q;
  assign access_resp_o     = '{
    hit:     table_access_hit,
    perm_ok: table_access_perm_ok,
    entry:   table_access_entry
  };
  // While reading parent metadata for uclb.revoke, cfree[10:0] gives the next
  // child offset relative to the parent capability index.
  assign revoke_child_index_sum = {1'b0, pending_index_q} +
                                  {1'b0, dcache_resp_i.data_rdata[26:16]};
  assign revoke_next_child_index_sum = {1'b0, pending_index_q} +
                                       {1'b0, write_parent_meta_q[26:16]};

  // The in-memory capability table stores one 16-byte entry per index.
  function automatic logic [63:0] ctable_addr(
    input logic [63:0] base,
    input logic [10:0] index
  );
    ctable_addr = base + {49'b0, index, 4'b0};
  endfunction

  // Metadata helper functions for the S3K memory capability layout:
  // {rwx[2:0], slot[7:0], csize[15:0], cfree[15:0], owner[15:0]}.
  function automatic logic [15:0] meta_owner(input logic [63:0] metadata);
    meta_owner = metadata[15:0];
  endfunction

  function automatic logic [15:0] meta_cfree(input logic [63:0] metadata);
    meta_cfree = metadata[31:16];
  endfunction

  function automatic logic [15:0] meta_csize(input logic [63:0] metadata);
    meta_csize = metadata[47:32];
  endfunction

  function automatic logic meta_has_children(input logic [63:0] metadata);
    meta_has_children = meta_cfree(metadata) < meta_csize(metadata);
  endfunction

  function automatic logic [15:0] remaining_after_revoke(
    input logic [63:0] parent_metadata,
    input logic [63:0] child_metadata
  );
    remaining_after_revoke = meta_csize(parent_metadata) -
                             (meta_cfree(parent_metadata) + meta_cfree(child_metadata));
  endfunction

  // Select a hardware CLB line from the low bits of rs1. Callers must check that
  // the full rs1 value names an implemented physical line before using this.
  function automatic logic [LineSelectWidth-1:0] line_select(input logic [63:0] value);
    line_select = value[LineSelectWidth-1:0];
  endfunction

  // User-mode capability indices are 11-bit logical table indices.
  function automatic logic user_index_in_range(input logic [63:0] value);
    user_index_in_range = (value[63:11] == '0);
  endfunction

  // Convert base+size in the range word into the exclusive byte upper bound used
  // by CFRs and hardware CLB lines.
  function automatic logic [63:0] cap_limit_from_range(input logic [63:0] range_word);
    cap_limit_from_range = cap_base_from_range(range_word) + cap_size_from_range(range_word);
  endfunction

  // Produce a command response. This task centralizes the one-cycle valid pulse.
  task automatic set_result(
    input logic [63:0] data,
    input logic we,
    input logic exc,
    input logic [5:0] exccode
  );
    resp_q.result  <= data;
    resp_q.we      <= we;
    resp_q.exc     <= exc;
    resp_q.exccode <= exccode;
    resp_valid_q   <= 1'b1;
  endtask

  // Produce a non-exception response. Semantic failures are reported by writing
  // ErrorValue to rd rather than raising an architectural exception.
  task automatic set_ok_result(
    input logic [63:0] data,
    input logic we
  );
    set_result(data, we, 1'b0, '0);
  endtask

  // Produce an illegal-instruction exception for privilege or encoding errors.
  task automatic set_illegal_result();
    set_result('0, 1'b0, 1'b1, IllegalInstr);
  endtask

  // Update the user-visible capability fetch registers in the CSR regfile.
  task automatic set_cfr(
    input logic [63:0] base,
    input logic [63:0] limit,
    input logic [31:0] meta
  );
    cfr_update_q.we    <= 1'b1;
    cfr_update_q.base  <= base;
    cfr_update_q.limit <= limit;
    cfr_update_q.meta  <= meta;
  endtask

  // Drive the D$ request port from the current FSM state. All memory-backed CLB
  // operations use aligned 64-bit accesses to the capability table.
  always_comb begin
    dcache_req_o = '0;
    dcache_req_o.address_index = pending_addr_q[DCACHE_INDEX_WIDTH-1:0];
    dcache_req_o.address_tag   = pending_addr_q[DCACHE_TAG_WIDTH+DCACHE_INDEX_WIDTH-1:
                                                DCACHE_INDEX_WIDTH];
    dcache_req_o.data_be       = '1;
    dcache_req_o.data_size     = 2'b11;
    dcache_req_o.data_id       = '0;
    dcache_req_o.kill_req      = 1'b0;
    dcache_req_o.tag_valid     = tag_valid_q;

    unique case (state_q)
      StateReadMetaReq,
      StateReadRangeReq,
      StateReadChildMetaReq: begin
        // Read one 64-bit capability field word.
        dcache_req_o.data_req = 1'b1;
        dcache_req_o.data_we  = 1'b0;
      end
      StateWriteMetaReq: begin
        // Write the deleted metadata word.
        dcache_req_o.data_req   = 1'b1;
        dcache_req_o.data_we    = 1'b1;
        dcache_req_o.data_wdata = write_meta_q;
      end
      StateWriteRangeReq: begin
        // Rewrite the range word so the two-word capability update stays
        // explicit.
        dcache_req_o.data_req   = 1'b1;
        dcache_req_o.data_we    = 1'b1;
        dcache_req_o.data_wdata = write_range_q;
      end
      StateWriteChildMetaReq,
      StateWriteParentMetaReq: begin
        // Revoke writes child metadata first, then the reclaimed parent
        // metadata. This order mirrors software revoke: a reset midway cannot
        // resurrect a child after the parent has reclaimed it.
        dcache_req_o.data_req   = 1'b1;
        dcache_req_o.data_we    = 1'b1;
        dcache_req_o.data_wdata = write_meta_q;
      end
      default: ;
    endcase
  end

  // Translate CLB instructions and memory-operation completions into a single
  // command-side hardware table operation.
  always_comb begin
    table_cmd_req = '0;

    if (cmd_fire) begin
      unique case (cmd_i.op)
        ClbCmdUGet: begin
          // uclb.get probes the cached table before walking memory.
          if (user_index_in_range(cmd_i.rs1_value)) begin
            table_cmd_req.valid = 1'b1;
            table_cmd_req.op    = ClbTableCmdLookupIndex;
            table_cmd_req.index = cmd_i.rs1_value[10:0];
            table_cmd_req.pid   = cmd_i.pid;
          end
        end

        ClbCmdMRead: begin
          // mclb.read copies one physical line into the CFR CSRs.
          table_cmd_req.valid = 1'b1;
          table_cmd_req.op    = ClbTableCmdReadLine;
          table_cmd_req.line  = line_select(cmd_i.rs1_value);
        end

        ClbCmdMFill: begin
          // mclb.fill installs software-staged bounds and metadata into the
          // explicitly selected hardware line.
          if ((cmd_i.priv == PrivM) &&
              (cmd_i.rs1_value < 64'(NumLines)) &&
              (cmd_i.setup_limit > cmd_i.setup_base)) begin
            table_cmd_req.valid       = 1'b1;
            table_cmd_req.op          = ClbTableCmdFillLine;
            table_cmd_req.line        = line_select(cmd_i.rs1_value);
            table_cmd_req.entry.valid = 1'b1;
            table_cmd_req.entry.pid   = cmd_i.pid;
            table_cmd_req.entry.index = cmd_i.setup_meta[31:21];
            table_cmd_req.entry.cfree = cmd_i.setup_meta[20:12];
            table_cmd_req.entry.csize = cmd_i.setup_meta[11:3];
            table_cmd_req.entry.perms = cmd_i.setup_meta[2:0];
            table_cmd_req.entry.base  = cmd_i.setup_base;
            table_cmd_req.entry.limit = cmd_i.setup_limit;
          end
        end
        ClbCmdMFlush: begin
          // mclb.flush invalidates the complete hardware table.
          if ((cmd_i.priv == PrivM) && (cmd_i.rd == 5'b0) && (cmd_i.rs1 == 5'b0)) begin
            table_cmd_req.valid = 1'b1;
            table_cmd_req.op    = ClbTableCmdFlushAll;
          end
        end
        ClbCmdMInvalid: begin
          // mclb.invalid invalidates one physical hardware line.
          if ((cmd_i.priv == PrivM) && (cmd_i.rs1_value < 64'(NumLines))) begin
            table_cmd_req.valid = 1'b1;
            table_cmd_req.op    = ClbTableCmdInvalidateLine;
            table_cmd_req.line  = line_select(cmd_i.rs1_value);
          end
        end
        default: ;
      endcase
    end

    // Once uclb.delete has been granted its final write, invalidate matching
    // cached copies so subsequent accesses cannot use stale permissions.
    if ((state_q == StateWriteRangeReq) &&
        dcache_resp_i.data_gnt &&
        (mem_op_q == MemOpDelete)) begin
      table_cmd_req.valid = 1'b1;
      table_cmd_req.op    = ClbTableCmdInvalidateIndexPid;
      table_cmd_req.index = pending_index_q;
      table_cmd_req.pid   = pending_pid_q;
    end

    // Once uclb.revoke clears the child owner in memory, invalidate only cached
    // copies of that child. The child can belong to another process, so do not
    // use a PID filter here.
    if ((state_q == StateWriteChildMetaReq) &&
        dcache_resp_i.data_gnt &&
        (mem_op_q == MemOpRevoke)) begin
      table_cmd_req.valid = 1'b1;
      table_cmd_req.op    = ClbTableCmdInvalidateIndex;
      table_cmd_req.index = revoke_child_index_q;
    end

    // Revoke does not delete the parent capability. When the parent cfree
    // writeback is accepted, keep any cached parent line valid and update only
    // its cached cfree metadata.
    if ((state_q == StateWriteParentMetaReq) &&
        dcache_resp_i.data_gnt &&
        (mem_op_q == MemOpRevoke)) begin
      table_cmd_req.valid = 1'b1;
      table_cmd_req.op    = ClbTableCmdUpdateCfree;
      table_cmd_req.index = pending_index_q;
      table_cmd_req.pid   = pending_pid_q;
      table_cmd_req.cfree = write_parent_meta_q[24:16];
    end
  end

  // The CLB table is the only storage for cached capabilities. The command unit
  // drives management ports, while the LSU drives the independent access port.
  s3k_clb_table #(
    .NumLines(NumLines)
  ) i_table (
    .clk_i,
    .rst_ni,
    .cmd_i                   (table_cmd_req),
    .cmd_resp_o              (table_cmd_resp),
    .access_valid_i          (access_req_i.valid),
    .access_pid_i            (access_req_i.pid),
    .access_addr_i           (access_req_i.addr),
    .access_size_i           (access_req_i.size),
    .access_write_i          (access_req_i.write),
    .access_hit_o            (table_access_hit),
    .access_perm_ok_o        (table_access_perm_ok),
    .access_entry_o          (table_access_entry)
  );

  // Main command FSM. Commands that only touch the hardware CLB table complete
  // from StateIdle; commands that walk the in-memory capability table use the
  // read/write states below.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // Reset drops any in-flight command and clears one-cycle output pulses.
      state_q            <= StateIdle;
      mem_op_q           <= MemOpNone;
      pending_cmd_q      <= '0;
      pending_index_q    <= '0;
      pending_pid_q      <= '0;
      pending_addr_q     <= '0;
      read_meta_q        <= '0;
      read_child_meta_q  <= '0;
      write_meta_q       <= '0;
      write_range_q      <= '0;
      write_parent_meta_q <= '0;
      revoke_child_index_q <= '0;
      revoke_remaining_q <= '0;
      tag_valid_q        <= 1'b0;
      resp_q             <= '0;
      resp_valid_q       <= 1'b0;
      cfr_update_q       <= '0;
    end else begin
      // valid/we outputs are pulses; payload fields are left stable unless a
      // command updates them.
      tag_valid_q      <= 1'b0;
      resp_valid_q     <= 1'b0;
      cfr_update_q.we  <= 1'b0;

      unique case (state_q)
        StateIdle: begin
          // Decode one committed CLB command. Fast table operations complete
          // here; memory-backed user commands transition into the read sequence.
          mem_op_q <= MemOpNone;
          if (cmd_fire) begin
            pending_cmd_q   <= cmd_i;
            pending_index_q <= cmd_i.rs1_value[10:0];
            pending_pid_q   <= cmd_i.pid;

            unique case (cmd_i.op)
              ClbCmdMFill: begin
                // Only M-mode may install a line, and the selected line and
                // staged bounds must be valid.
                if (cmd_i.priv != PrivM ||
                    !(cmd_i.rs1_value < 64'(NumLines)) ||
                    cmd_i.setup_limit <= cmd_i.setup_base) begin
                  set_illegal_result();
                end else begin
                  set_ok_result('0, 1'b0);
                end
              end

              ClbCmdMFlush: begin
                // mclb.flush has no operands and is encoded with rd=x0, rs1=x0.
                if (cmd_i.priv != PrivM || cmd_i.rd != 5'b0 || cmd_i.rs1 != 5'b0) begin
                  set_illegal_result();
                end else begin
                  set_ok_result('0, 1'b0);
                end
              end

              ClbCmdMRead: begin
                // mclb.read copies a valid hardware line into the CFR CSRs.
                if (cmd_i.priv != PrivM ||
                    !(cmd_i.rs1_value < 64'(NumLines)) ||
                    !table_cmd_resp.hit) begin
                  set_ok_result(ErrorValue, 1'b1);
                end else begin
                  set_cfr(table_cmd_resp.entry.base, table_cmd_resp.entry.limit,
                          pack_meta(table_cmd_resp.entry.index, table_cmd_resp.entry.cfree,
                                    table_cmd_resp.entry.csize, table_cmd_resp.entry.perms));
                  set_ok_result('0, 1'b1);
                end
              end

              ClbCmdMInvalid: begin
                // mclb.invalid removes one hardware line and has no writeback.
                if (cmd_i.priv != PrivM || !(cmd_i.rs1_value < 64'(NumLines))) begin
                  set_illegal_result();
                end else begin
                  set_ok_result('0, 1'b0);
                end
              end

              ClbCmdUGet: begin
                // uclb.get first probes the hardware CLB table. On miss, it
                // walks the in-memory capability table.
                if (cmd_i.priv != PrivU) begin
                  set_illegal_result();
                end else if (!user_index_in_range(cmd_i.rs1_value)) begin
                  set_ok_result(ErrorValue, 1'b1);
                end else if (table_cmd_resp.hit) begin
                  set_cfr(table_cmd_resp.entry.base, table_cmd_resp.entry.limit,
                          pack_meta(table_cmd_resp.entry.index, table_cmd_resp.entry.cfree,
                                    table_cmd_resp.entry.csize, table_cmd_resp.entry.perms));
                  set_ok_result('0, 1'b1);
                end else if (cmd_i.ctable_base == '0) begin
                  set_ok_result(ErrorValue, 1'b1);
                end else begin
                  mem_op_q       <= MemOpGet;
                  pending_addr_q <= ctable_addr(cmd_i.ctable_base, cmd_i.rs1_value[10:0]);
                  state_q        <= StateReadMetaReq;
                end
              end

              ClbCmdURevoke: begin
                // uclb.revoke walks the child subtree in hardware. It returns
                // zero when the subtree is fully reclaimed, or a non-zero
                // remaining count when a younger timer interrupt is already
                // queued at the parent writeback safe point.
                if (cmd_i.priv != PrivU) begin
                  set_illegal_result();
                end else if (!user_index_in_range(cmd_i.rs1_value)) begin
                  set_ok_result(ErrorValue, 1'b1);
                end else if (cmd_i.ctable_base == '0) begin
                  set_ok_result(ErrorValue, 1'b1);
                end else begin
                  mem_op_q       <= MemOpRevoke;
                  pending_addr_q <= ctable_addr(cmd_i.ctable_base, cmd_i.rs1_value[10:0]);
                  state_q        <= StateReadMetaReq;
                end
              end

              ClbCmdUDelete: begin
                // uclb.delete reads the capability, checks ownership, clears
                // metadata, then writes metadata/range back.
                if (cmd_i.priv != PrivU) begin
                  set_illegal_result();
                end else if (!user_index_in_range(cmd_i.rs1_value)) begin
                  set_ok_result(ErrorValue, 1'b1);
                end else if (cmd_i.ctable_base == '0) begin
                  set_ok_result(ErrorValue, 1'b1);
                end else begin
                  mem_op_q       <= MemOpDelete;
                  pending_addr_q <= ctable_addr(cmd_i.ctable_base, cmd_i.rs1_value[10:0]);
                  state_q        <= StateReadMetaReq;
                end
              end

              default: set_illegal_result();
            endcase
          end
        end

        StateReadMetaReq: begin
          // Wait until D$ accepts the metadata read request.
          if (dcache_resp_i.data_gnt) begin
            tag_valid_q <= 1'b1;
            state_q     <= StateReadMetaWait;
          end
        end

        StateReadMetaWait: begin
          // Capture the metadata word, which contains owner/cfree/csize/perms.
          // uclb.revoke only needs metadata, while get/delete continue to read
          // the range word.
          if (dcache_resp_i.data_rvalid) begin
            read_meta_q <= dcache_resp_i.data_rdata;
            if (mem_op_q == MemOpRevoke) begin
              if (meta_owner(dcache_resp_i.data_rdata) != pending_pid_q) begin
                // Owner mismatch is a semantic failure returned in rd.
                set_ok_result(ErrorValue, 1'b1);
                state_q <= StateIdle;
              end else if (!meta_has_children(dcache_resp_i.data_rdata)) begin
                // Nothing left to revoke.
                set_ok_result('0, 1'b1);
                state_q <= StateIdle;
              end else if ((dcache_resp_i.data_rdata[31:27] != '0) ||
                           revoke_child_index_sum[11]) begin
                set_ok_result(ErrorValue, 1'b1);
                state_q <= StateIdle;
              end else begin
                revoke_child_index_q <= revoke_child_index_sum[10:0];
                pending_addr_q       <= ctable_addr(pending_cmd_q.ctable_base,
                                                    revoke_child_index_sum[10:0]);
                state_q              <= StateReadChildMetaReq;
              end
            end else begin
              pending_addr_q <= pending_addr_q + 64'd8;
              state_q        <= StateReadRangeReq;
            end
          end
        end

        StateReadRangeReq: begin
          // Wait until D$ accepts the range read request.
          if (dcache_resp_i.data_gnt) begin
            tag_valid_q <= 1'b1;
            state_q     <= StateReadRangeWait;
          end
        end

        StateReadRangeWait: begin
          // Capture the range word, check ownership, and either complete uclb.get or
          // prepare the delete writeback data.
          if (dcache_resp_i.data_rvalid) begin
            if (read_meta_q[15:0] != pending_pid_q) begin
              // Owner mismatch is a semantic failure returned in rd.
              set_ok_result(ErrorValue, 1'b1);
              state_q <= StateIdle;
            end else if (mem_op_q == MemOpGet) begin
              // Successful get publishes bounds and metadata to the CFR CSRs.
              set_cfr(cap_base_from_range(dcache_resp_i.data_rdata),
                      cap_limit_from_range(dcache_resp_i.data_rdata),
                      cap_meta_from_metadata(pending_index_q, read_meta_q));
              set_ok_result('0, 1'b1);
              state_q <= StateIdle;
            end else begin
              // Successful delete preserves the range word, clears
              // delete-related bits in metadata, and publishes the deleted
              // capability to CFR.
              write_meta_q       <= {read_meta_q[63:56], 8'b0, read_meta_q[47:16], 16'b0};
              write_range_q      <= dcache_resp_i.data_rdata;
              cfr_update_q.base  <= cap_base_from_range(dcache_resp_i.data_rdata);
              cfr_update_q.limit <= cap_limit_from_range(dcache_resp_i.data_rdata);
              cfr_update_q.meta  <= cap_meta_from_metadata(pending_index_q, read_meta_q);
              pending_addr_q <= ctable_addr(pending_cmd_q.ctable_base, pending_index_q);
              state_q        <= StateWriteMetaReq;
            end
          end
        end

        StateWriteMetaReq: begin
          // Write the cleared metadata word first.
          if (dcache_resp_i.data_gnt) begin
            pending_addr_q <= ctable_addr(pending_cmd_q.ctable_base, pending_index_q) + 64'd8;
            state_q        <= StateWriteRangeReq;
          end
        end

        StateWriteRangeReq: begin
          // Finish the two-word writeback and report success.
          if (dcache_resp_i.data_gnt) begin
            cfr_update_q.we <= 1'b1;
            set_ok_result('0, 1'b1);
            state_q <= StateIdle;
          end
        end

        StateReadChildMetaReq: begin
          // Wait until D$ accepts the child metadata read request.
          if (dcache_resp_i.data_gnt) begin
            tag_valid_q <= 1'b1;
            state_q     <= StateReadChildMetaWait;
          end
        end

        StateReadChildMetaWait: begin
          // Capture child metadata and prepare the two revoke writebacks. The
          // child owner is intentionally not checked against the current PID:
          // revocation is allowed to invalidate descendants owned by other
          // processes.
          if (dcache_resp_i.data_rvalid) begin
            read_child_meta_q  <= dcache_resp_i.data_rdata;
            write_meta_q       <= {dcache_resp_i.data_rdata[63:16], 16'b0};
            write_parent_meta_q <= {read_meta_q[63:32],
                                    read_meta_q[31:16] + dcache_resp_i.data_rdata[31:16],
                                    read_meta_q[15:0]};
            revoke_remaining_q <= remaining_after_revoke(read_meta_q, dcache_resp_i.data_rdata);
            pending_addr_q     <= ctable_addr(pending_cmd_q.ctable_base, revoke_child_index_q);
            state_q            <= StateWriteChildMetaReq;
          end
        end

        StateWriteChildMetaReq: begin
          // Clear the child owner first, then update the parent cfree.
          if (dcache_resp_i.data_gnt) begin
            write_meta_q   <= write_parent_meta_q;
            pending_addr_q <= ctable_addr(pending_cmd_q.ctable_base, pending_index_q);
            state_q        <= StateWriteParentMetaReq;
          end
        end

        StateWriteParentMetaReq: begin
          // Finish the current revoke round. If more descendants remain and no
          // younger timer interrupt is already queued at this commit-visible
          // safe point, continue with the next child capability in the subtree.
          if (dcache_resp_i.data_gnt) begin
            if ((revoke_remaining_q == 16'd0) || revoke_irq_behind_i) begin
              set_ok_result({48'b0, revoke_remaining_q}, 1'b1);
              state_q <= StateIdle;
            end else if ((write_parent_meta_q[31:27] != '0) ||
                         revoke_next_child_index_sum[11]) begin
              set_ok_result(ErrorValue, 1'b1);
              state_q <= StateIdle;
            end else begin
              read_meta_q        <= write_parent_meta_q;
              revoke_child_index_q <= revoke_next_child_index_sum[10:0];
              pending_addr_q     <= ctable_addr(pending_cmd_q.ctable_base,
                                                revoke_next_child_index_sum[10:0]);
              state_q            <= StateReadChildMetaReq;
            end
          end
        end

        default: state_q <= StateIdle;
      endcase
    end
  end

endmodule
