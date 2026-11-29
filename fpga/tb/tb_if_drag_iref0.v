`timescale 1ns / 1ps
// 验证：i_ref 不给定（=0）时，theta 是否仍按 I/f 输出
// 期望：theta 照常 421/443（与 i_ref=500 时完全一致），i_out=0
module tb_if_drag_iref0;

    reg clk = 0;
    always #1.953125 clk = ~clk;

    reg               rst_n = 0;
    reg               enable = 0;
    reg [31:0]        theta_start = 32'd400;
    reg [31:0]        slope = 32'd25000000;   // 一拍到 1000 rpm
    reg signed [31:0] spd_tgt = 32'sd1000;
    reg signed [31:0] i_ref = 32'sd0;         // 不给定电流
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
    integer tick = 0;

    always @(posedge calc_en) begin
        #1;
        if (enable) begin
            tick = tick + 1;
            if (tick == 1) begin
                if (theta_o !== 32'd421) begin errs=errs+1; $display("FAIL tick1 theta=%0d exp=421", theta_o); end
                if (i_out !== 32'sd0)   begin errs=errs+1; $display("FAIL tick1 i_out=%0d exp=0", i_out); end
                if (dut.spd !== 32'sd1000) begin errs=errs+1; $display("FAIL tick1 spd=%0d exp=1000", dut.spd); end
            end
            if (tick == 2) begin
                if (theta_o !== 32'd443) begin errs=errs+1; $display("FAIL tick2 theta=%0d exp=443", theta_o); end
                if (i_out !== 32'sd0)   begin errs=errs+1; $display("FAIL tick2 i_out=%0d exp=0", i_out); end
                if (errs == 0) $display("PASS tb_if_drag_iref0: i_ref=0 不影响角度输出（421/443 正常），仅 i_out=0");
                else           $display("FAIL tb_if_drag_iref0: %0d errors", errs);
                $finish;
            end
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
