# S3K CLB / CVA6 Conflict Memo

This note records the known ISA, CSR, exception, and integration conflicts between
the current S3K CLB RTL and upstream CVA6. Keep it close to the CLB RTL so future
encoding changes do not silently break the software stack.

Last updated: 2026-05-03

## Current CLB Instruction Encoding

All current CLB instructions use `OpcodeCustom0` / `7'b0001011` / `0x0b`,
`funct7 = 0`, and `rs2 = x0`. The operation is selected by `funct3`.

| Instruction | Encoding | `funct3` | Privilege | RTL status |
| --- | --- | --- | --- | --- |
| `mclb_fill` | `0x0005000b` | `000` | M | implemented |
| `mclb_flush` | `0x0000100b` | `001` | M | implemented |
| `mclb_read` | `0x0005258b` | `010` | M | implemented |
| `mclb_invalid` | `0x0005300b` | `011` | M | implemented |
| `uclb_revoke` | `0x0005458b` | `100` | U | software encoding exists, RTL not implemented |
| `uclb_get` | `0x0005558b` | `101` | U | implemented |
| `uclb_delete` | `0x0005658b` | `110` | U | implemented |

The RTL source of truth is `core/clb/s3k_clb_pkg.sv`. Software-side encodings are
currently in `s3k-clb/kern/include/csr.h` and `s3k-clb/lib/include/s3k/clb.h`.

Important debug lesson: stale app ELFs can look like RTL decode bugs. An old
`uclb_get_test` build used `0x0005358b` (`funct3 = 011`), which the RTL correctly
interpreted as `mclb_invalid`. Rebuild the S3K app/kernel after changing any CLB
encoding.

## Conflict: CLB Miss Cause 24 vs CVA6 Debug Request

CVA6 defines:

| Name | Value | File |
| --- | --- | --- |
| `riscv::DEBUG_REQUEST` | `24` | `core/include/riscv_pkg.sv` |

The current S3K CLB miss exception also uses cause `24`:

| Name | Value | File |
| --- | --- | --- |
| `s3k_clb_pkg::ClbMissCause` | `6'd24` | `core/clb/s3k_clb_pkg.sv` |

This is an architectural collision inside CVA6. Upstream `csr_regfile.sv` treats
an exception with cause `riscv::DEBUG_REQUEST` as a debug-mode entry. Before the
workaround, a normal CLB miss jumped into the debug ROM path around `0x800/0x808`
instead of trapping to the S3K kernel.

Current workaround in `core/csr_regfile.sv`:

```systemverilog
assign ex_is_debug_request = CVA6Cfg.DebugEn &&
                             ex_i.valid &&
                             (ex_i.cause == riscv::DEBUG_REQUEST) &&
                             (!S3KClbEn || debug_req_i);
```

With `S3KClbEn = 1`, cause `24` is considered a debug request only when the
external `debug_req_i` line is also asserted. Otherwise it remains a normal
exception and is delivered to the kernel.

Residual risk:

| Risk | Note |
| --- | --- |
| Debug semantics are now gated by `debug_req_i` in S3K CLB configs. | If a future CVA6 debug path raises `DEBUG_REQUEST` without `debug_req_i`, this workaround may mask it. |
| Cause `24` remains overloaded. | Long term, either move CLB miss to a non-conflicting custom cause or carry an explicit "this is debug" tag in the exception path. |
| Kernel/gem5/spec must match. | Changing the CLB miss cause requires updating S3K kernel exception handling and any gem5 CLB model. |

## Conflict: `OpcodeCustom0` vs CVA6 `FENCE_T`

Upstream CVA6 already uses `OpcodeCustom0` for its temporal fence instruction
(`FENCE_T`). S3K software also emits `.word 0x0000000b` as a temporal fence, for
example in the IPC benchmark, so that exact instruction must keep working as
CVA6 `FENCE_T`.

Current decoder split in `core/decoder.sv`:

| Pattern | Routed as |
| --- | --- |
| `0x0000000b` | existing CVA6 `FENCE_T` |
| `OpcodeCustom0`, `funct7 = 0`, `rs2 = 0`, and exact CLB `funct3` whitelist while `S3KClbEn = 1` | native `CLB` FU |
| other `OpcodeCustom0` patterns | existing CVA6 `FENCE_T` fallback |

This keeps S3K's temporal fence alive while allowing CLB instructions to enter
the scoreboard as an in-core CLB functional unit.

Residual risk:

| Risk | Note |
| --- | --- |
| Decoder and CLB command tables can drift. | `core/decoder.sv` maps CLB `funct3` values to `ariane_pkg::CLB_*`; keep that table aligned with `core/clb/s3k_clb_pkg.sv`, `core/clb/s3k_clb_fu.sv`, and `core/clb/s3k_clb_unit.sv`. |
| Future `OpcodeCustom0` users can be captured accidentally. | Keep `is_clb_custom_instr` as the exact CLB funct whitelist before adding more custom instructions. |
| `FENCE_T` and CLB share opcode space by design. | Always keep `0x0000000b` excluded from CLB decoding unless S3K stops using CVA6 temporal fence. |

## Integration: Native CLB FU

The CLB FU is now integrated as a native in-core functional unit. The decoder
emits `fu = CLB`, `issue_read_operands` has a dedicated CLB valid/ready path,
and `core/ex_stage.sv` instantiates `core/clb/s3k_clb_fu.sv` as the thin
EX/writeback front-end. `core/clb/s3k_clb_unit.sv` owns the CLB table,
memory-walk D$ port, LSU access-check port, and CFR update path.

| Signal path | Current S3K CLB behavior |
| --- | --- |
| CLB issue | `clb_valid` / `clb_ready` between issue and EX |
| CLB writeback | dedicated fifth writeback slot when `S3KClbEn = 1` |
| CV-X-IF | left as the upstream external interface; S3K Verilator config keeps `CvxifEn = 0` |

For the current single-core S3K target, CLB owns the extra writeback slot.
`core/cva6.sv` rejects `S3KClbEn` combined with CV-X-IF or RVV until a wider
writeback bundle and arbitration policy are added.

The CLB is not exposed as a SoC AXI master or memory-mapped peripheral. Its
table lives inside `core/cva6.sv`, and CLB memory traffic enters the existing
cache subsystem through dcache port 0. The Verilator SoC therefore has one
visible core requester: the CVA6 cache subsystem.

## Conflict: CLB CSRs vs CVA6 Custom CSRs

S3K CLB uses the same CSR addresses that upstream CVA6 already uses for
non-standard cache, accelerator, and temporal-fence controls:

| CSR | S3K CLB meaning | Upstream CVA6 meaning |
| --- | --- | --- |
| `0x7c0` | `mclb_ctl` | `CSR_ICACHE` |
| `0x7c1` | `mctable_base` | `CSR_DCACHE` |
| `0x7c2` | `mclb_setup_base` | `CSR_ACC_CONS` |
| `0x7c3` | `mclb_setup_limit` | `CSR_FENCE_T_PAD` |
| `0x7c4` | `mclb_setup_meta` | `CSR_FENCE_T_CEIL` |

Current handling in `core/csr_regfile.sv` is conditional:

| `S3KClbEn` | Behavior |
| --- | --- |
| `0` | preserve upstream CVA6 CSR behavior |
| `1` | reinterpret `0x7c0`-`0x7c4` as S3K CLB CSRs |

This keeps non-S3K CVA6 configs mostly unaffected, but in S3K CLB configs the
original CVA6 controls at these addresses are unavailable. In particular,
`FENCE_T` still decodes and commits as an instruction, but writes to the old
`CSR_FENCE_T_PAD` / `CSR_FENCE_T_CEIL` addresses no longer tune its timing.

The user-readable CLB CFR CSRs do not currently collide with CVA6 definitions:

| CSR | S3K CLB meaning |
| --- | --- |
| `0xcc0` | `uclb_cfr_base` |
| `0xcc1` | `uclb_cfr_limit` |
| `0xcc2` | `uclb_cfr_meta` |

They are read by user code. Writes are allowed only outside U-mode in the current
RTL, plus the CLB FU can update them through the internal `s3k_cfr_we_i` path.

## Integration Constraint: CLB dcache Port vs PTW

This is not an instruction encoding conflict, but it is a hard integration
constraint in the current design.

The CLB FU reuses dcache port 0, which upstream CVA6 uses for the page-table
walker. Therefore `core/cva6.sv` currently rejects configurations where both
S3K CLB and the MMU are present:

```systemverilog
if (S3KClbEn && MMU_PRESENT) begin
  $fatal(1, "S3K CLB currently reuses the PTW dcache port and requires MMU_PRESENT == 0");
end
```

This matches the current S3K bare-metal/no-VA assumption. If S3K later enables
virtual memory, CLB memory walks must be redesigned to arbitrate with PTW or use
a different dcache/memory access path.

## Checklist Before Changing CLB ISA

Before changing CLB instruction encodings, update and verify all of these:

| Area | Files / action |
| --- | --- |
| RTL opcode/funct table | `core/clb/s3k_clb_pkg.sv` |
| CLB FU behavior | `core/clb/s3k_clb_fu.sv`, `core/clb/s3k_clb_unit.sv` |
| CVA6 decode predicate | `core/decoder.sv` |
| S3K kernel inline asm | `s3k-clb/kern/include/csr.h` |
| S3K user inline asm | `s3k-clb/lib/include/s3k/clb.h` |
| Existing app/kernel ELFs | rebuild; do not trust stale builddirs |
| Exception cause | keep `core/clb/s3k_clb_pkg.sv`, S3K kernel trap handling, and any simulator model in sync |

For `uclb_revoke`, specifically:

| Required step | Reason |
| --- | --- |
| Add `FunctUclbRevoke = 3'b100` to the RTL package. | Software already reserves this encoding. |
| Add it to `is_clb_funct`. | Otherwise the FU rejects it. |
| Decide writeback behavior. | Software currently expects an integer status in `a1`. |
| Keep the actual memory write side effect commit-gated. | Revoke can modify memory and must not execute speculatively. |
| Align decoder and FU predicates. | Avoid the current broad-decode / narrow-accept mismatch. |
