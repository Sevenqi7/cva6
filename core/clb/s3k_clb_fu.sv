module s3k_clb_fu
    import ariane_pkg::*;
    import s3k_clb_pkg::*;
#(
    parameter int unsigned AsidWidth = 16
) (
    // Subsystem Clock - SUBSYSTEM
    input logic clk_i,
    // Asynchronous reset active low - SUBSYSTEM
    input logic rst_ni,
    // Flush in-flight, not-yet-committed CLB instructions - CONTROLLER
    input logic flush_i,

    // FU data needed to execute instruction - ISSUE_STAGE
    input  fu_data_t                             fu_data_i,
    // Current privilege mode - CSR_REGFILE
    input  riscv::priv_lvl_t                     priv_lvl_i,
    // CLB instruction is valid - ISSUE_STAGE
    input  logic                                 clb_valid_i,
    // CLB FU is ready for a new instruction - ISSUE_STAGE
    output logic                                 clb_ready_o,
    // CLB transaction ID - ISSUE_STAGE
    output logic             [TRANS_ID_BITS-1:0] clb_trans_id_o,
    // CLB FU result - ISSUE_STAGE
    output riscv::xlen_t                         clb_result_o,
    // CLB FU result valid - ISSUE_STAGE
    output logic                                 clb_valid_o,
    // CLB FU exception - ISSUE_STAGE
    output exception_t                           clb_exception_o,
    // CLB FU write enable - ISSUE_STAGE
    output logic                                 clb_we_o,

    // Instruction currently acknowledged by commit - COMMIT_STAGE
    input scoreboard_entry_t commit_instr_i,
    // No older stores are pending, so CLB side effects may be launched - LSU
    input logic              no_st_pending_i,

    // Base address of the in-memory S3K capability table - CSR_REGFILE
    input logic [riscv::XLEN-1:0] ctable_base_i,
    // Staged base bound for mclb.fill - CSR_REGFILE
    input logic [riscv::XLEN-1:0] setup_base_i,
    // Staged limit bound for mclb.fill - CSR_REGFILE
    input logic [riscv::XLEN-1:0] setup_limit_i,
    // Staged packed metadata for mclb.fill - CSR_REGFILE
    input logic [           31:0] setup_meta_i,
    // Current address-space/process identifier - CSR_REGFILE
    input logic [  AsidWidth-1:0] asid_i,

    // Decoded CLB command - CLB_UNIT
    output clb_cmd_req_t  cmd_o,
    // Decoded CLB command is valid - CLB_UNIT
    output logic          cmd_valid_o,
    // CLB command unit can accept the command - CLB_UNIT
    input  logic          cmd_ready_i,
    // CLB command response - CLB_UNIT
    input  clb_cmd_resp_t cmd_resp_i,
    // CLB command response is valid - CLB_UNIT
    input  logic          cmd_resp_valid_i
);

    localparam int unsigned MaxDebugPrints = 512;

    // CLB commands can have side effects, so they are first accepted from issue,
    // then launched only after the same scoreboard entry reaches commit.
    typedef enum logic [1:0] {
        StateIdle,        // Ready to accept a newly issued CLB instruction.
        StateWaitCommit,  // Instruction is buffered; wait for commit acknowledgement.
        StateWaitResp     // Command has launched; wait for CLB unit response.
    } state_e;

    state_e state_q;

    // Instruction identity and decoded command payload captured at issue time.
    logic [TRANS_ID_BITS-1:0] pending_id_q;
    clb_cmd_req_t pending_cmd_q;

    // Issue-side handshake signals.
    logic live_issue_valid;
    logic live_issue_fire;
    logic live_instr_accepted;
    fu_op live_issue_op;
    // Commit-side gate that prevents speculative CLB side effects.
    logic commit_matches_pending;
    logic commit_ready;
    logic cmd_fire;
    // Hardware CLB owner tags are 16-bit S3K process identifiers.
    logic [15:0] current_pid;
    logic debug_clb;
    int unsigned debug_clb_prints;

    initial begin
        debug_clb = $test$plusargs("debug_clb");
    end

    assign live_issue_valid    = clb_valid_i;
    assign live_issue_op       = fu_data_i.operation;
    assign live_instr_accepted = is_clb_op(live_issue_op);
    assign live_issue_fire     = live_issue_valid && clb_ready_o;

    // Convert the configured ASID width into the 16-bit S3K process ID used in
    // cached capability entries and in-memory owner fields.
    if (AsidWidth >= 16) begin : gen_full_pid
        assign current_pid = asid_i[15:0];
    end else begin : gen_narrow_pid
        assign current_pid = {{(16 - AsidWidth) {1'b0}}, asid_i};
    end

    // The command is launched only when the buffered instruction is the one being
    // committed and older stores are drained. This keeps mclb/uclb side effects
    // aligned with CVA6 commit semantics.
    assign commit_matches_pending = (commit_instr_i.trans_id == pending_id_q) &&
                                  (commit_instr_i.fu == CLB) &&
                                  is_clb_op(
        commit_instr_i.op
    );
    assign commit_ready = commit_matches_pending && no_st_pending_i;
    assign cmd_valid_o = (state_q == StateWaitCommit) && commit_ready && !flush_i;
    assign cmd_fire = cmd_valid_o && cmd_ready_i;

    always_comb begin
        cmd_o             = pending_cmd_q;
        cmd_o.pid         = current_pid;
        cmd_o.ctable_base = widen_xlen(ctable_base_i);
        cmd_o.setup_base  = widen_xlen(setup_base_i);
        cmd_o.setup_limit = widen_xlen(setup_limit_i);
        cmd_o.setup_meta  = setup_meta_i;
    end

    assign clb_ready_o = (state_q == StateIdle);
    assign clb_trans_id_o = pending_id_q;
    assign clb_result_o = xlen_value(cmd_resp_i.result);
    assign clb_valid_o = (state_q == StateWaitResp) && cmd_resp_valid_i;
    // CLB command exceptions currently carry only a cause code. LSU-generated CLB
    // memory-access faults fill tval/tinst/gva in the LSU path instead.
    assign clb_exception_o = '{
            cause: {{riscv::XLEN - 6{1'b0}}, cmd_resp_i.exccode},
            tval: '0,
            tval2: '0,
            tinst: '0,
            gva: 1'b0,
            valid: cmd_resp_i.exc
        };
    assign clb_we_o = cmd_resp_i.we;

    // CLB unit commands use 64-bit values even when the core is configured with a
    // narrower XLEN.
    function automatic logic [63:0] widen_xlen(input logic [riscv::XLEN-1:0] value);
        widen_xlen = {{(64 - riscv::XLEN) {1'b0}}, value};
    endfunction

    // Convert the 64-bit CLB unit response back to the architectural XLEN.
    function automatic logic [riscv::XLEN-1:0] xlen_value(input logic [63:0] value);
        xlen_value = value[riscv::XLEN-1:0];
    endfunction

    // Check whether an issued operation belongs to the dedicated CLB FU.
    function automatic logic is_clb_op(input fu_op op);
        unique case (op)
            CLB_M_FILL, CLB_M_FLUSH, CLB_M_READ, CLB_M_INVALID,
            CLB_U_REVOKE, CLB_U_GET, CLB_U_DELETE:
            is_clb_op = 1'b1;
            default: is_clb_op = 1'b0;
        endcase
    endfunction

    // Translate CVA6's scoreboard FU operation encoding into the smaller command
    // enum consumed by s3k_clb_unit. The default is unreachable after is_clb_op.
    function automatic clb_cmd_op_e clb_cmd_from_fu_op(input fu_op op);
        unique case (op)
            CLB_M_FILL:    clb_cmd_from_fu_op = ClbCmdMFill;
            CLB_M_FLUSH:   clb_cmd_from_fu_op = ClbCmdMFlush;
            CLB_M_READ:    clb_cmd_from_fu_op = ClbCmdMRead;
            CLB_M_INVALID: clb_cmd_from_fu_op = ClbCmdMInvalid;
            CLB_U_REVOKE:  clb_cmd_from_fu_op = ClbCmdURevoke;
            CLB_U_GET:     clb_cmd_from_fu_op = ClbCmdUGet;
            CLB_U_DELETE:  clb_cmd_from_fu_op = ClbCmdUDelete;
            default:       clb_cmd_from_fu_op = ClbCmdMRead;
        endcase
    endfunction

    // Buffer issued CLB instructions until commit, then wait for the command unit
    // response that is forwarded to the scoreboard writeback path.
    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            // Reset drops any in-flight CLB command.
            state_q          <= StateIdle;
            pending_id_q     <= '0;
            pending_cmd_q    <= '0;
            debug_clb_prints <= '0;
        end else begin
            // A flush before command launch kills the speculative instruction. Once a
            // command has fired, the FU waits for its response so writeback remains
            // synchronized with the command unit.
            if (flush_i && (state_q != StateWaitResp)) begin
                state_q       <= StateIdle;
                pending_id_q  <= '0;
                pending_cmd_q <= '0;
            end else begin
                unique case (state_q)
                    StateIdle: begin
                        // Accept one CLB instruction from issue and record the fields that are
                        // tied to the decoded instruction.
                        if (live_issue_fire && live_instr_accepted) begin
                            pending_id_q            <= fu_data_i.trans_id;
                            pending_cmd_q           <= '0;
                            pending_cmd_q.op        <= clb_cmd_from_fu_op(live_issue_op);
                            pending_cmd_q.rd        <= fu_data_i.imm[4:0];
                            pending_cmd_q.rs1       <= fu_data_i.imm[9:5];
                            pending_cmd_q.rs1_value <= widen_xlen(fu_data_i.operand_a);
                            pending_cmd_q.priv      <= priv_lvl_i;
                            state_q                 <= StateWaitCommit;

                            if (debug_clb && (debug_clb_prints < MaxDebugPrints)) begin
                                $display(
                                    "[s3k-clb] issue id=%0d op=%0d mode=%0d rd=%0d rs1val=0x%016h",
                                    fu_data_i.trans_id, live_issue_op, priv_lvl_i,
                                    fu_data_i.imm[4:0], widen_xlen(fu_data_i.operand_a));
                                debug_clb_prints <= debug_clb_prints + 1;
                            end
                        end
                    end

                    StateWaitCommit: begin
                        // Fire the command only when commit acknowledges the same scoreboard
                        // entry and the CLB unit is ready.
                        if (cmd_fire) begin
                            state_q <= StateWaitResp;
                        end
                    end

                    StateWaitResp: begin
                        // The response is exposed combinationally on the FU result interface
                        // for this cycle; then the FU becomes ready for the next instruction.
                        if (cmd_resp_valid_i) begin
                            if (debug_clb && (debug_clb_prints < MaxDebugPrints)) begin
                                $display(
                                    "[s3k-clb] result id=%0d data=0x%016h we=%0d exc=%0d exccode=%0d",
                                    pending_id_q, cmd_resp_i.result, cmd_resp_i.we, cmd_resp_i.exc,
                                    cmd_resp_i.exccode);
                                debug_clb_prints <= debug_clb_prints + 1;
                            end
                            state_q <= StateIdle;
                        end
                    end

                    default: state_q <= StateIdle;
                endcase
            end
        end
    end

endmodule
