# anti_park — 反 Park 变换（dq → αβ）

256 MHz 时钟、25 kHz 载波节拍的反 Park 模块。复用仓库软核 `rtl/cordic_sincos.v` 与定点头文件 `rtl/fxp_pkg.vh`，乘法按 DSP48 可推断形式分拍，加减与输出全部打拍。

单独拿到其它 Vivado 工程使用时，见 **[PORTING.md](./PORTING.md)**（必带文件、顶层例化、CORDIC 握手、换 IP/改时钟、检查清单）。

## 模块接口

| 信号 | 方向 | 位宽 | 说明 |
|------|------|------|------|
| `clk_256m_i` | in | 1 | 256 MHz 时钟 |
| `rst_n_i` | in | 1 | 异步低有效复位 |
| `ud_i` | in | signed 32 | d 轴电压 |
| `uq_i` | in | signed 32 | q 轴电压 |
| `theta_i` | in | 32 | 电角度；**低 13 位有效**，`0..8191` ↔ `0..2π`（与 SVPWM / if_drag 一致） |
| `u_alpha_o` | out | signed 32 | α 轴电压（寄存） |
| `u_beta_o` | out | signed 32 | β 轴电压（寄存） |
| `done_o` | out | 1 | 本拍结果有效，**高电平 1 拍** |

算法：

```text
u_alpha = ud * cos(theta) - uq * sin(theta)
u_beta  = ud * sin(theta) + uq * cos(theta)
```

## 定点格式与缩放

与 `rtl/park_ipark.v`、`rtl/cordic_sincos.v` 保持一致：

| 量 | 格式 | 说明 |
|----|------|------|
| `ud_i` / `uq_i` / `u_alpha_o` / `u_beta_o` | signed 32 | 同一电压整数刻度（电流环 / SVPWM 链路） |
| CORDIC `sin` / `cos` | **Q1.31** | 满幅 ≈ `2^31-1` 对应 `+1.0` |
| 中间乘积 | signed 64 | `s32 × Q1.31` |
| 还原 | `>>> 31` + `sat_s64` | `u_* = sat_s64((ud·cos − uq·sin) >>> 31)`，等价浮点 `ud·cos − uq·sin` |

角度送入 CORDIC 前：`cordic_theta = {theta_i[12:0], 19'b0}`  
（1024→45°、2048→90°、4096→180°、6144→270°）。

饱和函数来自头文件 `fxp_pkg.vh` 中的 `sat_s64`。

## 时序

- 内部 `256e6 / 25e3 = 10240` 分频；`cnt == 0` 时锁存 `ud/uq/theta` 并启动 CORDIC。
- CORDIC：16 级迭代 + **3 拍**末级象限流水（见下），`done_o` 与 `sin_o`/`cos_o` 同拍。
- 其后对四次 `s32×Q1.31` 乘法做流水，再 `u_alpha` 减/输出、`u_beta` 加/输出并拉高 `done_o`。
- **每拍组合路径**：一级 16×16 DSP48E1，或一条加减进位链，或纯 mux；输出全部寄存。
- 整段计算远小于一个 40 µs 载波周期（10240 拍）。

### 时序优化说明（opa 乘法链路）

**问题**：初版在 `ST_MUL_*` 一拍内完成 `opa * opb`（32×32 → 64），综合为约 4 个 DSP48 + 加法树，在 256 MHz 下从 `opa_reg` 出发 setup 违例。

**改法**：四路 **16×16** 部分积寄存 → **3 拍**移位累加；换操作数插 `*_LD` 空拍。接口 / Q1.31 / `>>>31`+`sat` 不变。

### 时序优化说明（CORDIC 末级象限修正）

**问题**：OOC 布线后最差路径曾为 `u_cordic/y_r_reg` → `sin_o_reg`（约 13 级逻辑、多级 CARRY4）：末拍在同一拍完成 `y±x_shift` / `x±y_shift`、取负与 `quad` mux。

**改法**（`rtl/cordic_sincos.v`，端口与 Q1.31 不变）：

1. **拍 A**（`stage==15`）：寄存四个加减候选 `y±x_shift`、`x±y_shift`；`busy` 保持。  
2. **拍 B**：四路取负各自打拍。  
3. **拍 C**：纯象限 mux 写 `sin_o`/`cos_o`，**同拍**拉高 `done_o`，然后清 `busy`。

总延迟约 **16+3** 拍（256 MHz 下仍 ≪ 40 µs）。`motor_ctrl_core` 仍用 `start`/`done` 握手，并以 `calc_cnt>=300` 兜底，多 3 拍不影响。

回归：`sim/tb_cordic_sincos.v`、`sim/tb_anti_park.v` 均 **PASS**。

### OOC 实现时序（Vivado 2022.2 / xc7k325tffg900-2）

约束：`create_clock -period 3.906`（`anti_park_ooc.xdc`）。流程：`synth_design -mode out_of_context` → `opt/place/phys_opt/route`。

| 项 | 结果（CORDIC 流水后） |
|----|----------------------|
| 全局 WNS / TNS（setup） | **+0.312 ns / 0**（**0** failing endpoints） |
| 最差路径 | `opa_reg[5]` → `w_lh/A[5]`（16×16 DSP 入口，logic levels 0，datapath ≈ 0.85 ns） |
| Timing constraints | **Met** |

此前象限末级违例已消除；乘法 DSP 路径仍为最紧但为正裕量。

### 端口命名注意（未改代码）

`anti_park` 例化软核时将 **`clk_256m_i` 接到 `cordic_sincos.clk_100m_i`**：

```verilog
cordic_sincos u_cordic (
    .clk_100m_i(clk_256m_i),  // 端口名沿用历史 100 MHz 命名，实际时钟为 256 MHz
    ...
);
```

这是**命名历史遗留**，不是频率约束；模块行为级对时钟频率无硬编码。综合/约束时请按实际 256 MHz 约束该时钟网络，不要按端口名误判为 100 MHz。

## 依赖文件与提交状态

### 1. `rtl/fxp_pkg.vh`（`include` 头文件）

`anti_park.v` 通过以下语句依赖该头文件（需仿真/综合 include 路径能找到 `rtl/`）：

```verilog
`include "fxp_pkg.vh"
```

| 项 | 内容 |
|----|------|
| 作用 | 提供 `sat_s64` 等定点饱和函数，与 `park_ipark` / `clarke` / `svpwm` 共用 |
| **是否已提交** | **是** |
| `git ls-files` | `rtl/fxp_pkg.vh`（已跟踪） |
| 引入提交 | `36345da`（完整：`36345da08408f9e221cfaafd1e50077ced3566b2`） |
| 提交说明 | *Add the Vivado 2022.2 sensorless current-loop FPGA sources.* |

**漏提交会有什么后果**

- 克隆仅含 `anti_park.v`、缺少 `fxp_pkg.vh` 时：`xvlog` / Vivado 综合在 `` `include "fxp_pkg.vh" `` 处失败（找不到文件或 `sat_s64` 未定义）。
- 本仓库当前分支 **不会** 出现该问题：头文件已在 `36345da` 起随 `rtl/` 入库。

**怎么检查**

```bash
git ls-files rtl/fxp_pkg.vh
# 期望输出一行：rtl/fxp_pkg.vh

git log --oneline --follow -- rtl/fxp_pkg.vh
# 期望可见 36345da ...
```

仿真编译需带 include 目录，例如：`xvlog -i ../rtl ...`

### 2. `rtl/cordic_sincos.v`（行为级软核）

| 项 | 内容 |
|----|------|
| 是否已提交 | 是（同批 `36345da`） |
| 实现类型 | **纯 RTL 行为级迭代 CORDIC**，不是 Xilinx IP 例化 |
| 仓库内 `.xci` / IP | **不存在**（`git ls-files '*.xci'` 与目录检索均为空） |

## CORDIC 方案结论与对比

### 结论：**不需要**例化 Xilinx CORDIC IP

理由：

1. `rtl/cordic_sincos.v` 已是完整 **Sin/Cos** 软核：16 级迭代 + 3 拍末级象限流水，`start_i` 启动，`done_o` 与 `sin_o`/`cos_o` 同拍，输出 Q1.31。
2. 仓库中 **无** `.xci` / CORDIC IP 工程依赖；现有 `motor_ctrl_core` 同样直接例化该软核（100 MHz 域握手不变）。
3. 时序裕量充足：约 **19 拍** @ 256 MHz ≈ **74 ns**，远小于 25 kHz 载波 **40 µs**；OOC 布线 **WNS≈+0.31 ns**。
4. `sim/tb_cordic_sincos.v` / `sim/tb_anti_park.v` 已通过。

因此 **anti_park 保持例化软核即可**；下述 IP 配置仅作可选替换备忘，非当前构建要求。

### 软核 vs CORDIC IP（备选）差异概要

| 维度 | 现有软核 `cordic_sincos` | Xilinx CORDIC v6.0 IP（备选） |
|------|-------------------------|-------------------------------|
| 精度 | 16 次迭代；`tb_cordic_sincos` 容差约 `2^17` 量级 | 可配迭代/舍入，通常可达相近或略优的 LSB 误差 |
| 资源 | LUT/FF 迭代数据通路 + 小表；无 DSP 强制需求 | IP 按架构生成；Parallel 更耗 LUT，Word Serial 更省、延迟更长 |
| 时序 | 256 MHz 下 16 拍延迟已验证功能路径足够 | Parallel + 流水可冲更高 Fmax，但对本设计 25 kHz 无刚需 |
| 集成 | 直接 `include` 源文件，无 `.xci` | 需 Vivado IP 目录、许可证与生成网表，增加仓管成本 |

### 备选：CORDIC v6.0 建议配置（仅当未来改 IP 时参考）

若改为 Xilinx **CORDIC 6.0**，建议与现有软核语义对齐的配置如下：

| 参数 | 建议值 | 说明 |
|------|--------|------|
| Functional Selection | **Sin and Cos** | 同时出 sin/cos |
| Architectural Configuration | **Word Serial**（省资源）或 **Parallel**（低延迟） | 本应用载波很慢，优先 Word Serial |
| Pipelining Mode | **Maximum**（Parallel）/ 按向导默认（Serial） | 冲 256 MHz 时打开流水 |
| Data Format | **SignedFraction**（Q1.(W-1)） | 对齐现有 Q1.31 |
| Phase Format | **Radians**（缩放相位，全圆映射到输入相位格式） | 需与 `{theta[12:0],19'b0}` 或 IP 相位缩放一致，改 IP 时要重标定 |
| Input Width | **32** | 相位/笛卡尔输入位宽 |
| Output Width | **32** | sin/cos 位宽 |
| Round Mode | **Truncate** 或 **Round Nearest Even** | 软核近似截断；要略优可选 RNE |
| Coarse Rotation | **Enable** | 覆盖四象限（软核用 `theta[31:30]` 象限） |
| Iterations | **16** | 与软核 `stage == 0..15` 一致 |
| Latency | Word Serial ≈ 迭代相关（约十几～数十拍）；Parallel + pipe ≈ 流水级数 | 仍应 ≪ 10240 拍 |

替换 IP 后必须重跑 `sim/tb_anti_park.v`，并核对相位格式是否与 `theta<<19` 一致。

## 仿真命令

在仓库 `sim/` 目录下（Vivado 2022.2 `xvlog`/`xelab`/`xsim` 已在 PATH）：

```bat
xvlog.bat -i ../rtl ../rtl/cordic_sincos.v "../cursor anti-park/anti_park.v" tb_anti_park.v
xelab.bat -debug typical tb_anti_park -s tb_anti_park_sim
xsim.bat tb_anti_park_sim -R
```

期望末尾：`PASS tb_anti_park TOL=200000`。

测试覆盖：`0°/45°/90°/180°/270°` 与正负 `Ud`/`Uq` 组合，对比浮点黄金参考（容差 `TOL=200000`，覆盖 CORDIC Q1.31 误差）。

## 源文件一览

| 文件 | 说明 |
|------|------|
| `anti_park.v` | 本模块 RTL |
| `../rtl/cordic_sincos.v` | 行为级 sin/cos 软核（依赖） |
| `../rtl/fxp_pkg.vh` | 定点饱和头文件（`` `include ``，已提交于 `36345da`） |
| `../sim/tb_anti_park.v` | xsim 测试台 |
