`timescale 1ns / 1ps
// 验证配置：spd_tgt=1000 r/min、slope=100 (r/min)/s
// 期望（Python 预计算，spd_k = floor(k*100/25000)，theta/frac 精确递推）：
//   k=250:  spd=1  theta=400 frac=2048
//   k=500:  spd=2  theta=405 frac=47346
//   k=1000: spd=4  theta=432 frac=80192
module tb_if_drag_slope100;

    reg clk = 0;
    always #1.953125 clk = ~clk;

    reg               rst_n = 0;
    reg               enable = 0;
    reg [31:0]        theta_start = 32'd400;
    reg [31:0]        slope = 32'd100;          // 100 (r/min)/s
    reg signed [31:0] spd_tgt = 32'sd1000;      // 1000 r/min
    reg signed [31:0] i_ref = 32'sd500;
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

    reg [31:0] m_frac = 32'd0;
    reg [31:0] m_theta = 32'd0;
    reg [31:0] m_tick = 32'd0;
    reg        m_go   = 1'b0;

    always @(posedge calc_en) begin
        #1;
        if (enable) begin : mirror
            reg [31:0] q, m_spd;
            m_spd = (m_tick + 32'd1) * 32'd100 / 32'd25000;   // floor(k*100/25000)
            if (!m_go) begin
                m_go = 1'b1; m_theta = theta_start; m_frac = 32'd0; m_tick = 32'd0;
            end
            m_tick = m_tick + 32'd1;
            m_frac = m_frac + m_spd * 32'd2048;
            q = m_frac / 32'd93750;
            m_frac = m_frac % 32'd93750;
            m_theta = (m_theta + q) % 32'd8192;

            if (dut.spd !== $signed(m_spd)) begin
                errs = errs + 1;
                $display("FAIL t=%0t tick%0d spd=%0d exp=%0d", $time, m_tick, dut.spd, m_spd);
            end
            if (theta_o !== m_theta) begin
                errs = errs + 1;
                $display("FAIL t=%0t tick%0d theta=%0d exp=%0d", $time, m_tick, theta_o, m_theta);
            end
            case (m_tick)
                32'd250:  begin if (dut.spd !== 32'sd1)  begin errs=errs+1; $display("FAIL k250 spd"); end
                               if (theta_o !== 32'd400) begin errs=errs+1; $display("FAIL k250 theta=%0d exp=400", theta_o); end end
                32'd500:  begin if (dut.spd !== 32'sd2)  begin errs=errs+1; $display("FAIL k500 spd"); end
                               if (theta_o !== 32'd405) begin errs=errs+1; $display("FAIL k500 theta=%0d exp=405", theta_o); end end
                32'd1000: begin
                    if (dut.spd !== 32'sd4)  begin errs=errs+1; $display("FAIL k1000 spd=%0d", dut.spd); end
                    if (theta_o !== 32'd432) begin errs=errs+1; $display("FAIL k1000 theta=%0d exp=432", theta_o); end
                    if (errs == 0) $display("PASS tb_if_drag_slope100: slope=100 每 250 拍 +1rpm，1000 拍 spd=4");
                    else           $display("FAIL tb_if_drag_slope100: %0d errors", errs);
                    $finish;
                end
            endcase
        end
    end

    initial begin
        repeat (4) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;
        @(posedge calc_en);
        #1;
        enable = 1'b1;
    end

endmodule
