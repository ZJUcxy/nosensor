`timescale 1ns / 1ps
//==============================================================================
// ipark.v —— 反 Park 变换（256 MHz / 25 kHz 载波逐周期输出）
//==============================================================================
// 功能：把旋转 dq 坐标系电压 (vd, vq) 变换到静止 alpha-beta 坐标系，
//       每个 25 kHz 载波周期输出一次结果并给出 done 脉冲。
//
//   u_alpha = vd*cosθ - vq*sinθ
//   u_beta  = vd*sinθ + vq*cosθ
//
// 与 nosensor/rtl/park_ipark.v 的 ualpha/ubeta 公式、饱和规则完全一致，
// sin/cos 采用与其 cordic_sincos.v 相同的 16 级 CORDIC（Q31，K 补偿，
// 起始 X0 = 0.607252935*2^31），两者组合可互为反变换（park(ipark(v)) ≈ v）。
//
// 数据格式：
//   vd_i/vq_i   : 32bit 有符号，电压单位与电流环 PI 输出/SVPWM 输入同尺度
//   theta_i     : 32bit，电角度 8192/周（0~8191，8192 归一为 0）
//   valpha_o/vbeta_o : 32bit 有符号，与输入同尺度（饱和到 int32）
//   done_o      : 运算完成脉冲（1 clk），此时 valpha_o/vbeta_o 已是本拍新值
//
// 时序：
//   25 kHz 节拍由 256 MHz 内部分频产生（CLK_DIV=10240，整除无抖动）；
//   输入在节拍沿锁存，输出在节拍后第 18 个时钟（70.3 ns）随 done_o 给出；
//   远小于 40 us 载波周期，下游（SVPWM）可在 done 沿直接采样。
//==============================================================================
module ipark #(
    parameter integer CLK_DIV = 10240      // 256MHz / 25kHz
)(
    input  wire               clk_256m_i,
    input  wire               rst_n_i,     // 低有效复位
    input  wire signed [31:0] vd_i,        // d 轴电压（有符号）
    input  wire signed [31:0] vq_i,        // q 轴电压（有符号）
    input  wire [31:0]        theta_i,     // 电角度 8192/周
    output reg  signed [31:0] valpha_o,    // alpha 轴电压（有符号）
    output reg  signed [31:0] vbeta_o,     // beta 轴电压（有符号）
    output reg                done_o       // 计算完成脉冲（1 clk）
);

    // ------------------------------------------------------------------
    // 25 kHz 节拍
    // ------------------------------------------------------------------
    localparam [13:0] DIV_LAST = CLK_DIV - 1;
    reg [13:0] cnt;
    wire tick = (cnt == DIV_LAST);

    always @(posedge clk_256m_i or negedge rst_n_i) begin
        if (!rst_n_i)     cnt <= 14'd0;
        else if (tick)    cnt <= 14'd0;
        else              cnt <= cnt + 14'd1;
    end

    // ------------------------------------------------------------------
    // 输入锁存（节拍沿采样）
    // ------------------------------------------------------------------
    reg signed [31:0] vd_lat, vq_lat;
    always @(posedge clk_256m_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            vd_lat <= 32'sd0;
            vq_lat <= 32'sd0;
        end else if (tick) begin
            vd_lat <= vd_i;
            vq_lat <= vq_i;
        end
    end

    // ------------------------------------------------------------------
    // 16 级 CORDIC（与 nosensor/rtl/cordic_sincos.v 相同结构与常数）
    // 角度格式：32bit = 2^32/周；theta_8192 左移 19 位得到
    // ------------------------------------------------------------------
    localparam signed [31:0] X0 = 32'sd1304065748;   // 0.607252935 * 2^31

    function [31:0] atan_tab;
        input [3:0] idx;
        begin
            case (idx)
                4'd0:  atan_tab = 32'h20000000;
                4'd1:  atan_tab = 32'h12E4051E;
                4'd2:  atan_tab = 32'h09FB385B;
                4'd3:  atan_tab = 32'h051111D4;
                4'd4:  atan_tab = 32'h028B0D43;
                4'd5:  atan_tab = 32'h0145D7E1;
                4'd6:  atan_tab = 32'h00A2F61E;
                4'd7:  atan_tab = 32'h00517C55;
                4'd8:  atan_tab = 32'h0028BE53;
                4'd9:  atan_tab = 32'h00145F2F;
                4'd10: atan_tab = 32'h000A2F98;
                4'd11: atan_tab = 32'h000517CC;
                4'd12: atan_tab = 32'h00028BE6;
                4'd13: atan_tab = 32'h000145F3;
                4'd14: atan_tab = 32'h0000A2FA;
                default: atan_tab = 32'h0000517D;
            endcase
        end
    endfunction

    reg [1:0]         quad;
    reg signed [31:0] x_r, y_r;
    reg [31:0]        z_r;
    reg [4:0]         stage;
    reg               busy;
    reg signed [31:0] sin_r, cos_r;
    reg               cordic_done;

    wire signed [31:0] x_shift = x_r >>> stage[3:0];
    wire signed [31:0] y_shift = y_r >>> stage[3:0];
    wire [31:0]        ang     = atan_tab(stage[3:0]);

    always @(posedge clk_256m_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            quad        <= 2'b00;
            x_r         <= 32'sd0;
            y_r         <= 32'sd0;
            z_r         <= 32'd0;
            stage       <= 5'd0;
            busy        <= 1'b0;
            sin_r       <= 32'sd0;
            cos_r       <= 32'sd0;
            cordic_done <= 1'b0;
        end else begin
            cordic_done <= 1'b0;
            if (!busy) begin
                if (tick) begin
                    quad  <= theta_i[12:11];                 // 象限
                    x_r   <= X0;
                    y_r   <= 32'sd0;
                    z_r   <= {2'b00, theta_i[10:0], 19'd0};  // 象限内角度 <<19
                    stage <= 5'd0;
                    busy  <= 1'b1;
                end
            end else if (z_r[31]) begin
                x_r   <= x_r + y_shift;
                y_r   <= y_r - x_shift;
                z_r   <= z_r + ang;
                stage <= stage + 5'd1;
                if (stage == 5'd15) begin
                    busy        <= 1'b0;
                    cordic_done <= 1'b1;
                    case (quad)
                        2'b00: begin sin_r <= y_r - x_shift; cos_r <= x_r + y_shift; end
                        2'b01: begin sin_r <= x_r + y_shift; cos_r <= -(y_r - x_shift); end
                        2'b10: begin sin_r <= -(y_r - x_shift); cos_r <= -(x_r + y_shift); end
                        default: begin sin_r <= -(x_r + y_shift); cos_r <= y_r - x_shift; end
                    endcase
                end
            end else begin
                x_r   <= x_r - y_shift;
                y_r   <= y_r + x_shift;
                z_r   <= z_r - ang;
                stage <= stage + 5'd1;
                if (stage == 5'd15) begin
                    busy        <= 1'b0;
                    cordic_done <= 1'b1;
                    case (quad)
                        2'b00: begin sin_r <= y_r + x_shift; cos_r <= x_r - y_shift; end
                        2'b01: begin sin_r <= x_r - y_shift; cos_r <= -(y_r + x_shift); end
                        2'b10: begin sin_r <= -(y_r + x_shift); cos_r <= -(x_r - y_shift); end
                        default: begin sin_r <= -(x_r - y_shift); cos_r <= y_r + x_shift; end
                    endcase
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // 反 Park 变换（与 park_ipark.v 相同的乘积/饱和规则）
    // ------------------------------------------------------------------
    function signed [31:0] sat_s64;
        input signed [63:0] v;
        begin
            if (v > 64'sd2147483647)
                sat_s64 = 32'h7fffffff;
            else if (v < -64'sd2147483648)
                sat_s64 = 32'h80000000;
            else
                sat_s64 = v[31:0];
        end
    endfunction

    wire signed [63:0] mul_uc = vd_lat * cos_r;
    wire signed [63:0] mul_us = vq_lat * sin_r;
    wire signed [63:0] mul_vs = vd_lat * sin_r;
    wire signed [63:0] mul_vc = vq_lat * cos_r;
    wire signed [64:0] sum_ua = {mul_uc[63], mul_uc} - {mul_us[63], mul_us};
    wire signed [64:0] sum_ub = {mul_vs[63], mul_vs} + {mul_vc[63], mul_vc};

    // ------------------------------------------------------------------
    // 输出寄存器（CORDIC 完成拍计算，下一拍随 done 发布）
    // ------------------------------------------------------------------
    always @(posedge clk_256m_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            valpha_o <= 32'sd0;
            vbeta_o  <= 32'sd0;
            done_o   <= 1'b0;
        end else begin
            done_o <= 1'b0;
            if (cordic_done) begin
                valpha_o <= sat_s64(sum_ua >>> 31);
                vbeta_o  <= sat_s64(sum_ub >>> 31);
                done_o   <= 1'b1;
            end
        end
    end

endmodule
