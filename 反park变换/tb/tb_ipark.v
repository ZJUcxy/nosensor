`timescale 1ns / 1ps
//==============================================================================
// tb_ipark.v —— 反 Park 变换自校验测试平台
//==============================================================================
// 期望值由 Python 按 RTL 逐位仿真（16 级 CORDIC + Q31 乘积 >>>31 + 饱和）生成。
// TB 用 CLK_DIV=64 加速（64 clk/节拍 > 18 clk 计算延迟，节拍不重叠）。
//==============================================================================
module tb_ipark;

    reg clk = 0;
    always #1.953125 clk = ~clk;          // 256 MHz

    reg               rst_n = 0;
    reg signed [31:0] vd = 0, vq = 0;
    reg [31:0]        theta = 0;
    wire signed [31:0] ua, ub;
    wire              done;

    ipark #(.CLK_DIV(64)) dut (
        .clk_256m_i(clk), .rst_n_i(rst_n),
        .vd_i(vd), .vq_i(vq), .theta_i(theta),
        .valpha_o(ua), .vbeta_o(ub), .done_o(done)
    );

    integer errs = 0;

    // done 脉宽恒 1 clk
    reg done_prev = 0;
    always @(posedge clk) begin
        if (done && done_prev) begin
            errs = errs + 1;
            $display("FAIL done pulse width > 1 clk");
        end
        done_prev <= done;
    end

    // 输出在两次 done 之间保持不变
    reg signed [31:0] ua_hold, ub_hold;
    reg check_hold = 0;
    always @(posedge clk) begin
        if (done) begin
            check_hold <= 1'b1;
            ua_hold <= ua; ub_hold <= ub;
        end else if (check_hold) begin
            if (ua !== ua_hold || ub !== ub_hold) begin
                errs = errs + 1;
                $display("FAIL 输出在节拍间被修改");
            end
            check_hold <= 1'b0;
        end
    end

    task run_case;
        input signed [31:0] vdin, vqin;
        input [31:0]        thin;
        input signed [31:0] exp_ua, exp_ub;
        begin
            vd = vdin; vq = vqin; theta = thin;
            @(posedge done);
            #1;
            if (ua !== exp_ua) begin
                errs = errs + 1;
                $display("FAIL theta=%0d vd=%0d vq=%0d: ua=%0d exp=%0d", thin, vdin, vqin, ua, exp_ua);
            end
            if (ub !== exp_ub) begin
                errs = errs + 1;
                $display("FAIL theta=%0d vd=%0d vq=%0d: ub=%0d exp=%0d", thin, vdin, vqin, ub, exp_ub);
            end
        end
    endtask

    initial begin
        // 复位期间/复位后首拍检查
        rst_n = 1'b0;
        vd = 32'sd1000; vq = 32'sd500; theta = 32'd0;
        repeat (30) @(posedge clk);
        rst_n = 1'b1;
        repeat (20) @(posedge clk);
        if (ua !== 32'sd0 || ub !== 32'sd0 || done !== 1'b0) begin
            errs = errs + 1; $display("FAIL reset outputs");
        end

        // ---- 九组用例（期望值 = Python 逐位仿真结果） ----
        run_case(32'sd1000, 32'sd500, 32'd0,    32'sd1000,  32'sd499);    // 0 度
        run_case(32'sd1000, 32'sd500, 32'd2048,  -32'sd500,  32'sd1000);  // 90 度
        run_case(32'sd1000, 32'sd500, 32'd1024,  32'sd353,   32'sd1060);  // 45 度
        run_case(32'sd1000, 32'sd500, 32'd4096,  -32'sd1001, -32'sd500);  // 180 度
        run_case(32'sd1000, 32'sd500, 32'd3072,  -32'sd1061, 32'sd353);   // 135 度
        run_case(-32'sd3000, 32'sd2000, 32'd2048, -32'sd2001, -32'sd3000); // 负 d
        run_case(32'sd2147483647, 32'sd2147483647, 32'd1024,
                 -32'sd47160, 32'sd2147483647);                            // 正饱和
        run_case(-32'sd2000000000, -32'sd2000000000, 32'd1024,
                 32'sd43921, -32'sd2147483648);                            // 负饱和
        run_case(32'sd123456, -32'sd987654, 32'd1000,
                 32'sd774306, -32'sd625421);                               // 任意角

        // 8192 归一为 0：与 0 度同结果
        run_case(32'sd1000, 32'sd500, 32'd8192, 32'sd1000, 32'sd499);

        // ---- 运行中复位 ----
        rst_n = 1'b0;
        repeat (10) @(posedge clk);
        if (ua !== 32'sd0 || ub !== 32'sd0 || done !== 1'b0) begin
            errs = errs + 1; $display("FAIL mid-run reset");
        end
        rst_n = 1'b1;

        // 复位后重新计算一轮（确认恢复）
        run_case(32'sd1000, 32'sd500, 32'd0, 32'sd1000, 32'sd499);

        if (errs == 0) $display("PASS tb_ipark");
        else           $display("FAIL tb_ipark: %0d errors", errs);
        $finish;
    end

endmodule
