package cva6_irq_arbiter_pkg;
  import ariane_pkg::*;

  function automatic riscv::xlen_t pending_interrupt_cause(
    input config_pkg::cva6_cfg_t CVA6Cfg,
    input logic [1:0] irq_i,
    input irq_ctrl_t irq_ctrl_i,
    input logic clic_mode_i,
    input logic clic_irq_req_i,
    input riscv::xlen_t clic_irq_cause_i
  );
    pending_interrupt_cause = '0;

    if (CVA6Cfg.RVSCLIC && clic_mode_i) begin
      if (clic_irq_req_i) begin
        pending_interrupt_cause = clic_irq_cause_i;
      end
    end else begin
      if (CVA6Cfg.RVH) begin
        if (irq_ctrl_i.mie[riscv::IRQ_VS_TIMER] && irq_ctrl_i.mip[riscv::IRQ_VS_TIMER]) begin
          pending_interrupt_cause = riscv::VS_TIMER_INTERRUPT;
        end
        if (irq_ctrl_i.mie[riscv::IRQ_VS_SOFT] && irq_ctrl_i.mip[riscv::IRQ_VS_SOFT]) begin
          pending_interrupt_cause = riscv::VS_SW_INTERRUPT;
        end
        if (irq_ctrl_i.mie[riscv::IRQ_VS_EXT] && irq_ctrl_i.mip[riscv::IRQ_VS_EXT]) begin
          pending_interrupt_cause = riscv::VS_EXT_INTERRUPT;
        end
        if (irq_ctrl_i.mie[riscv::IRQ_HS_EXT] && irq_ctrl_i.mip[riscv::IRQ_HS_EXT]) begin
          pending_interrupt_cause = riscv::HS_EXT_INTERRUPT;
        end
      end

      if (irq_ctrl_i.mie[riscv::IRQ_S_TIMER] && irq_ctrl_i.mip[riscv::IRQ_S_TIMER]) begin
        pending_interrupt_cause = riscv::S_TIMER_INTERRUPT;
      end
      if (irq_ctrl_i.mie[riscv::IRQ_S_SOFT] && irq_ctrl_i.mip[riscv::IRQ_S_SOFT]) begin
        pending_interrupt_cause = riscv::S_SW_INTERRUPT;
      end
      if (irq_ctrl_i.mie[riscv::IRQ_S_EXT] &&
          (irq_ctrl_i.mip[riscv::IRQ_S_EXT] | irq_i[ariane_pkg::SupervisorIrq])) begin
        pending_interrupt_cause = riscv::S_EXT_INTERRUPT;
      end
      if (irq_ctrl_i.mip[riscv::IRQ_M_TIMER] && irq_ctrl_i.mie[riscv::IRQ_M_TIMER]) begin
        pending_interrupt_cause = riscv::M_TIMER_INTERRUPT;
      end
      if (irq_ctrl_i.mip[riscv::IRQ_M_SOFT] && irq_ctrl_i.mie[riscv::IRQ_M_SOFT]) begin
        pending_interrupt_cause = riscv::M_SW_INTERRUPT;
      end
      if (irq_ctrl_i.mip[riscv::IRQ_M_EXT] && irq_ctrl_i.mie[riscv::IRQ_M_EXT]) begin
        pending_interrupt_cause = riscv::M_EXT_INTERRUPT;
      end
    end
  endfunction

  function automatic logic interrupt_will_trap(
    input config_pkg::cva6_cfg_t CVA6Cfg,
    input riscv::xlen_t interrupt_cause,
    input irq_ctrl_t irq_ctrl_i,
    input logic clic_mode_i,
    input riscv::priv_lvl_t priv_lvl_i,
    input logic v_i
  );
    interrupt_will_trap = 1'b0;

    if (interrupt_cause[riscv::XLEN-1] && irq_ctrl_i.global_enable) begin
      if (irq_ctrl_i.mideleg[interrupt_cause[$clog2(riscv::XLEN)-1:0]] && !clic_mode_i) begin
        if (CVA6Cfg.RVH) begin
          if (v_i && irq_ctrl_i.hideleg[interrupt_cause[$clog2(riscv::XLEN)-1:0]]) begin
            interrupt_will_trap = (irq_ctrl_i.sie && priv_lvl_i == riscv::PRIV_LVL_S) ||
                                  (priv_lvl_i == riscv::PRIV_LVL_U);
          end else if (v_i && !irq_ctrl_i.hideleg[interrupt_cause[$clog2(riscv::XLEN)-1:0]]) begin
            interrupt_will_trap = 1'b1;
          end else if (!v_i &&
                       (((irq_ctrl_i.sie && priv_lvl_i == riscv::PRIV_LVL_S) ||
                         (priv_lvl_i == riscv::PRIV_LVL_U))) &&
                       !irq_ctrl_i.hideleg[interrupt_cause[$clog2(riscv::XLEN)-1:0]]) begin
            interrupt_will_trap = 1'b1;
          end
        end else begin
          interrupt_will_trap = (CVA6Cfg.RVS && irq_ctrl_i.sie &&
                                 priv_lvl_i == riscv::PRIV_LVL_S) ||
                                (CVA6Cfg.RVU && priv_lvl_i == riscv::PRIV_LVL_U);
        end
      end else begin
        interrupt_will_trap = 1'b1;
      end
    end
  endfunction
endpackage
