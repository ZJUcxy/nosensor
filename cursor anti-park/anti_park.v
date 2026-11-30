`timescale 1ns / 1ps
//==============================================================================
// anti_park.v —— 反 Park 变换（dq → αβ），256 MHz / 25 kHz 载波
//==============================================================================
// 算法：
//   u_alpha = ud * cos(theta) - uq * sin(theta)
//   u_beta  = ud * sin(theta) + uq * cos(theta)
//
// 定点格式（与 rtl/park_ipark.v、rtl/cordic_sincos.v 一致）：
//   ud_i / uq_i / u_alpha_o / u_beta_o : signed 32-bit，同一电压刻度
//       （与现有电流环/SVPWM 链路相同的“整数电压”表示，不做额外 Q 标注换算）
//   sin / cos（CORDIC 输出）         : Q1.31，满幅 ≈ 2^31-1 对应 +1.0
//   中间乘积                          : signed 64-bit = s32 * Q1.31
//   还原缩放                          : arithmetic >>> 31 后再 sat 到 s32
//       u_* = sat_s64( (ud*cos - uq*sin) >>> 31 )  等同浮点 ud*cos - uq*sin
//
// 角度：
//   theta_i 低 13 位有效，0..8191 对应 0..2π（与 SVPWM / if_drag 一致；
//   需求原文“低 12 位”按 8192 细分更正为 13 位）。送入 CORDIC 前左移 19 位：
//       cordic_theta = {theta_i[12:0], 19'b0}，使 1024→45°、2048→90°。
//
// 时序（clk_256m_i）：
//   内部 10240 分频产生 25 kHz 节拍；节拍起点锁存 ud/uq/theta 并启动 CORDIC。
//   复用 rtl/cordic_sincos.v（接本模块 256 MHz 时钟）。
//   其后乘法 / 加减分拍：每拍至多一条乘（DSP48）或一条加减进位链，
//   输出与 done_o 全部打拍；done_o 在本拍结果有效时拉高 1 拍。
//==============================================================================
module anti_park (
    input  wire               clk_256m_i,
    input  wire               rst_n_i,
    input  wire signed [31:0] ud_i,
    input  wire signed [31:0] uq_i,
    input  wire [31:0]        theta_i,
    output reg  signed [31:0] u_alpha_o,
    output reg  signed [31:0] u_beta_o,
    output reg                done_o
);
`include "fxp_pkg.vh"

    localparam integer CLK_HZ     = 256_000_000;
    localparam integer CARRIER_HZ = 25_000;
    localparam integer CLK_DIV    = CLK_HZ / CARRIER_HZ; // 10240
    localparam [13:0]  DIV_LAST   = CLK_DIV - 1;

    localparam [3:0] ST_IDLE    = 4'd0;
    localparam [3:0] ST_KICK    = 4'd1;
    localparam [3:0] ST_WAIT    = 4'd2;
    localparam [3:0] ST_MUL_UC  = 4'd3; // prod <- ud * cos
    localparam [3:0] ST_MUL_US  = 4'd4; // prod2 <- uq * sin
    localparam [3:0] ST_UA_SUB  = 4'd5; // sum <- prod - prod2
    localparam [3:0] ST_UA_OUT  = 4'd6; // u_alpha <- sat(sum>>>31)
    localparam [3:0] ST_MUL_VS  = 4'd7; // prod <- ud * sin
    localparam [3:0] ST_MUL_VC  = 4'd8; // prod2 <- uq * cos
    localparam [3:0] ST_UB_ADD  = 4'd9; // sum <- prod + prod2
    localparam [3:0] ST_UB_OUT  = 4'd10; // u_beta <- sat(sum>>>31), done

    reg [13:0]        cnt;
    reg [3:0]         st;
    reg signed [31:0] ud_r, uq_r;
    reg [31:0]        th_r;
    reg               cordic_start;
    reg signed [31:0] sin_r, cos_r;

    // DSP48 推断：操作数寄存器 + 64 位积寄存器，本拍不做加减
    reg signed [31:0] opa, opb;
    reg signed [63:0] prod, prod2;
    reg signed [64:0] sum65;

    wire signed [31:0] sin_w, cos_w;
    wire               cordic_done;
    wire [31:0]        cordic_theta = {th_r[12:0], 19'b0};
    wire               tick_start   = (cnt == 14'd0);

    // 组合乘：仅在 MUL 态被寄存，与加减分拍
    wire signed [63:0] mul_c = opa * opb;

    cordic_sincos u_cordic (
        .clk_100m_i(clk_256m_i),
        .rst_n_i   (rst_n_i),
        .theta_i   (cordic_theta),
        .start_i   (cordic_start),
        .sin_o     (sin_w),
        .cos_o     (cos_w),
        .done_o    (cordic_done)
    );

`ifndef SYNTHESIS
    initial begin
        if (CLK_DIV != 10240)
            $error("anti_park carrier divider is not 10240");
    end
`endif

    always @(posedge clk_256m_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            cnt          <= 14'd0;
            st           <= ST_IDLE;
            ud_r         <= 32'sd0;
            uq_r         <= 32'sd0;
            th_r         <= 32'd0;
            cordic_start <= 1'b0;
            sin_r        <= 32'sd0;
            cos_r        <= 32'sd0;
            opa          <= 32'sd0;
            opb          <= 32'sd0;
            prod         <= 64'sd0;
            prod2        <= 64'sd0;
            sum65        <= 65'sd0;
            u_alpha_o    <= 32'sd0;
            u_beta_o     <= 32'sd0;
            done_o       <= 1'b0;
        end else begin
            done_o       <= 1'b0;
            cordic_start <= 1'b0;

            if (cnt == DIV_LAST)
                cnt <= 14'd0;
            else
                cnt <= cnt + 14'd1;

            case (st)
                ST_IDLE: begin
                    if (tick_start) begin
                        ud_r <= ud_i;
                        uq_r <= uq_i;
                        th_r <= theta_i;
                        st   <= ST_KICK;
                    end
                end
                ST_KICK: begin
                    cordic_start <= 1'b1;
                    st           <= ST_WAIT;
                end
                ST_WAIT: begin
                    if (cordic_done) begin
                        sin_r <= sin_w;
                        cos_r <= cos_w;
                        opa   <= ud_r;
                        opb   <= cos_w;
                        st    <= ST_MUL_UC;
                    end
                end
                ST_MUL_UC: begin
                    prod <= mul_c;
                    opa  <= uq_r;
                    opb  <= sin_r;
                    st   <= ST_MUL_US;
                end
                ST_MUL_US: begin
                    prod2 <= mul_c;
                    st    <= ST_UA_SUB;
                end
                ST_UA_SUB: begin
                    // 单拍一条 65 位减法进位链
                    sum65 <= {prod[63], prod} - {prod2[63], prod2};
                    st    <= ST_UA_OUT;
                end
                ST_UA_OUT: begin
                    // 与 park_ipark 相同：65 位和差 >>> 31 后饱和到 s32
                    u_alpha_o <= sat_s64(sum65 >>> 31);
                    opa       <= ud_r;
                    opb       <= sin_r;
                    st        <= ST_MUL_VS;
                end
                ST_MUL_VS: begin
                    prod <= mul_c;
                    opa  <= uq_r;
                    opb  <= cos_r;
                    st   <= ST_MUL_VC;
                end
                ST_MUL_VC: begin
                    prod2 <= mul_c;
                    st    <= ST_UB_ADD;
                end
                ST_UB_ADD: begin
                    sum65 <= {prod[63], prod} + {prod2[63], prod2};
                    st    <= ST_UB_OUT;
                end
                ST_UB_OUT: begin
                    u_beta_o <= sat_s64($signed(sum65) >>> 31);
                    done_o   <= 1'b1;
                    st       <= ST_IDLE;
                end
                default: st <= ST_IDLE;
            endcase
        end
    end
endmodule
