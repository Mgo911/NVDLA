# NPU / 矩阵计算 Verilog 面试手撕题集

> 本题集围绕 **NPU / 脉动阵列 / 矩阵计算** 的高频 RTL 手撕考点设计，按由浅入深、在同一份代码 [Matrix_Core.v](file:///c:/Users/innochipsmedia/Documents/work/AI加速/NVDLA/doc/case/Matrix_Core.v) 上递进迭代的方式编排。

---

## 题目一（简单）：Output-Stationary 脉动阵列 PE 单元

### 1. 题目描述
请用 Verilog 实现一个用于脉动阵列（Systolic Array）的 **Output-Stationary（输出驻留型）有符号 INT8 乘加 PE 单元**。

### 2. 端口定义
```verilog
module Matrix_Core #(
    parameter i_width = 8,
    parameter o_width = 32
) (
    input  wire                       clk,
    input  wire                       rst_n,      // 异步低电平复位

    // 上游数据输入
    input  wire                       in_valid,   // 输入数据有效
    input  wire                       in_last,    // 为 1 表示本组点积的最后一拍
    input  wire signed [i_width-1:0]  a_in,       // 左边输入的特征图/矩阵A元素
    input  wire signed [i_width-1:0]  b_in,       // 上边输入的权重/矩阵B元素

    // 向右 / 向下相邻 PE 透传
    output reg                        out_valid,  // 透传给下游 PE 的 valid
    output reg                        out_last,   // 透传给下游 PE 的 last
    output reg  signed [i_width-1:0]  a_out,      // 打一拍传给右边 PE
    output reg  signed [i_width-1:0]  b_out,      // 打一拍传给下边 PE

    // 本 PE 累加结果输出
    output reg                        acc_valid,  // 累加完成输出有效（拉高 1 拍）
    output reg  signed [o_width-1:0]  acc_out     // 32-bit 有符号累加结果
);
```

### 3. 功能与时序要求
1. **数据透传**：每个时钟上升沿，把 `in_valid`、`in_last` 打一拍分别输出到 `out_valid`、`out_last`；当 `in_valid == 1` 时，将 `a_in`、`b_in` 打一拍输出到 `a_out`、`b_out`。
2. **有符号乘加累加**：当 `in_valid == 1` 时，计算 `a_in * b_in`（有符号乘法），并累加到内部 32-bit 累加寄存器 `reg_acc` 中。
3. **完成输出与无气泡清零**：
   - 当 `in_valid && in_last` 同时为 `1` 时，表示本轮点积结束：
   - 下一拍 `acc_valid` 拉高 **1 拍**，且 `acc_out` 输出**包含本拍乘积在内的完整累加和**；
   - **同时**内部累加器 `reg_acc` 必须清零，使得下一拍紧接着输入下一组点积的第一个数据时，不会带上一次的残留值（支持背靠背无缝输入）。
4. **复位**：异步低电平有效，所有输出和内部寄存器需有确定初值。

### 4. 核心面试考察点
- **有符号运算**：`a_in`、`b_in`、`acc_out` 必须声明 `signed`（或使用 `$signed()`），否则 `*` 会综合成无符号乘法。
- **防 Latch 与防组合环路**：组合逻辑里不能只写 `if` 不写 `else`，且累加器 `reg_acc` 必须是时序寄存器，绝对不能在 `always @(*)` 中出现 `w_acc = w_acc + r_m` 的组合逻辑自环。
- **内部累加器与输出分离**：必须将 `reg_acc`（内部累加）与 `acc_out`（输出锁存）分开，才能在 `in_last` 拍同时完成“锁存输出完整和”与“清零 `reg_acc` 迎接下一组”。
- **`acc_valid` 单拍脉冲**：在 `in_valid == 0` 的空闲拍需确保 `acc_valid` 拉低，避免一直卡在高电平。

---

## 题目二（中等）：给 `Matrix_Core` 增加全流水线 `valid / ready` 反压（含 Skid Buffer）

### 1. 题目背景
在真实 NPU 中，如果下游 PE 或后端累加/写回模块（如 `SDP`）来不及接收而拉低 `ready`，本级不能丢数据，也不能把上一拍刚算完的 `acc_out` 冲掉，同时还要把反压传递回上游。

### 2. 端口修改（在题目一基础上新增 3 个握手信号）
```verilog
    // 上游输入（新增 in_ready）
    input  wire                       in_valid,
    output wire                       in_ready,   // 新增：本模块准备好接收输入
    input  wire                       in_last,
    input  wire signed [i_width-1:0]  a_in,
    input  wire signed [i_width-1:0]  b_in,

    // 向右 / 向下相邻 PE 透传（新增 out_ready）
    output reg                        out_valid,
    input  wire                       out_ready,  // 新增：下游准备好接收透传数据
    output reg                        out_last,
    output reg  signed [i_width-1:0]  a_out,
    output reg  signed [i_width-1:0]  b_out,

    // 本 PE 累加结果输出（新增 acc_ready）
    output reg                        acc_valid,
    input  wire                       acc_ready,  // 新增：后端准备好接收累加结果
    output reg  signed [o_width-1:0]  acc_out
```

### 3. 功能与时序要求
1. **AXI-Stream 握手规则**：
   - 任何端口只有在 **`valid && ready` 同时为 1** 时，才算完成一次有效传输。
   - 当 `out_valid == 1 && out_ready == 0` 时，`out_valid`、`out_last`、`a_out`、`b_out` 必须**保持原值不变**，直到 `out_ready` 拉高。
   - 当 `acc_valid == 1 && acc_ready == 0` 时，`acc_valid` 和 `acc_out` 必须**保持原值不变**，直到 `acc_ready` 拉高。
   - 只有当 `in_valid && in_ready` 时，内部累加器 `reg_acc` 才能执行一次累加（**不能在反压停顿期间重复累加同一拍数据**）。
2. **两档难度要求**：
   - **基础档（功能完备）**：允许 `in_ready` 使用组合逻辑产生：
     ```verilog
     assign in_ready = (~out_valid | out_ready) && (~acc_valid | acc_ready);
     ```
     注意：当下游接走数据且上游空闲（`in_valid == 0`）时，需在 `else if (out_ready)` / `else if (acc_ready)` 分支中将对应 `valid` 清 `0`，避免下游重复接收。
   - **进阶档（大厂标准：Skid Buffer 切断 `ready` 组合路径）**：
     要求 **`in_ready` 不能有来自 `out_ready` / `acc_ready` 的组合逻辑直通路径**（即 `in_ready` 由寄存器直接输出），且正常无反压时仍保持 **100% 满吞吐（0 气泡，1 拍前向延迟）**。

### 4. 进阶档核心原理（Skid Buffer 两段拼接结构）
- **为什么需要 Skid Buffer**：寄存器输出的 `in_ready` 在下游突然拉低 `ready` 的那一拍来不及变 `0`，上游仍会多送进 1 拍数据；因此必须在入口旁路多准备 **1 个备胎槽位**（`skid_valid` + `skid_last/a/b`）接住这 1 拍“刹车滑行”数据。
- **结构示意**：
  ```text
             ┌──────────┐
       ┌────►│ Skid Buf │────┐ (反压时才暂存 1 拍)
       │     └──────────┘    ▼
    in ┴───────────────────►MUX──► [ 核心乘加 + Output 寄存器 ] ──► out / acc_out
             (正常时直通旁路)
  ```
- **两段拼接实现要点**：
  1. **入口 Skid Buffer**：`assign in_ready = ~skid_valid;`（纯寄存器输出）。正常时（`skid_valid == 0`）输入直通给内部 `pipe_*` 信号；若 `!skid_valid && in_valid && !pipe_ready`，将数据存入 `skid_*` 并置 `skid_valid <= 1'b1`；当 `skid_valid && pipe_ready` 时清 `skid_valid <= 1'b0`。
  2. **核心计算与输出级**：直接沿用基础档逻辑，仅把输入替换为 MUX 选出的 `pipe_valid / pipe_last / pipe_a / pipe_b`，内部握手信号改名为 `pipe_ready = (~out_valid | out_ready) && (~acc_valid | acc_ready)`。

---

## 后续题库规划（待补充）
- **题目三（中等）**：可配置精度（INT8 / INT16）4-to-1 加法树
- **题目四（中等偏难）**：2×2 脉动阵列矩阵乘顶层（Skew 输入对齐与 PE 互联）
- **题目五（进阶）**：3×3 卷积滑窗 Line Buffer
