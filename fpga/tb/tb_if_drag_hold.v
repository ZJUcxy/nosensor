`timescale 1ns / 1ps
//==============================================================================
// tb_if_drag_hold.v —— 验证"到达目标转速后保持目标转速并持续输出电角度"
//==============================================================================
// 场景：slope=25000000（一个载波周期升到 1000 r/min），enable 后连续跑 2000 个
// 载波周期。逐拍用精确镜像（frac 递推 + theta 累加）比对：
//   - spd 恒等于 1000（到达后保持，无爬行/回退）
//   - theta 每拍前进 21 或 22 LSB（持续输出，不因到达目标而停更）
//   - frac 递推与 theta 回绕全部精确匹配（Python 预计算的期望值表）
// 期望（Python 按 RTL 公式预计算）：
//   k=1:   theta=421  frac=79250      k=100: theta=2584  frac=50000
//   k=500: theta=3130 frac=62500      k=777:  theta=989   frac=77250
//   k=2000:theta=3130 frac=62500      （k = 使能后的 calc_en 计数）
//==============================================================================
module tb_if_drag_hold;

    reg clk = 0;
    always #1.953125 clk = ~clk;

    reg               rst_n = 0;
    reg               enable = 0;
    reg [31:0]        theta_start = 0;
    reg [31:0]        slope = 0;
    reg signed [31:0] spd_tgt = 0;
    reg signed [31:0] i_ref = 0;
    wire [31:0]       theta_o;
    wire signed [31:0] i_out;
    wire              calc_en;

    if_drag_fsm dut (
        .clk_256m_i(clk), .rst_n_i(rst_n), .enable_i(enable),
        .theta_start_i(theta_start), .slope_i(slope),
        .spd_tgt_i(spd_tgt), .i_ref_i(i_ref),
        .theta_o(theta_o), .i_ref_o(i_out), .calc_en_o(calc_en)
    );

    integer errs = 0;

    // ---- 精确镜像：frac 递推 + theta 累加（TB 内用除法实现，仅仿真） ----
    reg [31:0] m_frac  = 32'd0;
    reg [31:0] m_theta = 32'd0;
    reg [31:0] m_tick  = 32'd0;
    reg        m_go    = 1'b0;

    always @(posedge calc_en) begin
        #1;                       // 等输出稳定
        if (enable) begin : mirror
            reg [63:0] t;
            reg [31:0] q;
            if (!m_go) begin      // 首次：从启动角起算
                m_go    = 1'b1;
                m_theta = theta_start;
                m_frac  = 32'd0;
                m_tick  = 32'd0;
            end
            t = {32'd0, m_frac} + 64'd2048000;
            q = t / 32'd93750;
            m_frac  = t % 32'd93750;
            m_theta = (m_theta + q) % 32'd8192;
            m_tick  = m_tick + 32'd1;

            if (dut.spd !== 32'sd1000) begin
                errs = errs + 1;
                $display("FAIL t=%0t spd 未保持: got %0d", $time, dut.spd);
            end
            if (theta_o !== m_theta) begin
                errs = errs + 1;
                $display("FAIL t=%0t tick%0d theta=%0d exp=%0d", $time, m_tick, theta_o, m_theta);
            end
            if (dut.frac !== m_frac) begin
                errs = errs + 1;
                $display("FAIL t=%0t tick%0d frac=%0d exp=%0d", $time, m_tick, dut.frac, m_frac);
            end
            if (theta_o > 32'd8191) begin
                errs = errs + 1;
                $display("FAIL t=%0t theta 越界 %0d", $time, theta_o);
            end
            if (!(q == 32'd21 || q == 32'd22)) begin
                errs = errs + 1;
                $display("FAIL t=%0t 步距异常 %0d", $time, q);
            end

            // 绝对检查点（Python 预计算）
            case (m_tick)
                32'd1:    begin if (theta_o !== 32'd421)  begin errs = errs+1; $display("FAIL k=1 theta=%0d exp=421", theta_o); end end
                32'd100:  begin if (theta_o !== 32'd2584) begin errs = errs+1; $display("FAIL k=100 theta=%0d exp=2584", theta_o); end end
                32'd500:  begin if (theta_o !== 32'd3130) begin errs = errs+1; $display("FAIL k=500 theta=%0d exp=3130", theta_o); end end
                32'd777:  begin if (theta_o !== 32'd989)  begin errs = errs+1; $display("FAIL k=777 theta=%0d exp=989", theta_o); end end
                32'd2000: begin
                    if (theta_o !== 32'd3130) begin errs = errs+1; $display("FAIL k=2000 theta=%0d exp=3130", theta_o); end
                    if (errs == 0) $display("PASS tb_if_drag_hold: 2000 拍恒速保持、角度持续输出、spd 恒 1000");
                    else           $display("FAIL tb_if_drag_hold: %0d errors", errs);
                    $finish;
                end
            endcase
        end
    end

    initial begin
        theta_start = 32'd400;
        slope       = 32'd25000000;   // 一拍到 1000 r/min
        spd_tgt     = 32'sd1000;
        i_ref       = 32'sd500;
        enable      = 1'b0;
        repeat (4) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;

        // 等第一个载波脉冲（空转期），随后紧跟着使能，保证下一次脉冲即为第 1 拍
        @(posedge calc_en);
        #1;
        enable = 1'b1;
        // 后续全部由 mirror 监控完成（2000 拍后自动 PASS/FINISH）
        wait (m_tick == 32'd2000);
        $display("FAIL tb_if_drag_hold: 未在 2000 拍内结束");
        $finish;
    end

endmodule
