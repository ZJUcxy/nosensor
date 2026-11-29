`timescale 1ns / 1ps
//==============================================================================
// if_drag_fsm.v —— I/F 拖动，三段式状态机写法
//==============================================================================
// I/F 拖动：电流闭环、电角度开环，把 PMSM 拖到设定机械转速。
// 256 MHz 分频出 25 kHz 计算使能。每个载波周期把转速按斜率靠向目标，
// 再把该转速积分成电角度。使能期间输出拖动电流，作为电流环 PI 的 Iq 给定；Id 给定取 0。
//
// 电机为 4 对极。SVPWM 电角度一圈 8192 个细分，1000 线编码器不参与无感积分。
//   Δθ = n_rpm * 4 * 8192 / (60 * 25000) = n_rpm * 2048 / 93750
// 1000 r/min 的平均步距是 21.8453。余数保留，长期转速不累计截断误差。
//
// 目标转速单位 r/min，拖到 1000 r/min 时 spd_tgt_i = 1000（反向为负）。
// 斜率单位 (r/min)/s。斜率为 0 时角度停在启动电角度，只输出电流，用于定位。
// 控制量在每个载波周期开头采样，角度、电流和 calc_en_o 在该周期最后一个时钟同时更新。
//
// ============ 三段式状态机结构 ============
//   第一段（时序）：状态与数据通路寄存器，无条件寄存第二段的次态；
//   第二段（组合）：全部次态逻辑，优先级链 = 发布 -> 采样 -> 速度除法完成
//                   -> 角度除法完成 -> 除法 A 拍(比较) -> 除法 B 拍(减法)；
//   第三段（时序）：Moore 型输出寄存器（theta_o / i_ref_o / calc_en_o）。
// 除法器沿用两级流水（A 拍只比较、B 拍只减法），每拍单条进位链，
// 256 MHz 下时序裕量 >1.5ns；两轮除法共约 258 拍，占 10240 拍载波周期的 2.5%。
// 与 if_drag_opt.v / nosensor 原版 if_drag.v 接口、内部信号名、发布时序完全一致，
// 原 sim/tb_if_drag.v 改实例化名即可复用。
//==============================================================================
module if_drag_fsm (
    input  wire               clk_256m_i,
    input  wire               rst_n_i,
    input  wire               enable_i,
    input  wire [31:0]        theta_start_i,
    input  wire [31:0]        slope_i,
    input  wire signed [31:0] spd_tgt_i,
    input  wire signed [31:0] i_ref_i,
    output reg  [31:0]        theta_o,
    output reg  signed [31:0] i_ref_o,
    output reg                calc_en_o
);
    localparam integer CLK_HZ       = 256_000_000;
    localparam integer CARRIER_HZ   = 25_000;
    localparam integer POLE_PAIRS   = 4;
    localparam integer THETA_MOD    = 8192;
    localparam integer CLK_DIV      = CLK_HZ / CARRIER_HZ;
    localparam [13:0]  DIV_LAST     = CLK_DIV - 1;
    localparam integer SLOPE_DEN    = CARRIER_HZ;
    localparam integer ANGLE_NUM_RAW = POLE_PAIRS * THETA_MOD;
    localparam integer ANGLE_DEN_RAW = 60 * CARRIER_HZ;
    localparam integer ANGLE_GCD    = 16;
    localparam integer ANGLE_NUM    = ANGLE_NUM_RAW / ANGLE_GCD;
    localparam integer ANGLE_DEN    = ANGLE_DEN_RAW / ANGLE_GCD;

    localparam [1:0] PH_READY = 2'd0;   // 采样
    localparam [1:0] PH_DIV_S = 2'd1;   // 速度除法（slope/25000）
    localparam [1:0] PH_DIV_A = 2'd2;   // 角度除法（spd*2048/93750）

    // ------------------------------------------------------------------
    // 寄存器（第一段 / 第三段的被驱动对象）
    // ------------------------------------------------------------------
    reg [13:0]        cnt;
    reg [1:0]         phase;
    reg               en_d;
    reg signed [31:0] spd;
    reg signed [31:0] spd_next;
    reg signed [31:0] tgt_q;
    reg [31:0]        slope_rem;
    reg [31:0]        slope_rem_next;
    reg [31:0]        frac;
    reg [31:0]        frac_next;
    reg [31:0]        theta_work;
    reg [31:0]        theta_next;
    reg signed [31:0] i_cap;
    reg signed [31:0] i_next;
    reg [63:0]        div_num;
    reg [31:0]        div_den;
    reg [31:0]        div_rem;
    reg [63:0]        div_quo;
    reg [6:0]         div_left;
    reg               div_step;     // 0=A拍(比较) 1=B拍(减法)
    reg [32:0]        rem_shift_r;
    reg               div_ge_r;

    // ------------------------------------------------------------------
    // 组合条件（供第二段使用）
    // ------------------------------------------------------------------
    wire publish_go  = (cnt == DIV_LAST);                       // 周期末发布
    wire sample_go   = (cnt == 14'd0) && (phase == PH_READY);   // 周期头采样
    wire div_running = (phase == PH_DIV_S) || (phase == PH_DIV_A);
    wire slope_done  = (phase == PH_DIV_S) && (div_left == 7'd0) && (div_step == 1'b0);
    wire angle_done  = (phase == PH_DIV_A) && (div_left == 7'd0) && (div_step == 1'b0);
    wire iter_a      = div_running && (div_step == 1'b0) && !slope_done && !angle_done;
    wire iter_b      = div_running && (div_step == 1'b1);
    // B 拍减法（Verilog-2001 不允许对表达式做位选，先取中间连线）
    wire [32:0] rem_sub_c = rem_shift_r - {1'b0, div_den};

    // ------------------------------------------------------------------
    // 组合函数（与原版一致）
    // ------------------------------------------------------------------
    function signed [31:0] approach;
        input signed [31:0] cur;
        input signed [31:0] tgt;
        input [31:0]        inc;
        reg signed [32:0] moved;
        begin
            if (cur < tgt) begin
                moved = {cur[31], cur} + {1'b0, inc};
                if (moved > {tgt[31], tgt})
                    approach = tgt;
                else
                    approach = moved[31:0];
            end else if (cur > tgt) begin
                moved = {cur[31], cur} - {1'b0, inc};
                if (moved < {tgt[31], tgt})
                    approach = tgt;
                else
                    approach = moved[31:0];
            end else begin
                approach = cur;
            end
        end
    endfunction

    function [31:0] wrap_theta;
        input [31:0] base;
        input [12:0] step;
        input        add;
        reg [13:0] sum;
        begin
            if (add) begin
                sum = {1'b0, base[12:0]} + {1'b0, step};
                wrap_theta = {19'd0, sum[12:0]};
            end else if (base[12:0] >= step) begin
                wrap_theta = {19'd0, base[12:0] - step};
            end else begin
                sum = (14'd8192 - {1'b0, step}) + {1'b0, base[12:0]};
                wrap_theta = {19'd0, sum[12:0]};
            end
        end
    endfunction

    function [31:0] fold_theta;
        input [31:0] raw;
        begin
            fold_theta = {19'd0, raw[12:0]};
        end
    endfunction

    // ------------------------------------------------------------------
    // 第二段：次态组合逻辑（全部下一拍值的唯一来源）
    // ------------------------------------------------------------------
    reg [13:0]        cnt_n;
    reg               calc_en_n;
    reg [1:0]         phase_n;
    reg               en_d_n;
    reg signed [31:0] spd_n, spd_next_n, tgt_q_n, i_cap_n, i_next_n;
    reg [31:0]        slope_rem_n, slope_rem_next_n, frac_n, frac_next_n;
    reg [31:0]        theta_work_n, theta_next_n;
    reg [63:0]        div_num_n;
    reg [31:0]        div_den_n, div_rem_n;
    reg [63:0]        div_quo_n;
    reg [6:0]         div_left_n;
    reg               div_step_n;
    reg [32:0]        rem_shift_r_n;
    reg               div_ge_r_n;
    reg [31:0]        theta_o_n;
    reg signed [31:0] i_ref_o_n;

    reg signed [31:0] spd_calc_c;   // 仅在 slope_done 时有效
    reg [31:0]        spd_mag_c;

    always @(*) begin
        // ---------- 默认：全部保持 ----------
        cnt_n            = (cnt == DIV_LAST) ? 14'd0 : (cnt + 14'd1);
        calc_en_n        = publish_go;
        phase_n          = phase;
        en_d_n           = en_d;
        spd_n            = spd;
        spd_next_n       = spd_next;
        tgt_q_n          = tgt_q;
        slope_rem_n      = slope_rem;
        slope_rem_next_n = slope_rem_next;
        frac_n           = frac;
        frac_next_n      = frac_next;
        theta_work_n     = theta_work;
        theta_next_n     = theta_next;
        i_cap_n          = i_cap;
        i_next_n         = i_next;
        div_num_n        = div_num;
        div_den_n        = div_den;
        div_rem_n        = div_rem;
        div_quo_n        = div_quo;
        div_left_n       = div_left;
        div_step_n       = div_step;
        rem_shift_r_n    = rem_shift_r;
        div_ge_r_n       = div_ge_r;
        theta_o_n        = theta_o;
        i_ref_o_n        = i_ref_o;

        spd_calc_c = approach(spd, tgt_q, div_quo[31:0]);
        spd_mag_c  = spd_calc_c[31] ? (-$signed(spd_calc_c)) : spd_calc_c;

        // ---------- 优先级链 ----------
        if (publish_go) begin                       // 周期末：发布
            spd_n       = spd_next;
            slope_rem_n = slope_rem_next;
            frac_n      = frac_next;
            theta_o_n   = theta_next;
            i_ref_o_n   = i_next;
        end

        if (sample_go) begin                        // 周期头：采样
            en_d_n = enable_i;
            if (!enable_i) begin
                spd_next_n       = 32'sd0;
                slope_rem_next_n = 32'd0;
                frac_next_n      = 32'd0;
                theta_next_n     = fold_theta(theta_start_i);
                i_next_n         = 32'sd0;
            end else begin
                theta_work_n = en_d ? theta_o : fold_theta(theta_start_i);
                i_cap_n      = i_ref_i;
                tgt_q_n      = spd_tgt_i;
                div_num_n    = {32'd0, slope_rem} + {32'd0, slope_i};
                div_den_n    = SLOPE_DEN;
                div_rem_n    = 32'd0;
                div_quo_n    = 64'd0;
                div_left_n   = 7'd64;
                div_step_n   = 1'b0;
                phase_n      = PH_DIV_S;
            end
        end else if (slope_done) begin               // 速度除法完成
            spd_next_n       = spd_calc_c;
            slope_rem_next_n = div_rem;
            div_num_n        = {32'd0, frac} + ({32'd0, spd_mag_c} * ANGLE_NUM);
            div_den_n        = ANGLE_DEN;
            div_rem_n        = 32'd0;
            div_quo_n        = 64'd0;
            div_left_n       = 7'd64;
            div_step_n       = 1'b0;
            phase_n          = PH_DIV_A;
        end else if (angle_done) begin               // 角度除法完成
            frac_next_n  = div_rem;
            theta_next_n = wrap_theta(theta_work, div_quo[12:0], ~spd_next[31]);
            i_next_n     = i_cap;
            phase_n      = PH_READY;
        end else if (iter_a) begin                   // 除法 A 拍：只比较
            rem_shift_r_n = {div_rem, div_num[63]};
            div_ge_r_n    = ({div_rem, div_num[63]} >= {1'b0, div_den});
            div_step_n    = 1'b1;
        end else if (iter_b) begin                   // 除法 B 拍：减法+移位
            div_rem_n  = div_ge_r ? rem_sub_c[31:0] : rem_shift_r[31:0];
            div_quo_n  = {div_quo[62:0], div_ge_r};
            div_num_n  = {div_num[62:0], 1'b0};
            div_left_n = div_left - 7'd1;
            div_step_n = 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // 第一段：状态与数据通路寄存器
    // ------------------------------------------------------------------
    always @(posedge clk_256m_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            cnt            <= 14'd0;
            phase          <= PH_READY;
            en_d           <= 1'b0;
            spd            <= 32'sd0;
            spd_next       <= 32'sd0;
            tgt_q          <= 32'sd0;
            slope_rem      <= 32'd0;
            slope_rem_next <= 32'd0;
            frac           <= 32'd0;
            frac_next      <= 32'd0;
            theta_work     <= 32'd0;
            theta_next     <= 32'd0;
            i_cap          <= 32'sd0;
            i_next         <= 32'sd0;
            div_num        <= 64'd0;
            div_den        <= 32'd1;
            div_rem        <= 32'd0;
            div_quo        <= 64'd0;
            div_left       <= 7'd0;
            div_step       <= 1'b0;
            rem_shift_r    <= 33'd0;
            div_ge_r       <= 1'b0;
        end else begin
            cnt            <= cnt_n;
            phase          <= phase_n;
            en_d           <= en_d_n;
            spd            <= spd_n;
            spd_next       <= spd_next_n;
            tgt_q          <= tgt_q_n;
            slope_rem      <= slope_rem_n;
            slope_rem_next <= slope_rem_next_n;
            frac           <= frac_n;
            frac_next      <= frac_next_n;
            theta_work     <= theta_work_n;
            theta_next     <= theta_next_n;
            i_cap          <= i_cap_n;
            i_next         <= i_next_n;
            div_num        <= div_num_n;
            div_den        <= div_den_n;
            div_rem        <= div_rem_n;
            div_quo        <= div_quo_n;
            div_left       <= div_left_n;
            div_step       <= div_step_n;
            rem_shift_r    <= rem_shift_r_n;
            div_ge_r       <= div_ge_r_n;
        end
    end

    // ------------------------------------------------------------------
    // 第三段：Moore 型输出寄存器
    // ------------------------------------------------------------------
    always @(posedge clk_256m_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            theta_o   <= 32'd0;
            i_ref_o   <= 32'sd0;
            calc_en_o <= 1'b0;
        end else begin
            theta_o   <= theta_o_n;
            i_ref_o   <= i_ref_o_n;
            calc_en_o <= calc_en_n;
        end
    end

endmodule
