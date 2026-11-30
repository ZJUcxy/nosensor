`timescale 1ns / 1ps
// anti_park 功能仿真：0/45/90/180/270° × 正负 Ud/Uq，对照浮点黄金参考。
// 容差覆盖 CORDIC Q1.31 近似误差与 >>>31 截断。
module tb_anti_park;
    localparam real PI = 3.14159265358979323846;
    // |err| 容差：CORDIC sin/cos 单端约 2^17，ud~2^29 时还原误差约数万；取 2e5
    localparam integer TOL = 200000;

    reg clk = 0;
    always #1.953125 clk = ~clk; // 256 MHz

    reg               rst_n = 0;
    reg signed [31:0] ud = 0;
    reg signed [31:0] uq = 0;
    reg [31:0]        theta = 0;
    wire signed [31:0] ua, ub;
    wire               done;

    anti_park dut (
        .clk_256m_i(clk),
        .rst_n_i(rst_n),
        .ud_i(ud),
        .uq_i(uq),
        .theta_i(theta),
        .u_alpha_o(ua),
        .u_beta_o(ub),
        .done_o(done)
    );

    task wait_done;
        begin
            @(posedge done);
            #1;
        end
    endtask

    task check_case;
        input [31:0]        th;
        input signed [31:0] ud_v;
        input signed [31:0] uq_v;
        input [8*32-1:0]    tag;
        real ang, s, c, ra, rb;
        integer ea, eb;
        begin
            theta = th;
            ud    = ud_v;
            uq    = uq_v;
            wait_done();

            ang = (th[12:0] * 2.0 * PI) / 8192.0;
            s   = $sin(ang);
            c   = $cos(ang);
            ra  = ud_v * c - uq_v * s;
            rb  = ud_v * s + uq_v * c;

            ea = ua - $rtoi(ra);
            if (ea < 0) ea = -ea;
            eb = ub - $rtoi(rb);
            if (eb < 0) eb = -eb;

            $display("%0s th=%0d ud=%0d uq=%0d | ua=%0d ref=%0d ea=%0d | ub=%0d ref=%0d eb=%0d",
                     tag, th[12:0], ud_v, uq_v, ua, $rtoi(ra), ea, ub, $rtoi(rb), eb);

            if (ea > TOL)
                $fatal(1, "%0s alpha err %0d > %0d", tag, ea, TOL);
            if (eb > TOL)
                $fatal(1, "%0s beta err %0d > %0d", tag, eb, TOL);
        end
    endtask

    integer k;
    reg [31:0] ths [0:4];

    initial begin
        ths[0] = 32'd0;     // 0°
        ths[1] = 32'd1024;  // 45°
        ths[2] = 32'd2048;  // 90°
        ths[3] = 32'd4096;  // 180°
        ths[4] = 32'd6144;  // 270°

        ud = 0; uq = 0; theta = 0;
        repeat (4) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;

        // 丢弃复位后第一个节拍（输入仍为 0）
        wait_done();
        $display("warmup done ua=%0d ub=%0d", ua, ub);

        // ---- 角度扫描：Ud>0, Uq=0 ----
        for (k = 0; k < 5; k = k + 1)
            check_case(ths[k], 32'sh20000000, 32'sd0, "Ud+/Uq0");

        // ---- Ud=0, Uq>0 ----
        for (k = 0; k < 5; k = k + 1)
            check_case(ths[k], 32'sd0, 32'sh20000000, "Ud0/Uq+");

        // ---- Ud>0, Uq>0 ----
        for (k = 0; k < 5; k = k + 1)
            check_case(ths[k], 32'sh20000000, 32'sh10000000, "Ud+/Uq+");

        // ---- 负 Ud / 负 Uq ----
        for (k = 0; k < 5; k = k + 1)
            check_case(ths[k], -32'sh20000000, 32'sd0, "Ud-/Uq0");

        for (k = 0; k < 5; k = k + 1)
            check_case(ths[k], 32'sd0, -32'sh20000000, "Ud0/Uq-");

        for (k = 0; k < 5; k = k + 1)
            check_case(ths[k], -32'sh10000000, -32'sh20000000, "Ud-/Uq-");

        // ---- 对角组合 ----
        check_case(32'd1024,  32'sh20000000, -32'sh10000000, "45 Ud+/Uq-");
        check_case(32'd2048, -32'sh20000000,  32'sh10000000, "90 Ud-/Uq+");
        check_case(32'd0,     32'sh30000000,  32'sh30000000, "0  both+");
        check_case(32'd4096,  32'sh30000000,  32'sh30000000, "180 both+");

        $display("PASS tb_anti_park TOL=%0d", TOL);
        $finish;
    end

    initial begin
        #20_000_000;
        $fatal(1, "timeout");
    end
endmodule
