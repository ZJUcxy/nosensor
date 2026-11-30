`timescale 1ns / 1ps
// CORDIC sin/cos（Q1.31）。16 级迭代后，末级象限修正拆成流水：
//   拍 A：寄存 y±x_shift、x±y_shift 四个加减结果（各一条进位链）；
//   拍 B：寄存四路取负；
//   拍 C：纯象限 mux 写 sin_o/cos_o，并同拍拉高 done_o。
// busy 保持到 done，期间忽略 start_i。接口与 Q1.31 语义不变。
module cordic_sincos (
    input  wire               clk_100m_i,
    input  wire               rst_n_i,
    input  wire [31:0]        theta_i,
    input  wire               start_i,
    output reg  signed [31:0] sin_o,
    output reg  signed [31:0] cos_o,
    output reg                done_o
);
    localparam signed [31:0] X0 = 32'sd1304065748;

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
    reg signed [31:0] x_r, y_r, z_r;
    reg [4:0]         stage;
    reg               busy;
    reg [1:0]         out_step; // 0=idle, 1=add done, 2=neg done -> mux
    reg               last_zneg; // 末级迭代时的 z_r[31]

    // 末级候选（拍 A 寄存）
    reg signed [31:0] c_ym_xs; // y - x_shift
    reg signed [31:0] c_yp_xs; // y + x_shift
    reg signed [31:0] c_xp_ys; // x + y_shift
    reg signed [31:0] c_xm_ys; // x - y_shift
    // 取负（拍 B 寄存）
    reg signed [31:0] n_ym_xs;
    reg signed [31:0] n_yp_xs;
    reg signed [31:0] n_xp_ys;
    reg signed [31:0] n_xm_ys;

    wire signed [31:0] x_shift = x_r >>> stage[3:0];
    wire signed [31:0] y_shift = y_r >>> stage[3:0];
    wire signed [31:0] ang     = atan_tab(stage[3:0]);

    always @(posedge clk_100m_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            quad      <= 2'b00;
            x_r       <= 32'sd0;
            y_r       <= 32'sd0;
            z_r       <= 32'sd0;
            stage     <= 5'd0;
            busy      <= 1'b0;
            out_step  <= 2'd0;
            last_zneg <= 1'b0;
            c_ym_xs   <= 32'sd0;
            c_yp_xs   <= 32'sd0;
            c_xp_ys   <= 32'sd0;
            c_xm_ys   <= 32'sd0;
            n_ym_xs   <= 32'sd0;
            n_yp_xs   <= 32'sd0;
            n_xp_ys   <= 32'sd0;
            n_xm_ys   <= 32'sd0;
            sin_o     <= 32'sd0;
            cos_o     <= 32'sd0;
            done_o    <= 1'b0;
        end else begin
            done_o <= 1'b0;

            // ---- 输出流水（优先于新迭代）----
            if (out_step == 2'd1) begin
                // 拍 B：四路取负，各一条进位链（并行）
                n_ym_xs  <= -c_ym_xs;
                n_yp_xs  <= -c_yp_xs;
                n_xp_ys  <= -c_xp_ys;
                n_xm_ys  <= -c_xm_ys;
                out_step <= 2'd2;
            end else if (out_step == 2'd2) begin
                // 拍 C：纯 mux，与 done 同拍
                if (last_zneg) begin
                    case (quad)
                        2'b00: begin sin_o <= c_ym_xs; cos_o <= c_xp_ys; end
                        2'b01: begin sin_o <= c_xp_ys; cos_o <= n_ym_xs; end
                        2'b10: begin sin_o <= n_ym_xs; cos_o <= n_xp_ys; end
                        default: begin sin_o <= n_xp_ys; cos_o <= c_ym_xs; end
                    endcase
                end else begin
                    case (quad)
                        2'b00: begin sin_o <= c_yp_xs; cos_o <= c_xm_ys; end
                        2'b01: begin sin_o <= c_xm_ys; cos_o <= n_yp_xs; end
                        2'b10: begin sin_o <= n_yp_xs; cos_o <= n_xm_ys; end
                        default: begin sin_o <= n_xm_ys; cos_o <= c_yp_xs; end
                    endcase
                end
                done_o   <= 1'b1;
                busy     <= 1'b0;
                out_step <= 2'd0;
            end else if (!busy) begin
                if (start_i) begin
                    quad     <= theta_i[31:30];
                    x_r      <= X0;
                    y_r      <= 32'sd0;
                    z_r      <= {2'b00, theta_i[29:0]};
                    stage    <= 5'd0;
                    busy     <= 1'b1;
                    out_step <= 2'd0;
                end
            end else if (z_r[31]) begin
                x_r   <= x_r + y_shift;
                y_r   <= y_r - x_shift;
                z_r   <= z_r + ang;
                stage <= stage + 5'd1;
                if (stage == 5'd15) begin
                    // 拍 A：末级加减候选（用更新前的 x_r/y_r 与当前 shift）
                    c_ym_xs   <= y_r - x_shift;
                    c_yp_xs   <= y_r + x_shift;
                    c_xp_ys   <= x_r + y_shift;
                    c_xm_ys   <= x_r - y_shift;
                    last_zneg <= 1'b1;
                    out_step  <= 2'd1;
                    // busy 保持 1，直至拍 C
                end
            end else begin
                x_r   <= x_r - y_shift;
                y_r   <= y_r + x_shift;
                z_r   <= z_r - ang;
                stage <= stage + 5'd1;
                if (stage == 5'd15) begin
                    c_ym_xs   <= y_r - x_shift;
                    c_yp_xs   <= y_r + x_shift;
                    c_xp_ys   <= x_r + y_shift;
                    c_xm_ys   <= x_r - y_shift;
                    last_zneg <= 1'b0;
                    out_step  <= 2'd1;
                end
            end
        end
    end
endmodule
