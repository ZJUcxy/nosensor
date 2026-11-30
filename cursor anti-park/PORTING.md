# 将 anti_park 单独接入独立 Vivado 工程

本文说明：只把本目录的 `anti_park` 拿到**另一个独立 Vivado 工程**（非本仓库工程）时，如何带入文件、如何理解内部已例化的 `cordic_sincos`、端口/握手约定，以及换 IP 或改时钟时要注意什么。  
**不要求修改本仓库 RTL**；下述“改参数”指你在目标工程里自行拷贝后的本地修改。

---

## 1. 必须一起带入的文件与 Vivado 添加方式

### 必带三件套

| 文件（相对本仓库） | 角色 |
|--------------------|------|
| `cursor anti-park/anti_park.v` | 反 Park 顶层模块 |
| `rtl/cordic_sincos.v` | `anti_park` 内部例化的 sin/cos 软核 |
| `rtl/fxp_pkg.vh` | `` `include "fxp_pkg.vh" `` 提供的 `sat_s64` 等定点函数 |

拷贝到目标工程时可改目录名，但三者要能被工程同时找到。

### 在 Vivado 里怎么加

1. **`anti_park.v`、`cordic_sincos.v`**  
   - **Add Sources → Add or create design sources**  
   - 勾选文件，加入 **Design Sources**（不要只加到 simulation-only，除非你只做仿真）。  
   - `cordic_sincos` **必须**作为 design source：综合/实现要解析 `anti_park` 里的例化。

2. **`fxp_pkg.vh`**  
   - **推荐**：不要当“普通 design source 模块”依赖自动 `` `include `` 搜索；应设置  
     **Project Settings → General → Verilog options → Verilog Include Directories**  
     （或综合/仿真的 `include_dirs`）指向 **`fxp_pkg.vh` 所在目录**。  
   - 也可以用 Add Sources 把 `.vh` 加进工程便于版本管理，但**仅 Add 而不设 Include Directories** 时，`` `include "fxp_pkg.vh" `` 仍常失败——以 Include Directories 为准。  
   - 仿真：`xvlog -i <含 fxp_pkg.vh 的目录>`。

### 漏加会报什么错

| 漏掉 | 典型现象 |
|------|----------|
| 漏 `anti_park.v` | 顶层找不到 `anti_park` 模块 / `[Synth 8-439]` module not found |
| 漏 `cordic_sincos.v` | 综合/elaborate：`Module cordic_sincos not found` / 黑盒或链接失败 |
| 漏 `fxp_pkg.vh` 或未设 include 路径 | `` `include "fxp_pkg.vh" `` 失败；或 `sat_s64` undeclared / syntax near `sat_s64` |
| `.vh` 加进 Sources 但未设 Include Dir | 仍可能 `cannot open include file "fxp_pkg.vh"` |

---

## 2. 顶层还要做什么 / 不需要做什么

`anti_park` **内部已经例化了** `cordic_sincos`（见 `anti_park.v` 中 `u_cordic`），并完成：

- 25 kHz 分频节拍与输入锁存  
- `{theta[12:0], 19'b0}` 相位扩展  
- `start_i` / 等待 `done_o`  
- 后续 dq→αβ 乘加与 `done_o` 输出  

因此在目标工程顶层：

| 需要做 | 不需要做 |
|--------|----------|
| 把上述三文件加入工程并设好 include | **再例化一遍** `cordic_sincos` 专供本模块 |
| 例化 **一个** `anti_park`，接 `clk/rst/ud/uq/theta`，用 `u_alpha_o/u_beta_o/done_o` | 在顶层再驱动 CORDIC 的 `start_i`/`theta_i`（除非另有独立用途） |
| 给实际时钟做约束（见命名注意） | 为 anti_park 单独再配一套 CORDIC 握手 |

顶层最小例化示例：

```verilog
anti_park u_anti_park (
    .clk_256m_i (clk_256m),   // 实际系统时钟，见下文改频说明
    .rst_n_i    (rst_n),
    .ud_i       (ud),
    .uq_i       (uq),
    .theta_i    (theta),      // 低 13 位 0..8191
    .u_alpha_o  (u_alpha),
    .u_beta_o   (u_beta),
    .done_o     (anti_park_done)
);
```

---

## 3. `cordic_sincos` 例化模板与端口 / 握手（供理解或旁路复用）

> 仅使用 `anti_park` 时**不必**在顶层写下面这段；它说明软核契约，便于调试或你自己另写调度器时复用。

### 端口说明

| 端口 | 方向 | 说明 |
|------|------|------|
| `clk_100m_i` | in | **端口名是历史命名**；在 `anti_park` 里接的是 **`clk_256m_i`（256 MHz）**。约束按真实频率，勿按名字当成 100 MHz。 |
| `rst_n_i` | in | 异步低有效复位 |
| `theta_i` | in | **全圆 32-bit 相位**：`[31:30]` 象限，`[29:0]` 象限内角。对 0..8191 电角度必须先做成 **`{theta13[12:0], 19'b0}`**，不能把 13-bit 计数直接裸接 |
| `start_i` | in | **单拍脉冲**：仅在 `!busy` 时采样；启动一轮 16 级迭代 |
| `done_o` | out | 迭代结束 **单拍高有效**（约启动后 16 拍量级，另含启动拍） |
| `sin_o` / `cos_o` | out | **Q1.31**，满幅 ≈ `2^31-1` ↔ `+1.0`；在 `done_o` 同拍更新并保持到下次完成 |

### 例化模板（独立复用软核时）

```verilog
wire        cordic_start;   // 你产生的单拍脉冲
wire        cordic_done;
wire signed [31:0] sin_q31, cos_q31;
wire [12:0] theta13;        // 0..8191
wire [31:0] cordic_theta = {theta13, 19'b0};

cordic_sincos u_cordic (
    .clk_100m_i (clk_256m),     // 实际接 256 MHz（或你的系统时钟）
    .rst_n_i    (rst_n),
    .theta_i    (cordic_theta), // 必须是全圆扩展后的相位
    .start_i    (cordic_start),
    .sin_o      (sin_q31),
    .cos_o      (cos_q31),
    .done_o     (cordic_done)
);
```

### start / done 握手时序（重要）

```text
        ____          ______________________________
busy/内部工作   ____/  ~16 拍迭代...               \____

start_i  _/\_                                      _/\_
              ^ 仅空闲时有效；busy 期间再拉高会被忽略

done_o   _______________/\__________________________/\___
                         ^ 单拍；sin/cos 此刻已更新
```

规则：

1. **不能每个时钟都拉高 `start_i`**。软核在 `busy` 时忽略 `start_i`。  
2. 必须等 **`done_o` 拉高（或确认一轮结束）后再发下一次 `start_i`**。  
3. `anti_park` 内部已按“kick 一拍 → wait done → 乘加”实现，顶层只需保证每个载波周期输入稳定即可。

---

## 4. 已有 CORDIC IP，或系统时钟不是 256 MHz 时

> 下列改动发生在**你拷贝出去的工程副本**上；本仓库默认保持软核 + 256 MHz / 25 kHz。

### 4.1 换成目标工程已有的 CORDIC IP

要保证与现有算法契约一致：

| 项 | 要求 |
|----|------|
| 功能 | Sin and Cos |
| 输出 | **Q1.31**（SignedFraction，32-bit，+1.0 ≈ `0x7FFFFFFF`） |
| 相位 | 与 `{theta[12:0],19'b0}` **同一全圆映射**；若 IP 用 radian/缩放相位，必须做标定，否则易整体偏 **90°** 或镜像 |
| 握手 | 用 IP 的 `s_axis`/`m_axis` 或 `ce` 等价实现“启动 → 等结果”，再接到原 `sin_w/cos_w` 使用点 |
| 延迟 | IP latency 可变；只要仍 ≪ 一个载波周期即可 |

替换后务必重跑类似 `tb_anti_park` 的 0/90/180/270° 向量，确认 `Ud>0,Uq=0` 时 0° → α≈Ud、90° → β≈Ud。

### 4.2 系统时钟不是 256 MHz，或载波不是 25 kHz

`anti_park` 内部分频（拷贝后需你本地改）：

```verilog
localparam integer CLK_HZ     = 256_000_000;
localparam integer CARRIER_HZ = 25_000;
localparam integer CLK_DIV    = CLK_HZ / CARRIER_HZ; // 默认 10240
```

| 要改的地方 | 说明 |
|------------|------|
| `CLK_HZ` / `CARRIER_HZ`（或直接改 `CLK_DIV`） | 使 `CLK_DIV = f_clk / f_carrier`（建议整除） |
| `` `ifndef SYNTHESIS `` 里对 `CLK_DIV != 10240` 的检查 | 改频后会 `$error`；本地仿真需改掉或删除该断言 |
| 时序预算 | CORDIC≈16 拍 + 乘加约十余拍，总延迟应 **≪ `CLK_DIV`**；例如 100 MHz / 10 kHz → `CLK_DIV=10000`，16 拍仍远小于周期 |
| 时钟约束 | `create_clock` 用真实 `f_clk`；`clk_100m_i` 名不变，约束网表时钟脚 |
| 测试台 | `sim/tb_anti_park.v` 的 `always #1.953125` 按新周期改；`wait_done` 间隔随载波变；超时时间按比例放大 |

`cordic_sincos` 本身**无**写死 100/256 MHz，只跟时钟拍数有关；改频一般只动 `anti_park` 分频与 TB/约束。

---

## 5. 最小集成检查清单与常见报错对照

### 检查清单

- [ ] Design Sources 含 `anti_park.v` + `cordic_sincos.v`  
- [ ] Include Directories 指向 `fxp_pkg.vh` 所在目录；仿真 `xvlog -i ...`  
- [ ] 顶层**只**例化 `anti_park`，未重复绑一套 CORDIC 给它  
- [ ] `theta_i` 为 0..8191 语义；内部已做 `<<19`，顶层勿再错扩一次  
- [ ] 时钟约束 = 真实频率（256 MHz 或其他）；忽略端口名 `clk_100m_i` 的误导  
- [ ] 复位释放后可见周期性 `done_o`（约每载波一次）  
- [ ] 静态测：`Ud=常数,Uq=0,theta=0` → `u_alpha≈Ud,u_beta≈0`；`theta=2048(90°)` → `u_alpha≈0,u_beta≈Ud`  
- [ ] 若改频/换 IP：更新分频常量、断言、TB，并重做上述角度点检查  

### 常见报错 / 现象对照

| 现象 | 可能原因 | 处理 |
|------|----------|------|
| `cannot open include file "fxp_pkg.vh"` / `sat_s64` 未定义 | Include 路径未设或漏拷 `.vh` | 设置 Verilog Include Directories；确认文件在目录中 |
| `Module cordic_sincos not found` | 未把 `cordic_sincos.v` 加入 Design Sources | Add Sources |
| `sin/cos` 恒 0，`u_alpha/u_beta` 几乎不动 | 未复位释放；或软核从未收到有效 `start`（文件未综合进网表）；或一直复位 | 查 rst、综合层次、ILA 看内部 `cordic_start/done` |
| `done_o` 一直不出 | 时钟未跑；复位粘低；或分频/状态机卡死 | 查时钟、rst；ILA `cnt/st` |
| 顶层自己狂拉 CORDIC `start` 且复用软核 | 未等 `done` 就再 start → 请求被忽略或行为混乱 | 等 `done_o` 后再 start（`anti_park` 用户通常无需碰） |
| 角度整体偏约 **90°** / 轴对调 | 相位标定错误（裸接 13-bit、或 IP 相位格式与 `<<19` 不一致）；或 sin/cos 接反 | 确认 `{theta13,19'b0}`；IP 按全圆重标定；对照 0°/90° 静态向量 |
| 综合当 100 MHz 约束失败或过松 | 按端口名 `clk_100m_i` 写了错误时钟周期 | 按实际 MHz 写 `create_clock` |

---

## 相关文档

- 模块说明、定点、软核 vs IP 备选、仓库内仿真命令：见同目录 [README.md](./README.md)
