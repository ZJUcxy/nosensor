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
//   sin / cos（CORDIC 输出）         : Q1.31，满幅 ≈ 2^31-1 对应 +1.0
//   中间乘积                          : signed 64-bit = s32 * Q1.31
//   还原缩放                          : arithmetic >>> 31 后再 sat 到 s32
//
// 角度：theta_i 低 13 位 0..8191 ↔ 0..2π；cordic_theta = {theta[12:0], 19'b0}。
//
// 时序（clk_256m_i）：
//   10240 分频 → 25 kHz；节拍起点锁存输入并启动 CORDIC。
//   32x32 有符号乘拆成 4 个 16x16 部分积（各一拍进 DSP48E1 后寄存），
//   再分 3 拍做 64 位移位累加（每拍一条进位链），避免单拍 32x32 加法树。
//   输出与 done_o 全部打拍；done_o 单拍有效。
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

    // 主流程
    localparam [4:0] ST_IDLE     = 5'd0;
    localparam [4:0] ST_KICK     = 5'd1;
    localparam [4:0] ST_WAIT     = 5'd2;
    // ud*cos
    localparam [4:0] ST_UC_PP    = 5'd3;
    localparam [4:0] ST_UC_A0    = 5'd4;
    localparam [4:0] ST_UC_A1    = 5'd5;
    localparam [4:0] ST_UC_A2    = 5'd6;
    // uq*sin
    localparam [4:0] ST_US_LD    = 5'd7;
    localparam [4:0] ST_US_PP    = 5'd8;
    localparam [4:0] ST_US_A0    = 5'd9;
    localparam [4:0] ST_US_A1    = 5'd10;
    localparam [4:0] ST_US_A2    = 5'd11;
    localparam [4:0] ST_UA_SUB   = 5'd12;
    localparam [4:0] ST_UA_OUT   = 5'd13;
    // ud*sin
    localparam [4:0] ST_VS_LD    = 5'd14;
    localparam [4:0] ST_VS_PP    = 5'd15;
    localparam [4:0] ST_VS_A0    = 5'd16;
    localparam [4:0] ST_VS_A1    = 5'd17;
    localparam [4:0] ST_VS_A2    = 5'd18;
    // uq*cos
    localparam [4:0] ST_VC_LD    = 5'd19;
    localparam [4:0] ST_VC_PP    = 5'd20;
    localparam [4:0] ST_VC_A0    = 5'd21;
    localparam [4:0] ST_VC_A1    = 5'd22;
    localparam [4:0] ST_VC_A2    = 5'd23;
    localparam [4:0] ST_UB_ADD   = 5'd24;
    localparam [4:0] ST_UB_OUT   = 5'd25;

    reg [13:0]        cnt;
    reg [4:0]         st;
    reg signed [31:0] ud_r, uq_r;
    reg [31:0]        th_r;
    reg               cordic_start;
    reg signed [31:0] sin_r, cos_r;

    // 乘法操作数（寄存）
    reg signed [31:0] opa, opb;
    // 16x16 部分积寄存
    reg        [31:0] pp_ll;           // al*bl，无符号
    reg signed [32:0] pp_lh;           // al*bh
    reg signed [32:0] pp_hl;           // ah*bl
    reg signed [31:0] pp_hh;           // ah*bh
    // 移位累加
    reg signed [63:0] acc;
    reg signed [63:0] prod, prod2;
    reg signed [64:0] sum65;

    wire signed [31:0] sin_w, cos_w;
    wire               cordic_done;
    wire [31:0]        cordic_theta = {th_r[12:0], 19'b0};
    wire               tick_start   = (cnt == 14'd0);

    // ---- 组合：仅 16x16（一级 DSP48E1），不做 32x32 ----
    wire [15:0]        a_lo   = opa[15:0];
    wire [15:0]        b_lo   = opb[15:0];
    wire signed [15:0] a_hi   = opa[31:16];
    wire signed [15:0] b_hi   = opb[31:16];
    wire signed [16:0] a_lo_s = {1'b0, a_lo};
    wire signed [16:0] b_lo_s = {1'b0, b_lo};

    wire signed [33:0] w_ll = a_lo_s * b_lo_s; // 结果恒非负，低 32 位有效
    wire signed [32:0] w_lh = a_lo_s * b_hi;
    wire signed [32:0] w_hl = a_hi * b_lo_s;
    wire signed [31:0] w_hh = a_hi * b_hi;

    // 累加用的对齐项（组合，但只在各自 ACC 拍与已寄存 pp_* 相加，单条进位链）
    wire signed [63:0] t_ll = {32'd0, pp_ll};
    wire signed [63:0] t_lh = {{15{pp_lh[32]}}, pp_lh, 16'b0};
    wire signed [63:0] t_hl = {{15{pp_hl[32]}}, pp_hl, 16'b0};
    wire signed [63:0] t_hh = {pp_hh, 32'b0};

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
            pp_ll        <= 32'd0;
            pp_lh        <= 33'sd0;
            pp_hl        <= 33'sd0;
            pp_hh        <= 32'sd0;
            acc          <= 64'sd0;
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
                        st    <= ST_UC_PP;
                    end
                end

                // ---- ud * cos ----
                ST_UC_PP: begin
                    pp_ll <= w_ll[31:0];
                    pp_lh <= w_lh;
                    pp_hl <= w_hl;
                    pp_hh <= w_hh;
                    st    <= ST_UC_A0;
                end
                ST_UC_A0: begin
                    acc <= t_ll + t_lh;
                    st  <= ST_UC_A1;
                end
                ST_UC_A1: begin
                    acc <= acc + t_hl;
                    st  <= ST_UC_A2;
                end
                ST_UC_A2: begin
                    prod <= acc + t_hh;
                    opa  <= uq_r;
                    opb  <= sin_r;
                    st   <= ST_US_LD;
                end
                ST_US_LD: begin
                    // opa/opb 已稳定一拍，再采部分积
                    st <= ST_US_PP;
                end
                ST_US_PP: begin
                    pp_ll <= w_ll[31:0];
                    pp_lh <= w_lh;
                    pp_hl <= w_hl;
                    pp_hh <= w_hh;
                    st    <= ST_US_A0;
                end
                ST_US_A0: begin
                    acc <= t_ll + t_lh;
                    st  <= ST_US_A1;
                end
                ST_US_A1: begin
                    acc <= acc + t_hl;
                    st  <= ST_US_A2;
                end
                ST_US_A2: begin
                    prod2 <= acc + t_hh;
                    st    <= ST_UA_SUB;
                end
                ST_UA_SUB: begin
                    sum65 <= {prod[63], prod} - {prod2[63], prod2};
                    st    <= ST_UA_OUT;
                end
                ST_UA_OUT: begin
                    u_alpha_o <= sat_s64(sum65 >>> 31);
                    opa       <= ud_r;
                    opb       <= sin_r;
                    st        <= ST_VS_LD;
                end

                // ---- ud * sin ----
                ST_VS_LD: st <= ST_VS_PP;
                ST_VS_PP: begin
                    pp_ll <= w_ll[31:0];
                    pp_lh <= w_lh;
                    pp_hl <= w_hl;
                    pp_hh <= w_hh;
                    st    <= ST_VS_A0;
                end
                ST_VS_A0: begin
                    acc <= t_ll + t_lh;
                    st  <= ST_VS_A1;
                end
                ST_VS_A1: begin
                    acc <= acc + t_hl;
                    st  <= ST_VS_A2;
                end
                ST_VS_A2: begin
                    prod <= acc + t_hh;
                    opa  <= uq_r;
                    opb  <= cos_r;
                    st   <= ST_VC_LD;
                end
                ST_VC_LD: st <= ST_VC_PP;
                ST_VC_PP: begin
                    pp_ll <= w_ll[31:0];
                    pp_lh <= w_lh;
                    pp_hl <= w_hl;
                    pp_hh <= w_hh;
                    st    <= ST_VC_A0;
                end
                ST_VC_A0: begin
                    acc <= t_ll + t_lh;
                    st  <= ST_VC_A1;
                end
                ST_VC_A1: begin
                    acc <= acc + t_hl;
                    st  <= ST_VC_A2;
                end
                ST_VC_A2: begin
                    prod2 <= acc + t_hh;
                    st    <= ST_UB_ADD;
                end
                ST_UB_ADD: begin
                    sum65 <= {prod[63], prod} + {prod2[63], prod2};
                    st    <= ST_UB_OUT;
                end
                ST_UB_OUT: begin
                    u_beta_o <= sat_s64(sum65 >>> 31);
                    done_o   <= 1'b1;
                    st       <= ST_IDLE;
                end
                default: st <= ST_IDLE;
            endcase
        end
    end
endmodule
