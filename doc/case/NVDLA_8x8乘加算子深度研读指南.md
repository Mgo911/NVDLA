cong

# NVDLA 8×8 乘加算子（conv_8x8_fc_int16）深度研读与波形调试指南

> 🎯 **研读目标**：以 `conv_8x8_fc_int16` 用例为切入点，通过 **“数学模型 $\to$ 寄存器配置 $\to$ 硬件数据流流动 $\to$ Verdi 波形信号精析”** 四位一体的方法，彻底吃透 NVDLA 从片外访存、乘加阵列、加法树规约到数据后处理的完整 ASIC 硬件流水线，为后续进行 **Depthwise 可重构加法树改造** 打下最坚实的基础。

---

## 目录

- [一、 算子档案：数学本质与计算量剖析](#一-算子档案数学本质与计算量剖析)
- [二、 硬件端到端生命周期六步曲（数据流总览）](#二-硬件端到端生命周期六步曲数据流总览)
- [三、 CSB 寄存器配置全流程解密（input.txn 导读）](#三-csb-寄存器配置全流程解密inputtxn-导读)
- [四、 Verdi 波形核心信号必抓清单（实战调试）](#四-verdi-波形核心信号必抓清单实战调试)
- [五、 RTL 核心源码逐级精读路线](#五-rtl-核心源码逐级精读路线)
- [六、 思考与启发：从 8×8 算子迈向加法树改造](#六-思考与启发从-88-算子迈向加法树改造)

---

## 一、 算子档案：数学本质与计算量剖析

### 1. 为什么叫 `conv_8x8_fc_int16`？

- **输入特征图（Feature Map）**：
  $H_{in} = 8, W_{in} = 8, C_{in} = 32$（高 8、宽 8、输入通道 32），数据类型为 **INT16**（每个数据占 2 字节）。
  - 总输入大小：$8 \times 8 \times 32 \times 2 = 4096\text{ 字节 (4KB)}$，物理地址起始于 `0x80000000`。
- **卷积核权重（Weights）**：
  拥有 16 个卷积核（$C_{out} = 16$），每个卷积核的尺寸为 $8 \times 8 \times 32$。
  - 物理地址起始于 `0x80100000`。
- **输出特征图（Output）**：
  当卷积核尺寸等于输入图像空间尺寸（$8\times 8$）且没有 Padding 时，卷积操作在数学上**完全退化为一个标准的全连接层（Fully Connected / GEMM 矩阵乘）**！
  - 输出尺寸为：$1 \times 1 \times 16$（1 个空间像素，16 个输出通道）。
  - 总输出大小：$1 \times 1 \times 16 \times 2 = 32\text{ 字节 (0x20)}$，物理地址写回至 `0x80400000`。

### 2. 核心计算量

- **总乘加次数（MACs）**：
  $$
  \text{Total MACs} = H_{out} \times W_{out} \times C_{out} \times (K_h \times K_w \times C_{in}) = 1 \times 1 \times 16 \times (8 \times 8 \times 32) = 32,768\text{ 次乘加}
  $$
- NVDLA（Full Config）的 CMAC-A/B 共 16 个 MAC 单元，在 INT16 模式下物理峰值每拍可并发执行 **1024 次乘法**（16 核 × 64 输入通道）。本算子输入通道为 32（占用一半通道），因此每拍并发执行 **512 次有效乘法**，理想无气泡流水线下纯计算仅需：
  $$
  T_{compute} = \frac{32,768}{512} = 64\text{ 个计算时钟周期}
  $$

### 3. DDR 内存布局与访存微架构精析

- **数据格式**：`input_feature_map.dat` 与 `input_weight.dat` 均为 **有符号数（Signed INT16，二进制补码）**；CMAC 乘法器内部采用 **Booth Radix-4 有符号乘法算法**。
- **特征图内存布局（Surface / Line 组织）**：
  - `LINE_STRIDE = 0x100`（256 字节 = 8 像素 × 16 通道 × 2 字节）；
  - `SURF_STRIDE = 0x800`（2048 字节 = 8 行 × 256 字节）；
  - **DDR 512-bit 返回拍结构**：每拍返回 32 组 INT16 数据，对应 **相邻 2 个空间像素的前 16 个通道（$C=0\sim 15$）**，而非 1 个像素的 32 通道！后 16 个通道存放在 Surface 1（地址偏移 `+0x800`）。
  - **CBUF 写入**：CDMA 在片内将读入的数据汇聚拼装为 1024-bit 宽度（64 个 INT16）写入 CBUF。
- **权重内存布局（0x8010_0000 起始）**：
  - 与特征图地址间隔 `0x10_0000`（1MB 空间隔离）；
  - 最内层维度是 **单个卷积核的 16 个输入通道（$C_0 \sim C_{15}$ 或 $C_{16} \sim C_{31}$）**（32 字节原子块）；次内层才是 16 个卷积核（$K_0 \sim K_{15}$）；读请求地址连续线性递增（跨步 `0x100`），每拍 512-bit 返回 **2 个相邻卷积核在相同 $(x, y)$ 位置的前 16 个通道（或后 16 个通道）权重**。

---

## 二、 硬件端到端生命周期六步曲（数据流总览）

运行该算子时，NVDLA 内部硬件经历了以下 6 个严格的时序阶段：

```text
  [阶段 1: 内存灌入]   AXI 虚拟内存加载 input_feature_map.dat 与 input_weight.dat
           │
           ▼
  [阶段 2: 寄存器配置] CSB 依次向 CDMA、CSC、CMAC、CACC、SDP 下发尺寸与地址参数
           │
           ▼
  [阶段 3: 触发启动]   软件向各引擎写入 D_OP_ENABLE_0=1，触发硬件调度互锁状态机
           │
           ▼
  [阶段 4: 计算流水线流动]
       CDMA 读入特征图与权重 ──► 存入 CBUF (Data/Weight Bank 独立切分)
                                     │
                                    CSC 按节拍向 CMAC-A / CMAC-B 广播数据
                                     │
                                    CMAC 执行 16×64 阵列并发乘法操作
                                     │
                                    CACC 16-to-1 加法树规约 + abuf 部分和累加
                                     │
                                    SDP 线性缩放截断，通过 AXI 写回内存
           │
           ▼
  [阶段 5: 中断流水线通知] 硬件状态机依次上报 4 级中断:
       CDMA_DAT_DONE ──► CDMA_WT_DONE ──► CACC_DONE ──► SDP_DONE
           │
           ▼
  [阶段 6: 结果校验] dump_mem 读出 0x80400000 处的 32 字节数据，与 output_feature_map.dat 逐字节比对
```

---

## 三、 CSB 寄存器配置全流程解密（input.txn 导读）

打开 `hw/verif/traces/traceplayer/conv_8x8_fc_int16/input.txn`，你可以清晰地观察到驱动这颗芯片的每一个寄存器动作：

### 1. CDMA（张量 DMA）参数配置（Line 5 ~ 82, 223）

> 💡 **CSB 路由与 `GROUP_0` 乒乓读取机制**：外部激励通过 `csb2cdma_req_pd[62:0]`（`[21:0]` 地址、`[53:22]` 数据、`[54]` 写标志）把参数写入 CDMA 内部的 `u_regfile`（`top.nvdla_top.u_partition_c.u_NV_NVDLA_cdma.u_regfile`）。`S_POINTER_0 = 0` 选中 `GROUP_0`（`u_dual_reg_d0`）后，所有参数经 `dp2reg_consumer = 0` 的 2 选 1 MUX 实时挂在 `u_dc`/`u_wt` 输入端口上，待 `D_OP_ENABLE_0 = 1` 时锁存启动。

- **全局指针与工作模式**：
  - `S_POINTER_0 (0xffff1401)`：`0x0` $\to$ `producer = 0`，选中 **`GROUP_0`（`u_dual_reg_d0`）** 写入参数；
  - `S_ARBITER_0 (0xffff1402)`：`0x3000f` $\to$ 权重与 WMB 仲裁权重（`ARB_WEIGHT=15, ARB_WMB=3`）；
  - `D_MISC_CFG_0 (0xffff1405)`：`0x11001100` $\to$ Direct 直接卷积模式，输入与权重均为 **INT16** 精度，无复用。
- **特征图（Feature Map）搬运参数**：
  - `D_DATAIN_FORMAT_0 (0xffff1406)`：`0x0` $\to$ Feature Data（Pitch Linear 格式）；
  - `D_DATAIN_SIZE_0_0 (0xffff1407)`：`0x70007` $\to$ 输入高宽 $H-1=7, W-1=7$（即 $8\times 8$）；
  - `D_DATAIN_SIZE_1_0 (0xffff1408)`：`0x1f` $\to$ 输入通道 $C-1=31$（即 32 通道）；
  - `D_DAIN_RAM_TYPE_0 (0xffff140b)`：`0x1` $\to$ 从外部 MC（DDR）读取；
  - `D_DAIN_ADDR_HIGH_0_0 / LOW_0_0 (0xffff140c / 140d)`：`0x0` / `0x80000000` $\to$ 特征图 DDR 基地址（注：寄存器内部仅存 `[31:5]` 即右移 5 位后的 27 位值 `0x400_0000`）；
  - `D_LINE_STRIDE_0 (0xffff1410)`：`0x100` $\to$ 行跨步 256 字节；
  - `D_SURF_STRIDE_0 (0xffff1412)`：`0x800` $\to$ 面（Surface）跨步 2048 字节；
  - `D_DAIN_MAP_0 (0xffff1413)`：`0x10001` $\to$ `LINE_PACKED` & `SURF_PACKED`；
  - `D_ENTRY_PER_SLICE_0 (0xffff1418)`：`0x3` $\to$ 每行占用 $3+1=4$ 个 CBUF Entry；
  - *(其余 `D_PIXEL_OFFSET_0`、`D_DAIN_ADDR_*_1_0`、`D_BATCH_NUMBER_0`、`D_BATCH_STRIDE_0`、`D_FETCH_GRAIN_0` 均配为 `0`)*。
- **权重（Weights）搬运参数**：
  - `D_WEIGHT_FORMAT_0 (0xffff141a)`：`0x0` $\to$ 未压缩权重（Uncompressed）；
  - `D_WEIGHT_SIZE_0_0 (0xffff141b)`：`0xfff` $\to$ 单核字节数减 1（$4096 - 1 = \text{0xfff}$）；
  - `D_WEIGHT_SIZE_1_0 (0xffff141c)`：`0xf` $\to$ 卷积核数量 $K-1=15$（16 个卷积核）；
  - `D_WEIGHT_RAM_TYPE_0 (0xffff141d)`：`0x1` $\to$ 从外部 MC（DDR）读取；
  - `D_WEIGHT_ADDR_HIGH_0 / LOW_0 (0xffff141e / 141f)`：`0x0` / `0x80100000` $\to$ 权重 DDR 基地址（寄存器内部右移 5 位存为 `0x400_8000`）；
  - `D_WEIGHT_BYTES_0 (0xffff1420)`：`0x10000` $\to$ 权重总字节数（64 KB）；
  - *(压缩权重相关 `D_WGS_ADDR_*`、`D_WMB_BYTES_0` 均配为 `0`)*。
- **CBUF 分区与预处理**：
  - `D_BANK_0 (0xffff142f)`：`0x20001`（`N-1` 编码）$\to$ 为数据划拨 $1+1=2$ 个 CBUF Bank（Bank 0\~1，可用范围 `0~511`，本算子实际仅用 `0~31` 共 32 个地址），为权重划拨 $2+1=3$ 个 Bank（Bank 2\~4，从地址 `512` 起始）；
  - `D_MEAN_FORMAT_0` / `D_CVT_CFG_0` / `D_CONV_STRIDE_0` / `D_ZERO_PADDING_0` / `D_CYA_0`（`0x1426 ~ 0x143a`）：全配为 `0`（不减均值、不做 CVT 缩放、无 Padding、步长 1）。
- **启动使能**：
  - `D_OP_ENABLE_0 (0xffff1404)`（Line 223）：写入 `0x1` $\to$ 触发 `reg2dp_op_en` 拉高，正式启动 CDMA 搬运。

### 2. CSC（卷积序列发生器）配置（Line 83 ~ 124, 221）

> 💡 **与 CDMA 的核心区别**：CSC 同样使用 `u_regfile`（`top.nvdla_top.u_partition_c.u_NV_NVDLA_csc.u_regfile`）与 `GROUP_0`，但 **CSC 只从片上 CBUF 取数**，因此没有 DDR 地址和 Stride 寄存器，取而代之的是卷积核尺寸、输出尺寸、Atomics 等计算调度参数。

- **全局指针与工作模式**：
  - `S_POINTER_0 (0xffff1801)`：`0x0` $\to$ 选中 **`GROUP_0`（`u_dual_reg_d0`）** 写入参数；
  - `D_MISC_CFG_0 (0xffff1803)`：`0x11001100` $\to$ Direct 直接卷积模式，输入与计算精度均为 **INT16**。
- **输入与 CBUF 切片参数（需与 CDMA 严格对齐）**：
  - `D_DATAIN_FORMAT_0 (0xffff1804)`：`0x0` $\to$ Feature Data（Pitch Linear）；
  - `D_DATAIN_SIZE_EXT_0_0 (0xffff1805)`：`0x70007` $\to$ 扩展后输入高宽 $H-1=7, W-1=7$（$8\times 8$）；
  - `D_DATAIN_SIZE_EXT_1_0 (0xffff1806)`：`0x1f` $\to$ 输入通道 $C-1=31$（32 通道）；
  - `D_BATCH_NUMBER_0 (0xffff1807)`：`0x0` $\to$ Batch = `0 + 1 = 1`；
  - `D_ENTRY_PER_SLICE_0 (0xffff1809)`：`0x3` $\to$ 每行占用 `3 + 1 = 4` 个 CBUF Entry。
- **卷积核与权重参数**：
  - `D_WEIGHT_FORMAT_0 (0xffff180a)`：`0x0` $\to$ 未压缩权重；
  - `D_WEIGHT_SIZE_EXT_0_0 (0xffff180b)`：`0x70007` $\to$ 卷积核空间尺寸 $K_h-1=7, K_w-1=7$（**$8\times 8$**）；
  - `D_WEIGHT_SIZE_EXT_1_0 (0xffff180c)`：`0xf001f` $\to$ 高 16 位为核数 $K-1=\text{0xf}$（16 核），低 16 位为通道数 $C-1=\text{0x1f}$（32 通道）；
  - `D_WEIGHT_BYTES_0 (0xffff180d)`：`0x10000` $\to$ 权重总字节数（64 KB）；
  - `D_WMB_BYTES_0 (0xffff180e)`：`0x0` $\to$ 无压缩掩码。
- **输出尺寸与卷积几何参数**：
  - `D_DATAOUT_SIZE_0_0 (0xffff180f)`：`0x0` $\to$ 输出空间尺寸 $H_{out}-1=0, W_{out}-1=0$（**$1\times 1$**）；
  - `D_DATAOUT_SIZE_1_0 (0xffff1810)`：`0xf` $\to$ 输出通道数 $C_{out}-1=15$（16 通道）；
  - `D_ATOMICS_0 (0xffff1811)`：`0x0` $\to$ 输出原子像素总数减 1（$1\times 1 - 1 = 0$，共 1 个输出像素）；
  - `D_CONV_STRIDE_EXT_0` / `D_DILATION_EXT_0` / `D_ZERO_PADDING_0` / `D_ZERO_PADDING_VALUE_0` / `D_CYA_0`（`0x1813 ~ 0x1819`）：全为 `0`（步长 1、Dilation=1、无 Padding）。
- **CBUF 分区与启动使能**：
  - `D_BANK_0 (0xffff1817)`：`0x20001` $\to$ 与 CDMA 对齐（数据 $1+1=2$ 个 Bank，权重 $2+1=3$ 个 Bank）；
  - `D_OP_ENABLE_0 (0xffff1802)`（Line 221）：写入 `0x1` $\to$ 启动 CSC 序列发生器等待 CBUF 数据就绪并向 CMAC 发射。

### 3. CMAC 阵列与 CACC 累加器配置（Line 125 ~ 154, 215 ~ 220）

- **CMAC-A（`0x1cxx`）与 CMAC-B（`0x20xx`）配置**：
  CMAC 不管内存地址、图像宽高和 Stride（全部由 CSC 调度并随数据流发来 `stripe_st/end` 控制脉冲），因此每个阵列仅需配置 3 个寄存器：

  | 寄存器名 | `CMAC_A` 地址 | `CMAC_B` 地址 | 写入值 | 作用说明 |
  |:---|:---:|:---:|:---:|:---|
  | `S_POINTER_0` | `0xffff1c01` | `0xffff2001` | `0x0` | `producer = 0`，选中各自内部的 **`GROUP_0`** 寄存器组 |
  | `D_MISC_CFG_0` | `0xffff1c03` | `0xffff2003` | `0x1000` | bit `[13:12]=2'b01`（**INT16** 精度），bit `[0]=0`（**Direct** 直接卷积） |
  | `D_OP_ENABLE_0` | `0xffff1c02` | `0xffff2002` | `0x1` | Line 217/219 写入，唤醒并启动 CMAC-A / CMAC-B 阵列 |

- **CACC（`0x24xx`）配置**：
  - `D_DATAOUT_ADDR_0 (0xffff2406)`：写入 DDR 目标地址 `0x80400000`（注：**并非写回 CBUF**；CACC 本身不直连 DDR，内部仅取该地址的 `bit[5]` 判断 32B/64B 奇偶对齐，以重排送往 SDP 的数据顺序，见 `NV_NVDLA_CACC_delivery_ctrl.v` L2534）；
  - `D_DATAOUT_SIZE_0_0 (0xffff2404)`：输出空间尺寸为 $1\times 1$；`D_DATAOUT_SIZE_1_0 (0xffff2405)`：`0xf`（16 通道）。

### 4. SDP（后处理引擎）配置（Line 155 ~ 214）

- **`SDP_RDMA` 辅助读 DMA（`0x28xx`，本用例全部关闭）**：
  - `D_BRDMA_CFG_0 (0x280a)` / `D_NRDMA_CFG_0 (0x2810)` / `D_ERDMA_CFG_0 (0x2816)`：`0x1b` $\to$ 均设为 `DISABLE=YES`（无需从 DDR 读入 Bias/BN/EW 参数）；
  - `D_OP_ENABLE_0 (0x2802)`（Line 213）：`0x0` $\to$ 保持关闭（`disable`）。
- **`SDP` 主引擎（`0x2cxx`）**：
  - **指针与 LUT**：`S_POINTER_0 (0xffff2c01)` = `0x0`（选中 `GROUP_0`）；`S_LUT_* (0x2c02 ~ 2c04)` = `0x0`（未用 LUT 查表）；
  - **输出尺寸与 DDR 回写**：
    - `D_DATA_CUBE_WIDTH_0 / HEIGHT_0 (0x2c0f / 2c10)` = `0x0` / `0x0`（$1\times 1$）；`D_DATA_CUBE_CHANNEL_0 (0x2c11)` = `0xf`（16 通道）；
    - `D_DST_BASE_ADDR_LOW_0 / HIGH_0 (0xffff2c12 / 2c13)` = `0x80400000` / `0x0` $\to$ 最终结果写回 DDR 的物理基地址（4MB 处）；
    - `D_DST_LINE_STRIDE_0 / SURFACE_STRIDE_0 (0x2c14 / 2c15)` = `0x20` / `0x20` $\to$ 行/面跨步 32 字节（$16\times 2\text{B}$）；
    - `D_DST_DMA_CFG_0 (0x2c2d)` = `0x1`（写回外部 `MC`），`D_DST_BATCH_STRIDE_0 (0x2c2e)` = `0x0`。
  - **工作模式与精度**：
    - `D_FEATURE_MODE_CFG_0 (0xffff2c2c)` = `0x1` $\to$ 开启 **`FLYING_MODE=ON`**（卷积与激活融合直通，不落 DDR）、`OUTPUT_DST=MEM`、`WINOGRAD=OFF`、`BATCH=1`；
    - `D_DATA_FORMAT_0 (0x2c2f)` = `0x5` $\to$ `INPUT_DATA=INT16, OUTPUT_DATA=INT16`。
  - **三段式计算与 ReLU 激活（BS / BN / EW）**：
    > 💡 **SDP 三级串联流水线分工**：数据从 CACC 进入 SDP 后依次流过 **`BS → BN → EW`**：
    > 1. **`BS`（Bias & Scale 级，`NV_NVDLA_SDP_CORE_x.v`）**：负责 **加偏置（ALU）$	o$ 乘缩放（MUL）$	o$ ReLU 激活**；
    > 2. **`BN`（Batch Normalization 级）**：负责 **批归一化**；
    > 3. **`EW`（Element-Wise 级，`NV_NVDLA_SDP_CORE_y.v`）**：负责 **逐元素相加/乘（如残差 Shortcut）或 LUT 查表**。
    - `D_DP_BS_CFG_0 (0xffff2c16)` = `0x1a` $\to$ **开启 BS 级并开启 ReLU 激活**（`BS_BYPASS=NO, BS_ALU_BYPASS=YES, BS_MUL_BYPASS=YES, BS_RELU_BYPASS=NO`）；
      - 本用例**没有 Bias 加法与缩放**（`BRDMA` 关闭且 `BS_ALU_BYPASS=YES`、`BS_MUL_BYPASS=YES`），之所以仍开启 BS 级（`BS_BYPASS=NO`），就是为了让数据流进 BS 末尾的 **`X_relu` 单元**；
      - **ReLU 硬件实现**（`hw/cmod/hls/sdp/sdp_x.cpp` L294-322）：硬件并行展开为 **16 路独立的比较选择器**，1 拍处理完 16 个输出通道；每路用补码符号位（`> 0` 判断）控制 2 选 1 MUX，正数直通、负数或 0 截断归零；
      - 配套 `D_DP_BS_ALU_*` (`0x2c17~2c18`)、`D_DP_BS_MUL_*` (`0x2c19~2c1a`) 配为直通系数 1；
    - `D_DP_BN_CFG_0 (0x2c1b)` = `0x1`、`D_DP_EW_CFG_0 (0x2c20)` = `0x1` $\to$ BN 与 EW 子级均旁路（Bypass）。
  - **输出定点缩放与启动使能**：
    - `D_CVT_OFFSET_0 (0x2c30)` = `0x0`、`D_CVT_SCALE_0 (0xffff2c31)` = `0x1`、`D_CVT_SHIFT_0 (0x2c32)` = `0x0` $\to$ 缩放系数 1（无偏移移位，执行 INT16 饱和钳位）；
    - `D_OP_ENABLE_0 (0xffff2c0e)`（Line 211）= `0x1` $\to$ 启动 SDP 等待 CACC 飞流数据。

### 5. 触发与四级中断轮询（Line 213 ~ 240）

```text
write_reg D_OP_ENABLE_0 0x1    # 同时拉高各个引擎的使能
wait
read_reg S_INTR_STATUS_0 ...   # 1. CDMA_DAT_DONE (数据已进 CBUF)
read_reg S_INTR_STATUS_0 ...   # 2. CDMA_WT_DONE  (权重已进 CBUF)
read_reg S_INTR_STATUS_0 ...   # 3. CACC_DONE     (32768次MAC与加法累加结束)
read_reg S_INTR_STATUS_0 ...   # 4. SDP_DONE      (结果已写回 DDR)
dump_mem 0x80400000 0x20 ...   # 比对 32 字节 Golden 结果
```

---

## 四、 Verdi 波形核心信号必抓清单（实战调试）

当在终端通过 `./run_vcs.sh -t conv_8x8_fc_int16 -gui` 调出 Verdi 后，点击 **`Tools -> New Waveform`**，按快捷键 **`g`** 将以下关键信号拉入波形窗口：

### 1. 全局配置与中断信号（掌握算子运行时间）

| 信号路径                                       | 信号名称                              | 观察目的                                               |
| :--------------------------------------------- | :------------------------------------ | :----------------------------------------------------- |
| `top.nvdla_top`                              | `dla_core_clk` / `dla_reset_rstn` | 观察主时钟与复位解复位时序                             |
| `top.nvdla_top`                              | `dla_intr`                          | **核心中断信号**：观察何时刻拉高代表硬件全部算完 |
| `top.nvdla_top.u_partition_c.u_NV_NVDLA_glb` | `intr_status`                       | 观察 4 级中断（CDMA/CACC/SDP）的逐级置位过程           |

### 2. CDMA 数据搬运与 CBUF 写入信号（访存核心）

> ⚠️ **注意真实层级**：在 NVDLA 的物理划分中，`cdma` 与 `cbuf` 均实例化在 **`u_partition_c`** 内部（而不是 `partition_m`）。

| 信号路径                                        | 精确 RTL 信号名称                                                                                                                                                                                                                               | 观察目的                                                                                                                                                                        |
| :---------------------------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `top.nvdla_top.u_partition_c.u_NV_NVDLA_cdma` | **`cdma_dat2mcif_rd_req_valid`**`cdma_dat2mcif_rd_req_readycdma_dat2mcif_rd_req_pd[78:0]`                                                                                                                                             | **特征图读请求握手与命令**：CDMA 向外部 DDR (MCIF) 发起特征图读请求（`_pd[63:0]` 为 64 位物理起始地址，`_pd[78:64]` 为 15 位突发长度 `size`，单位为 32 字节原子块） |
| `top.nvdla_top.u_partition_c.u_NV_NVDLA_cdma` | **`cdma_wt2mcif_rd_req_valid`**`cdma_wt2mcif_rd_req_readycdma_wt2mcif_rd_req_pd[78:0]`                                                                                                                                                | **权重读请求握手与命令**：CDMA 向外部 DDR (MCIF) 发起权重读请求（`_pd[63:0]` 为 64 位物理起始地址，`_pd[78:64]` 为 15 位突发长度 `size`，单位为 32 字节原子块）     |
| `top.nvdla_top.u_partition_c.u_NV_NVDLA_cdma` | **特征图返回**：**`mcif2cdma_dat_rd_rsp_valid`**`mcif2cdma_dat_rd_rsp_readymcif2cdma_dat_rd_rsp_pd[513:0]`**权重返回**：**`mcif2cdma_wt_rd_rsp_valid`**`mcif2cdma_wt_rd_rsp_readymcif2cdma_wt_rd_rsp_pd[513:0]` | **DDR 数据返回握手与数据**：外部内存将特征图和权重返回给 CDMA 的 valid/ready 握手与数据信号（`_pd[511:0]` 为 512-bit 数据总线，`_pd[513:512]` 为字节掩码 mask）       |
| `top.nvdla_top.u_partition_c.u_NV_NVDLA_cbuf` | **`cdma2buf_dat_wr_en`**`cdma2buf_dat_wr_addr[11:0]cdma2buf_dat_wr_hsel[1:0]``cdma2buf_dat_wr_data[1023:0]`                                                                                                                         | **特征图写 CBUF 缓冲**：CDMA 将读取的特征图按 1024-bit 位宽写入片上 SRAM（单拍写入 64 个 INT16 数，详见下方 2.1 节微架构精析）                                            |
| `top.nvdla_top.u_partition_c.u_NV_NVDLA_cbuf` | **`cdma2buf_wt_wr_en`**`cdma2buf_wt_wr_addr[11:0]cdma2buf_wt_wr_hsel``cdma2buf_wt_wr_data[511:0]`                                                                                                                                   | **权重写 CBUF 缓冲**：CDMA 将读取的权重按 512-bit 位宽写入片上 SRAM                                                                                                       |

### 2.1 特征图微架构精析：从 DDR 读入到 1024-bit 写入 CBUF 详细流程

从外部 DDR 的 512-bit 读入，到片上 CBUF 以 1024-bit 超宽总线落盘，特征图数据经历了 **“DDR 突发接收 $\to$ 片内 SBUF 缓冲 $\to$ CVT 汇聚拼接 $\to$ CBUF 双半体 SRAM 写入”** 四个硬件阶段：

1. **从 DDR 读进来的数据以何种方式进入？**
   - **单拍载荷（Beat）**：外部 MCIF 接口通过 `mcif2cdma_dat_rd_rsp_*` 信号进行 Valid/Ready 流式握手，每拍返回 **512-bit 数据总线（64 字节）**。
   - **INT16 数据组织**：单拍 512 位包含 **32 个 INT16 数据**，它**不是单个像素的 32 个通道**，而是**空间上相邻 2 个像素（如像素 0、1）的前 16 个通道（$C=0\sim 15$）**。
   - **分批突发读取顺序（按行切片 Line/Slice 交替突发推进）**：
     硬件**并不是**等全图 $8\times 8$ 所有 64 个像素的 Surface 0 全部搬完再去搬 Surface 1（否则 CBUF 无法流水计算且拍数严重不符），而是**以“行/切片（Line Grain / Slice）”为粒度，前 16 通道与后 16 通道交替突发读取**：
     - **每行需要 8 拍（共 512 字节）**：
       - **前半波突发（4 拍，Surface 0）**：从当前行 Surface 0 基地址连续突发 4 拍（每拍 2 个像素），读回本行 8 个像素的 **前 16 个通道（$C=0\sim 15$）**；
       - **后半波突发（4 拍，Surface 1）**：跳跃 `+SURF_STRIDE`（`+0x800`），再连续突发 4 拍，读回本行 8 个像素的 **后 16 个通道（$C=16\sim 31$）**；
     - 至此，本行 8 个像素的完整 32 通道已在片内到齐，并写入片上 CBUF；
     - 随后行地址跳跃 `+LINE_STRIDE`（`+0x100`），依次推进下一行；2 个 Surface × 8 行 × 每行 4 拍，全图总共执行 **$16\times 4 = 64$ 拍**（$64\times 64\text{B} = 4096\text{ 字节}$），完成整张特征图的无气泡流水搬移。
2. **片内暂存与汇聚（SBUF & CVT 模块）**：
   - DDR 返回的 512-bit 数据首先打入 CDMA 片内的共享缓冲池 **`u_shared_buffer` (SBUF)**，由 `p0` 和 `p1` 两路 256 位宽端口进行解耦暂存与时钟对齐；
   - 紧接着，格式转换模块 **`NV_NVDLA_CDMA_cvt`** 对数据进行重对齐与拼接。在无 Mean/Scale 缩放的直通模式下，最终在片上 CBUF 中汇聚成 **1024-bit 超宽物理条目**（`cdma2buf_dat_wr_data[1023:0]`），一次性汇聚了 **64 个 INT16 数据**。
   - **这 64 个数据对应的空间像素位置与通道排布如下（与 `NV_NVDLA_csc.cpp` L861-870 读取索引一致）**：
     ```text
      1024-bit CBUF 物理条目 (Entry 0，共 64 个 INT16)
     ┌──────────────────────────────────────────────┬──────────────────────────────────────────────┐
     │        高 512 位 (c1 RAM, 32 个 INT16)        │        低 512 位 (c0 RAM, 32 个 INT16)        │
     │            存放 Pixel 1 的全部 32 通道        │            存放 Pixel 0 的全部 32 通道        │
     ├──────────────────────┬───────────────────────┼──────────────────────┬───────────────────────┤
     │    Pixel 1 的后16通道 │    Pixel 1 的前16通道 │    Pixel 0 的后16通道 │    Pixel 0 的前16通道 │
     │      (C16 ~ C31)     │      (C0 ~ C15)       │      (C16 ~ C31)     │      (C0 ~ C15)       │
     │      [16 个 INT16]    │      [16 个 INT16]    │      [16 个 INT16]    │      [16 个 INT16]    │
     └──────────────────────┴───────────────────────┴──────────────────────┴───────────────────────┘
       └────────────────── 像素 1 的全部 32 通道 ─────────────────┘ └────────────────── 像素 0 的全部 32 通道 ─────────────────┘
     ```
3. **片上 CBUF 双半体（Dual-Column）物理 SRAM 写入机制**：
   - 片上 CBUF 内部每个物理 Bank 在位宽上由两个独立的 512-bit RAM 宏单元组成：**`c0` (低 512 位)** 与 **`c1` (高 512 位)**。
   - 在 `conv_8x8_fc_int16`（`C=32` INT16）的打包模式下，CBUF 内部把**同一个像素的前 16 通道与后 16 通道**连续拼在同一个 512-bit 半体里（`c0` 存 Pixel 0 完整 32 通道，`c1` 存 Pixel 1 完整 32 通道）：
     - 这样后级 CSC 读出数据时，只需根据 `w % 2` 选通 `c0`（索引 `0~31`）或 `c1`（索引 `32~63`），就能**一拍直接取出单个像素完整的 32 个输入通道**送入 CMAC 阵列；
     - 整行 8 个像素（$8\times 32\times 2\text{B} = 512\text{B}$）刚好占用 4 个 CBUF 条目（`ENTRY_PER_SLICE = 3` 即 4 个条目）。

### 2.2 权重微架构精析：权重从 DDR 读回并以 512-bit 写入 CBUF 详细流程

与特征图的 1024-bit CVT 汇聚机制不同，权重在片内的流转经历了 **“DDR 线性突发 $\to$ 专用 WT FIFO 暂存（绕过 SBUF/CVT） $\to$ 512-bit 端口双拍交替组装 CBUF”** 的独特硬件通路：

1. **权重在 DDR 中的数据组织与单拍载荷（Beat）**：

   - **基地址与总容量**：起始物理地址为 `0x8010_0000`（`D_WEIGHT_ADDR_LOW_0`），总字节数为 `0x10000`（64 KB，`D_WEIGHT_BYTES_0`）。
   - **权重规模**：包含 16 个卷积核（$K=0\sim 15$），每个尺寸为 $8\times 8\times 32$（有符号 INT16），全量共 $16 \times 8 \times 8 \times 32 = 32,768$ 个权重（$32768 \times 2\text{B} = 65,536\text{ 字节}$）。
   - **最内层输入通道打包（Channel-First Innermost Packing，与 `NV_NVDLA_csc.cpp` L1170-1182 一致）**：
     在 INT16 精度下，权重在 DDR 内存中排布的最内层维度是 **同一个卷积核在 $(x_k, y_k)$ 空间位置上的 16 个输入通道（$C_0 \sim C_{15}$ 或 $C_{16} \sim C_{31}$）**。每个权重占 2 字节，$16\times 2\text{B} = 32\text{ 字节}$（256 位），恰好构成 1 个**内存原子块（Memory Atomic Unit）**；次内层才是卷积核编号（$K_0 \sim K_{15}$）。
   - **单拍总线载荷（512-bit Beat = 64 字节）**：
     通过 `mcif2cdma_wt_rd_rsp_*` 接口握手返回，每拍包含 **2 个原子块（32 个 INT16 权重）**，即 **2 个相邻卷积核在相同 $(x_k, y_k)$ 位置的 16 个输入通道权重**：
     - 低 256 位：第 $2n$ 个卷积核（如 $K_0$）在 $(x_k, y_k)$ 位置的 16 个输入通道（前 16 通道 $C_0\sim C_{15}$ 或后 16 通道 $C_{16}\sim C_{31}$）；
     - 高 256 位：第 $2n+1$ 个卷积核（如 $K_1$）在 **相同 $(x_k, y_k)$ 位置** 的 16 个输入通道权重。
       （连续 8 拍正好读完 $K_0 \sim K_{15}$ 共 16 个卷积核在同一个 $(x_k, y_k)$ 位置的 16 个输入通道，然后切换到下一个空间位置；全图 $8\times 8$ 个位置的前 16 通道全部读完后，再整体切换到后 16 通道 Surface。）
   - **连续线性突发**：
     CDMA 权重状态机通过 `cdma_wt2mcif_rd_req_*` 发起突发读请求，每次突发 8 个原子块（`dma_rd_req_size = 7` 即 256 字节），在 512 位总线上以 4 拍返回。全量 64KB 权重共执行 **$65536 \div 64 = 1024$ 拍总线传输**。
2. **硬件专有通路：绕过 SBUF & CVT，直通专用 WT FIFO**：

   - **架构对比**：特征图因涉及通道重排与精度调整，必须打入 `u_shared_buffer` (SBUF) 并由 `NV_NVDLA_CDMA_cvt` 进行 1024 位转换；
   - **权重直通**：在未压缩直接模式（Uncompressed Direct Mode，`D_WEIGHT_FORMAT_0 = 0`）下，权重**完全不经过 SBUF 和 CVT**！
   - DDR 返回的 512-bit 数据流直接进入 `NV_NVDLA_CDMA_wt`（`u_wt`）内部的专用 FIFO（`NV_NVDLA_CDMA_WT_fifo`），在此完成跨时钟域解耦与流水缓冲，随后直通 CBUF 写接口。
3. **512-bit 物理写端口与 CBUF 双半体（Dual-Column）交替拼装机制**：

   - **精确写接口**：
     - `cdma2buf_wt_wr_en`：写入使能有效信号；
     - `cdma2buf_wt_wr_addr[11:0]`：CBUF 物理条目地址（Entry Index）；
     - `cdma2buf_wt_wr_hsel`：**1 位半选择信号**（0 选择低半体 `c0`，1 选择高半体 `c1`）；
     - `cdma2buf_wt_wr_data[511:0]`：**512-bit 物理写入数据总线**。
   - **微架构设计巧思（为什么权重写入总线是 512 位？）**：
     - 片上 SRAM 每个物理 Entry 虽然是 1024 位宽（由独立的 `c0` 和 `c1` 两个 512-bit RAM 宏单元构成），但为了优化芯片布线面积与路由拥塞，权重写入通道保持为 512-bit 物理宽度；
     - CDMA 内部通过计数器 `wt_cbuf_wr_idx` 的最低位直接控制 `cdma2buf_wt_wr_hsel`，通过 **两拍交替写入** 填满一个 CBUF Entry：
       - **第 1 拍（偶数拍，`hsel = 0`）**：CBUF 内部使能 `cbuf_p1_wr_lo_en = cdma2buf_wt_wr_en & ~cdma2buf_wt_wr_hsel`，将本拍 512 位（32 个 INT16 权重）写入目标地址 entry 的 **低半体 SRAM（`c0` RAM）**；
       - **第 2 拍（奇数拍，`hsel = 1`）**：CBUF 内部使能 `cbuf_p1_wr_hi_en = cdma2buf_wt_wr_en & cdma2buf_wt_wr_hsel`，将接下来的 512 位（32 个 INT16 权重）写入同一 entry 地址的 **高半体 SRAM（`c1` RAM）**；
       - **地址进位**：高半体写入完成后，`wt_cbuf_wr_idx` 进位，目标 entry 地址 `cdma2buf_wt_wr_addr` 自增 1；
     - 如此每两拍 512 位数据无缝组装为一个 1024 位的 CBUF 物理条目（包含 64 个 INT16 权重 = 4 个卷积核在相同 $(x_k, y_k)$ 位置的 16 通道权重）。
   - **权重写入 CBUF 条目物理排布示意图**：
     ```text
      1024-bit CBUF 物理条目 (Entry 地址由 cdma2buf_wt_wr_addr 指定，共 64 个 INT16 权重)
     ┌──────────────────────────────────────────────┬──────────────────────────────────────────────┐
     │        高 512 位 (c1 RAM, 32 个 INT16)        │        低 512 位 (c0 RAM, 32 个 INT16)        │
     │      由第 2 拍写入 (cdma2buf_wt_wr_hsel = 1)   │      由第 1 拍写入 (cdma2buf_wt_wr_hsel = 0)   │
     ├──────────────────────┬───────────────────────┼──────────────────────┬───────────────────────┤
     │      Kernel 3        │       Kernel 2        │      Kernel 1        │       Kernel 0        │
     │  (同位置 C0~C15)     │   (同位置 C0~C15)     │  (同位置 C0~C15)     │   (同位置 C0~C15)     │
     │  [16 个 INT16, 32B]  │   [16 个 INT16, 32B]  │  [16 个 INT16, 32B]  │   [16 个 INT16, 32B]  │
     └──────────────────────┴───────────────────────┴──────────────────────┴───────────────────────┘
       └──────────────── 第 2 拍 (512-bit) ───────────────┘ └──────────────── 第 1 拍 (512-bit) ───────────────┘
     ```
4. **CBUF Bank 分配与向 CSC 汇报握手（Credit 计数）**：

   - **Bank 分配与实际占用**：寄存器配置 `D_BANK_0 = 0x20001`（`N-1` 编码，见 `NV_NVDLA_CDMA_wt.v` L3111/3117），每个 Bank 包含 **256 个 entry（32KB 容量）**（`CBUF_ENTRY_PER_BANK = 256`）：
     - **特征图区**：划拨 **$1+1=2$ 个 Bank（Bank 0~1，可用地址范围 `0 ~ 511`）**；本算子 4KB 特征图**实际仅占用 `0 ~ 31` 共 32 个 entry**（其余 `32 ~ 511` 空闲未用）；
     - **权重区**：划拨 **$2+1=3$ 个 Bank（Bank 2~4，可用地址范围 `512 ~ 1279`）**；权重从 **CBUF 地址 `512`（`0x200`）** 起始连续写入，64KB 权重**实际占用 `512 ~ 1023` 共 512 个 entry**（其余 `1024 ~ 1279` 空闲未用）；
   - **CSC 就绪通知**：权重写入片上 CBUF 的同时，CDMA 权重引擎通过 **`cdma2sc_wt_updt`** 脉冲，并携带 **`cdma2sc_wt_entries[11:0]`** 和 **`cdma2sc_wt_kernels[13:0]`** 状态总线向后级 CSC 调度器同步进度。CSC 据此确认权重已经在片内就绪，随后启动向 CMAC 阵列的分发发射。

### 2.3 CBUF 全局地址分布与 Bank 划分全景图

在 NVDLA Full Config 硬件配置（`NV_NVDLA_cbuf.v` 与 `NV_NVDLA_csc.h`）下，片上 CBUF 共有 **16 个物理 Bank（Bank 0 ~ Bank 15）**；每个 Bank 由 `column0`（低 512-bit）和 `column1`（高 512-bit）组成，包含 **256 个 1024-bit Entry（32KB）**，总容量 **$16 \times 32\text{KB} = 512\text{KB}$（地址 `0 ~ 4095` / `0x000 ~ 0xFFF`）**。

在 `conv_8x8_fc_int16` 用例（`D_BANK_0 = 0x20001`）下，Bank 划分、可用区间与实际占用如下：

```text
  Entry 地址 (Hex)   Bank 编号     容量     划拨归属 (D_BANK_0=0x20001)     本算子实际占用与数据内容
 ───────────────── ────────── ──────── ────────────────────────────── ─────────────────────────────────────────
  0x000 ~ 0x01F     Bank 0      4 KB   ┌───────────────────────────┐  ██ 特征图实际写入区 (0 ~ 31, 共 32 Entry)
  (    0 ~    31)  (部分使用)          │      特征图划拨区          │     └─ 8行 × 4 Entry/行 (每Entry 2像素×32通道)
 ─────────────────            ──────── │   (Data: 1+1 = 2 Banks)   │  ─────────────────────────────────────────
  0x020 ~ 0x0FF     Bank 0     28 KB   │                           │  ░░ 空闲未使用 (32 ~ 255, 共 224 Entry)
  (   32 ~   255)   (空闲部分)         │  可用范围: 0 ~ 511        │
 ───────────────── ────────── ──────── │  总划拨容量: 64 KB        │  ─────────────────────────────────────────
  0x100 ~ 0x1FF     Bank 1     32 KB   │                           │  ░░ 空闲未使用 (256 ~ 511, 共 256 Entry)
  (  256 ~   511)   (全空闲)           └───────────────────────────┘
 ═════════════════ ══════════ ════════ ══════════════════════════════ ═════════════════════════════════════════
  0x200 ~ 0x2FF     Bank 2     32 KB   ┌───────────────────────────┐  ██ 权重实际写入区·前半 (512 ~ 767, 256 Entry)
  (  512 ~   767)   (全占满)           │       权重划拨区           │     └─ Surface 0 (前16通道 C0~C15 全部权重)
 ───────────────── ────────── ──────── │  (Weight: 2+1 = 3 Banks)  │  ─────────────────────────────────────────
  0x300 ~ 0x3FF     Bank 3     32 KB   │                           │  ██ 权重实际写入区·后半 (768 ~ 1023, 256 Entry)
  (  768 ~  1023)   (全占满)           │  可用范围: 512 ~ 1279     │     └─ Surface 1 (后16通道 C16~C31 全部权重)
 ───────────────── ────────── ──────── │  总划拨容量: 96 KB        │  ─────────────────────────────────────────
  0x400 ~ 0x4FF     Bank 4     32 KB   │                           │  ░░ 空闲未使用 (1024 ~ 1279, 共 256 Entry)
  ( 1024 ~  1279)   (全空闲)           └───────────────────────────┘
 ═════════════════ ══════════ ════════ ══════════════════════════════ ═════════════════════════════════════════
  0x500 ~ 0xEFF     Bank 5~14 320 KB      未分配空闲区 (10 Banks)     ░░ 未被当前算子使用 (1280 ~ 3839)
  ( 1280 ~  3839)
 ───────────────── ────────── ──────── ────────────────────────────── ─────────────────────────────────────────
  0xF00 ~ 0xFFF     Bank 15    32 KB      WMB 专用预留区 (1 Bank)     ░░ 压缩权重掩码专用 (禁止普通数据写 Bank 15)
  ( 3840 ~  4095)                                                        本算子未启用权重压缩，故空闲
```

> 💡 **地址解码规律**：`cbuf_wr_addr[11:0]` 高 4 位 `[11:8]` 直接对应 **Bank 编号（0 ~ 15）**，低 8 位 `[7:0]` 直接对应 **Bank 内行偏移（0 ~ 255）**。例如权重起始地址 `512`（`12'h200`）的高 4 位为 `4'h2`，即直接落在 **Bank 2 的第 0 行**。

### 3. CMAC 乘加阵列输入与输出（核心算力观测点）

> 💡 CMAC 分为 A、B 两个独立单元，分别位于 **`u_partition_ma`** 和 **`u_partition_mb`** 中。

| 信号路径                                         | 精确 RTL 信号名称                                          | 观察目的                                                                                                     |
| :----------------------------------------------- | :--------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------- |
| `top.nvdla_top.u_partition_ma.u_NV_NVDLA_cmac` | `sc2mac_dat_pvldsc2mac_wt_pvld``sc2mac_wt_sel[7:0]`    | **输入握手与选通**：CSC 向 CMAC 送入特征图广播数据与权重点名加载使能（`wt_sel` 为 One-Hot 选通核号） |
| `top.nvdla_top.u_partition_ma.u_NV_NVDLA_cmac` | **`mac2accu_pvld`**                                | **乘法完成指示**：CMAC 算完当前时钟节拍，向后级 CACC 输出有效脉冲                                      |
| `top.nvdla_top.u_partition_ma.u_NV_NVDLA_cmac` | **`mac2accu_data0 ~ data7`**(每个总线 `[175:0]`) | **乘法乘积输出**：CMAC 计算出的多组乘积结果，送往 CACC 加法树                                          |

### 3.1 微架构精析：特征图与权重加载到 MAC 阵列的方式（广播 vs 点名）

在当前 Full Config 代码中，CMAC 物理上由 **2 个 `8 × 64` 阵列**（`CMAC-A` 与 `CMAC-B`）组成：**8 行**对应 8 个 `u_mac` 单元（A + B 合计 **16 行**，并行计算 $K_0 \sim K_{15}$ 共 16 个卷积核）；**64 列**对应每个单元内的 64 个乘法器（`u_mul_0 ~ u_mul_63`）。在 `conv_8x8_fc_int16`（$C_{in}=32$）中，**前 32 列激活计算，后 32 列补 0 门控空闲**。

```text
                                      特征图 64 通道输入总线 (dat_actv_data[1023:0])
                                      ├── 前 32 列 (Ch0~Ch31 激活) ──┼── 后 32 列 (Ch32~Ch63 补0门控) ──┤
                                      ▼      ▼           ▼           ▼           ▼            ▼
                                   u_mul_0 u_mul_1 ... u_mul_31   u_mul_32 ... u_mul_63
 ┌─────────────────────────────┐   ┌──────┬──────┬─────┬────────┬─────────┬─────┬─────────┐
 │ CMAC-A (u_partition_ma)     │   │      │      │     │        │         │     │         │
 │  Row 0 (u_mac_0 → Kernel 0) │   │ [×]──┼─[×]──┼─...─┼─[×]────┼──[0]────┼─...─┼──[0]    │──► CSA树 ──► mac_out_data0
 │  Row 1 (u_mac_1 → Kernel 1) │   │ [×]──┼─[×]──┼─...─┼─[×]────┼──[0]────┼─...─┼──[0]    │──► CSA树 ──► mac_out_data1
 │   ...   (8行 × 64列)        │   │  │   │  │   │     │  │     │         │     │         │
 │  Row 7 (u_mac_7 → Kernel 7) │   │ [×]──┼─[×]──┼─...─┼─[×]────┼──[0]────┼─...─┼──[0]    │──► CSA树 ──► mac_out_data7
 └─────────────────────────────┘   └──────┴──────┴─────┴────────┴─────────┴─────┴─────────┘
 ┌─────────────────────────────┐   ┌──────┬──────┬─────┬────────┬─────────┬─────┬─────────┐
 │ CMAC-B (u_partition_mb)     │   │      │      │     │        │         │     │         │
 │  Row 0 (u_mac_0 → Kernel 8) │   │ [×]──┼─[×]──┼─...─┼─[×]────┼──[0]────┼─...─┼──[0]    │──► CSA树 ──► mac_out_data0
 │  Row 1 (u_mac_1 → Kernel 9) │   │ [×]──┼─[×]──┼─...─┼─[×]────┼──[0]────┼─...─┼──[0]    │──► CSA树 ──► mac_out_data1
 │   ...   (8行 × 64列)        │   │  │   │  │   │     │  │     │         │     │         │
 │  Row 7 (u_mac_7 → Kernel 15)│   │ [×]──┼─[×]──┼─...─┼─[×]────┼──[0]────┼─...─┼──[0]    │──► CSA树 ──► mac_out_data7
 └─────────────────────────────┘   └──────┴──────┴─────┴────────┴─────────┴─────┴─────────┘
                                     ▲
                     每个 [×] = NV_NVDLA_CMAC_CORE_MAC_mul (INT16: 1个16×16乘; INT8: 拆成2个8×8乘)
```

特征图与权重进入这 2 个 `8 × 64` 阵列的方式完全不同：

1. **特征图（Pixel）：广播加载（1 拍全收相同数据）**

   - **`sc2mac_dat_pvld` 单拍语义与总发射次数**：
     - 在本用例（$C_{in}=32$, INT16）中，`sc2mac_dat_pvld` **每拉高一次（1 拍）**，即通过 `sc2mac_dat_data0 ~ data63`（低 512 位）传入 **1 个空间坐标点 `(x, y)` 的全部 32 个 INT16 通道数据**（高 512 位 `data64 ~ data127` 补 0 且 `mask[63:32]=0`）；
     - 整张 $8\times 8$ 特征图累计拉高 **64 次**（每隔 16 拍触发 1 次，配合每轮等待 16 拍的权重加载）。
     - *通用规律*：`sc2mac_dat` 物理位宽为 1024-bit（单拍上限 64 个 INT16 或 128 个 INT8 通道）。当 $C_{in}\le 64$（INT16）时 1 拍即可传完 1 个像素；若 $C_{in}=128$（INT16），则需分 2 拍传完 1 个像素。
   - **跨阵列广播**：在 `NV_NVDLA_CSC_dl.v`（L20595/21877）中，CSC 将同一份特征图数据同时发往 CMAC-A 与 CMAC-B；
   - **跨行同时锁存（Verdi 路径：`u_partition_ma/mb.u_NV_NVDLA_cmac.u_core.u_active`）**：
     在 `NV_NVDLA_CMAC_CORE_active.v`（L30047/31705）中，同一使能信号 `dat_pre_pvld` 同时打开 8 行的激活寄存器 `dat_actv_data_reg0 ~ reg7`，**在同一个时钟周期同时锁存同一份 `dat_pre_data`**。**仅需 1 拍**就把同一个坐标点 `(x, y)` 的 32 个通道同时广播喂给全部 16 行 MAC（不存在从第 0 行逐拍向下“脉动传递”的过程）。
2. **权重（Weight）：One-Hot 点名加载 + Shadow/Active 双缓冲（INT16 需 16 拍顺序写入）**

   - **为什么 A/B 独立，仍需按顺序 16 拍加载？**
     从 `NV_NVDLA_CSC_wl.v`（L10443-10452、L10725/12007）和 `NV_NVDLA_CSC_sg.v`（L7252）可知，CBUF 给 CSC 读权重**只有 1 个 1024-bit 读口**，且 CSC 内部只有**一套**输出数据源总线 `sc2mac_out_data[1023:0]` 同时连向 CMAC-A 和 CMAC-B（靠 `sc2mac_out_sel[15:0]` 区分核号）。因此在 INT16 模式下，必须串行加载 **16 拍**（`wt_cycles = 16`）：
     - **前 8 拍**：`sc2mac_out_sel[7:0]` 依次点亮（`wt_a_pvld=1, wt_b_pvld=0`），将 $K_0 \sim K_7$ 顺序灌入 **CMAC-A** 的 Row 0\~7；
     - **后 8 拍**：`sc2mac_out_sel[15:8]` 依次点亮（`wt_a_pvld=0, wt_b_pvld=1`），将 $K_8 \sim K_{15}$ 顺序灌入 **CMAC-B** 的 Row 0\~7；
     - **波形现象解释**：由于本算子输出只有 $1\times 1$，每算 1 拍特征图就需要换下一组空间坐标的 16 个核权重，因此波形上 **`sc2mac_dat_pvld` 严格每隔 16 拍才触发一次**，这 16 拍就是在等待权重顺序加载完成。
   - **为什么 1024-bit 总线（可放 64 个 INT16）每次只发 1 个核的 32 通道？**
     - **存储 vs 传输的区别**：在 **CBUF 片上存储时**确实是紧凑放满 64 个权重的；但在 **CSC $\to$ CMAC 传输总线上**，高 512 位（`data64 ~ data127`）在硬件连线上死绑了**后 32 列通道乘法器（$C_{32} \sim C_{63}$）**，不能挪给第 2 个卷积核复用；且 A/B 共用同一根 `sc2mac_out_data` 源总线，无法在同一拍向 A 和 B 发送不同的核，因此 $C_{in}=32$ 时每拍只能放 1 个核的 32 通道，高 512 位补 0 空置。
   - **行内一对一填入与双缓冲切换**：
     在每一行内部，该卷积核的 32 个通道权重按通道号**一对一填入**前 32 列乘法器（`u_mul_0` 拿 $C_0$……`u_mul_31` 拿 $C_{31}$）。点名加载先在后台攒进 **Shadow（影子）寄存器（`wtX_sd_data`）**，16 个核全部攒齐后，在 `stripe_st` 到来时一拍统一搬入 **Active（工作）寄存器（`wtX_actv_data`）** 与广播来的特征图同步计算。

```text
               Pixel(x, y) 的 32 通道同时广播给所有 16 行 (仅需 1 拍, 后 32 列门控空闲)
                     Ch0 ~ Ch31 (前 32 列激活)       Ch32 ~ Ch63 (后 32 列门控关断)
                   ┌───────────────────────────────┬─────────────────────────────┐
   CMAC-A Row 0:   │ × Kernel 0 的 (x,y) 32ch 权重 │   0 (未使用，时钟/数据门控) │ ──► 树形求和 ──► CACC[0]
   CMAC-A Row 1:   │ × Kernel 1 的 (x,y) 32ch 权重 │   0                         │ ──► 树形求和 ──► CACC[1]
     ...           │  (前8拍由 wt_a_sel 点名加载)  │             ...             │
   CMAC-A Row 7:   │ × Kernel 7 的 (x,y) 32ch 权重 │   0                         │ ──► 树形求和 ──► CACC[7]
  ─────────────────┼───────────────────────────────┼─────────────────────────────┤
   CMAC-B Row 0:   │ × Kernel 8 的 (x,y) 32ch 权重 │   0                         │ ──► 树形求和 ──► CACC[8]
     ...           │  (后8拍由 wt_b_sel 点名加载)  │             ...             │
   CMAC-B Row 7:   │ × Kernel 15 的(x,y) 32ch 权重 │   0                         │ ──► 树形求和 ──► CACC[15]
                   └───────────────────────────────┴─────────────────────────────┘
```

| 对比维度                  | 特征图：**广播加载**                 | 权重：**点名加载（One-Hot 选通）**                  |
| :------------------------ | :----------------------------------------- | :-------------------------------------------------------- |
| **加载耗时**        | **1 拍完成**                         | **INT16 需 16 拍顺序完成**（前 8 拍 A，后 8 拍 B）  |
| **16 行收到的内容** | **完全相同**（同一坐标点的 32 通道） | **各不相同**（对应 $K_0 \sim K_{15}$ 共 16 个核） |
| **硬件寄存器**      | 直接打入 Active 寄存器即来即算             | 先分 16 拍进 Shadow 寄存器，攒齐后统一切换进 Active       |

### 3.2 微架构精析：CMAC 行内 5 级 CSA 压缩加法树与 3 级流水线

在每个卷积核行（`u_mac_x`）内部，64 个乘法器算完通道乘积后，**当场就在 `NV_NVDLA_CMAC_CORE_mac.v` 内部通过加法树把当前坐标点的 32 个有效通道加成一个结果**，再送往 CACC。

1. **为什么 64 个乘法器会产生 128 个中间结果？（Carry-Save 优化）**

   - 从 `NV_NVDLA_CMAC_CORE_MAC_mul.v`（L41-42）可以看到，每个乘法器 `u_mul` 都输出两个 32-bit 端口：`res_a`（Sum 和向量）与 `res_b`（Carry 进位向量）；
   - 为了砍掉 64 个乘法器末端的高延迟进位链，硬件不先做合并，而是直接把 $64\times 2 = 128$ 个临时向量送入后级 `NV_DW02_tree` 无进位压缩树中统一归约，直到全树最末端才做唯一一次进位相加。
   - **为什么 Level 0 把每 4 个相邻乘法器的 `(Sum, Carry)` 混在一起（4 Sum + 4 Carry），而不是把 64 个 Sum 和 64 个 Carry 分开？**
     - **物理布局布线无交叉**：`sum` 和 `carry` 是同一个 `u_mul` 紧挨着同时吐出的一对输出（见 `NV_NVDLA_CMAC_CORE_mac.v` L4714 `pp_in_l0n00`）。相邻 4 个乘法器的 4 对 `(Sum, Carry)` 就近直连进旁边的 `u_tree_l0n00`，走线极短；若强行把 64 个 `sum` 和 64 个 `carry` 拆成两堆，交错线束必须跨越整个阵列互相穿插，会在版图上制造大量**布线交叉（Routing Crossovers）、拥塞与长线延时**；
     - **通道边界干净**：成对绑进同一棵子树后，每棵子树完整代表连续 4 个通道的部分和，既方便后 32 通道零输入时整棵子树门控静默，也方便 Winograd 模式按通道组干净切分。
2. **5 级树形压缩归约与 3 级流水线划分**（对照 `NV_NVDLA_CMAC_CORE_mac.v` L4935-10386）：

```text
  64 个乘法器 (u_mul_0 ~ 63)  ──► 吐出 128 个 Carry-Save 临时向量
       │
  [Level 0] u_tree_l0n00 ~ 15 (16 棵 8-to-2 树)   : 128 ──► 32   ──► 【第 1 级流水 pp_pvld_d1】
       │
  [Level 1] u_tree_l1n0  ~ 7  ( 8 棵 4-to-2 树)   :  32 ──► 16
       │
  [Level 2] u_tree_l2n0  ~ 3  ( 4 棵 4-to-2 树)   :  16 ──►  8   ──► 【第 2 级流水 pp_pvld_d2】
       │                                          *(注: l2n4~7 仅用于 Winograd 模式)*
  [Level 3] u_tree_l3n0  ~ 1  ( 2 棵 4-to-2 树)   :   8 ──►  4
       │
  [Level 4] u_tree_l4n0       ( 1 棵 6-to-2 树)   :   4 (+2符号补偿) ──► 2
       │
  [末端CPA] 普通进位加法器 (行 10386 前后)          :   2 ──►  1   ──► 【第 3 级流水 pp_pvld_d3】
       │
       ▼
  mac_out_data[43:0] (单核单拍 32 通道内积之和，16 核同步送入 CACC)
```

- **行内乘法与加法树关键观测信号**（位于 `top.nvdla_top.u_partition_ma/mb.u_NV_NVDLA_cmac.u_core.u_mac_0 ~ 7`）：
  - `res_a[31:0]` / `res_b[31:0]`：64 个 `u_mul` 各自吐出的 Carry-Save Sum/Carry 对（共 128 个临时向量）；
  - `pp_pvld_d1[16:0]`、`pp_pvld_d2[4:0]`、`pp_pvld_d3[1:0]`：5 级 CSA 加法树的流水有效脉冲（拆成多 bit 是 ASIC 综合**寄存器复制打散扇出**技巧，最高位留 1 bit 向下传递；且 `d2` 到 `d3` 为**纯组合直连**，同拍拉高，第 3 拍触发器打在出口 `mac_out_pvld` 上）；
  - `pp_out_l4n0_0_d3` / `pp_out_l4n0_1_d3`：Level 4 压缩后剩余的最后 1 对 Sum/Carry；
  - `sop_0[37:0]` / `mac_out_data[175:0]`：末端相加合并后的单核 32 通道累加和。

- **两个 Core 输出的精确 `valid` 与 `data` 信号清单**（在 `NV_NVDLA_cmac.v` 出口及 `NV_nvdla.v` 顶层互联）：

  | Core 归属 | 对应卷积核 | Valid 与掩码信号 | Data 输出信号（8 组 × 176-bit，INT16 取 `[37:0]`） | Verdi 层级路径 |
  |:---|:---:|:---|:---|:---|
  | **CMAC-A** | $K_0 \sim K_7$ | `mac2accu_pvld`<br>`mac2accu_mask[7:0]` | `mac2accu_data0[175:0]` ~ `mac2accu_data7[175:0]` | `top.nvdla_top.u_partition_ma.u_NV_NVDLA_cmac` |
  | **CMAC-B** | $K_8 \sim K_{15}$ | `mac2accu_pvld`<br>`mac2accu_mask[7:0]` | `mac2accu_data0[175:0]` ~ `mac2accu_data7[175:0]` | `top.nvdla_top.u_partition_mb.u_NV_NVDLA_cmac` |
  | **CACC 入口汇合** | $K_0 \sim K_{15}$ | `mac_a2accu_pvld` / `mac_b2accu_pvld`<br>`mac_a2accu_mask[7:0]` / `mac_b2accu_mask[7:0]` | `mac_a2accu_data0 ~ 7`（A 侧）<br>`mac_b2accu_data0 ~ 7`（B 侧） | `top.nvdla_top.u_partition_a.u_NV_NVDLA_cacc` |

- **176-bit 总线位分布（无 Sum/Carry 之分，已合并为单核通道和）**：
  在 `NV_NVDLA_CMAC_CORE_mac.v`（L10360-10430）末端已通过 `sop_0 = pp_out_l4n0_0_d3 + pp_out_l4n0_1_d3 + pp_sign_patch_0` 完成 Sum 与 Carry 的合并。176-bit 由 4 个 44-bit 槽位组成，在 INT16 普通卷积下：
  - **`[37:0]`（38-bit）**：**真正有效的乘加和 `sop_0[37:0]`**（当前坐标点 32 个输入通道累加后的唯一结果）；
  - **`[43:38]`（6-bit）**：`sop_exp` 固定补 `6'b0`（仅 FP16 存放指数）；
  - **`[175:44]`（高 132-bit）**：`sop_1 ~ sop_3` 全部置 **`0`**（专留给 Winograd 模式输出 4 路并行结果）。

- **波形关键细节：为什么 `mac_a2accu_pvld` 会比 `data0~7` 提前 2 拍拉高？**
  在 `NV_NVDLA_CMAC_core.v`（L1115）中，`out_pvld` 直接取自打了 2 拍的 `in_dat_pvld_d2`，比经过乘法与加法树 3 级流水的 `out_data0~7` **故意提前了 2 拍**。这是因为后级 CACC 的 `abuf`（SRAM）读取本身需要 **2 拍延迟**——`mac_a2accu_pvld` 提前 2 拍到达 CACC 后，触发 `abuf_rd_en` 提前去读历史部分和；2 拍后 `abuf` 读出数据刚好与算完抵达的 `mac_a2accu_data0~7` 在加法器入口**零气泡完美汇合**。

> 💡 **为什么第 1 级只算 1 次 `8-to-2` 就打拍，而第 2/3 级要连算 2 级再打拍？（时序均衡切分）**
> 1 级 `8-to-2` 压缩器内部的组合逻辑深度约等效于 4 级全加器（FA）延迟，而 1 级 `4-to-2` 压缩器仅约 2 级全加器延迟。因此 **1 次 `8-to-2` 的延迟 $\approx$ 2 次 `4-to-2` 串联的延迟**。设计者将 `Level 1+2`、`Level 3+4` 分别合并进第 2、第 3 级流水，使得三级流水的最坏关键路径延迟高度均衡，从而最大化 CMAC 的工作主频。

3. **CMAC 与 CACC 的协同闭环**：
   - **CMAC 负责通道内积求和**：每轮算出 16 个核在当前 `(x, y)` 位置的 32 通道和；
   - **CACC 负责空间 64 点原地累加**：`NV_NVDLA_CACC_calculator` 收到这 16 个通道和后，不再做树形规约，而是与 Assembly Buffer（`abuf[0]`，通过 `abuf_wr_data_0[767:0]` 将 **16 核 × 48-bit** 并排打包存放在同一地址）里的历史部分和做 **“新值 + 旧值”** 原地滚动累加，历经 64 轮后完成全连接输出（$1\times 1\times 16$）并送往 SDP。

### 4. CACC 规约加法树与累加器（王牌微架构核心观察点）

> 💡 位于 **`u_partition_a.u_NV_NVDLA_cacc`** 中，负责把来自 CMAC-A 和 CMAC-B 的乘积进行求和。

| 信号路径                                        | 精确 RTL 信号名称                                                    | 观察目的                                                                 |
| :---------------------------------------------- | :------------------------------------------------------------------- | :----------------------------------------------------------------------- |
| `top.nvdla_top.u_partition_a.u_NV_NVDLA_cacc` | **`mac_a2accu_pvld`****`mac_b2accu_pvld`**           | 接收来自 CMAC-A 和 CMAC-B 乘法阵列的输入有效信号                         |
| `top.nvdla_top.u_partition_a.u_NV_NVDLA_cacc` | **`mac_a2accu_data0 ~ 7`****`mac_b2accu_data0 ~ 7`** | CACC 接收到的待累加原始乘积数据                                          |
| `top.nvdla_top.u_partition_a.u_NV_NVDLA_cacc` | **`accu_ctrl_valid`**                                        | 加法树运算使能有效信号                                                   |
| `top.nvdla_top.u_partition_a.u_NV_NVDLA_cacc` | `abuf_wr_en[7:0]abuf_wr_data_0 ~ 7`                                | **部分和累加锁存**：加法树规约求和后的中间结果写入 Assembly Buffer |

---

## 五、 RTL 核心源码逐级精读路线

建议在 Verdi 中配合源码，按照数据流从前到后的顺序进行精读：

```text
第 1 站: hw/vmod/nvdla/cdma/NV_NVDLA_cdma.v
  └── 理解 CDMA 如何根据 Stride 跨步将 2D/3D 张量搬入片上 CBUF。

第 2 站: hw/vmod/nvdla/csc/NV_NVDLA_csc.v
  └── 理解 CSC 时空调度器如何把 8×8 空间坐标转换为时钟周期的发射序列。

第 3 站: hw/vmod/nvdla/cmac/NV_NVDLA_cmac.v & NV_NVDLA_CMAC_CORE_mac.v
  └── 理解 8×64（双核合计 16×64）MAC 乘法阵列的流水线打拍与门控时钟（ICG）控制。

第 4 站 (最关键): hw/vmod/nvdla/cacc/NV_NVDLA_cacc.v & NV_NVDLA_CACC_calculator.v
  └── 重点研读 u_calculator 内部的加法树实现结构，数一数它从输入到输出一共打了多少拍（Pipeline Latency）。

第 5 站: hw/vmod/nvdla/sdp/NV_NVDLA_sdp.v
  └── 理解 CACC 算完后的高位数据如何通过截断、定点饱和缩放，恢复为标准 INT16 并写回内存。
```

---

## 六、 思考与启发：从 8×8 算子迈向加法树改造

研读完 `conv_8x8_fc_int16` 用例后，请深入思考以下三个问题，这正是通往顶级芯片架构师的核心思考路径：

1. **为什么在 `conv_8x8` 用例中加法树利用率极高？**

   - 因为输入通道有 32 个，CACC 的 16-to-1 加法树在两个周期内满载规约 32 个通道的乘积，所有 16 个加法器输入端全都有真实数据参与运算，利用率 100%。
2. **如果把这个算子换成 MobileNet 的 Depthwise 卷积，会发生什么？**

   - Depthwise 卷积每个卷积核只有 1 个通道（$C_{in}=1$）；
   - 在 16 个乘法器中，只有 1 个乘法器在算当前通道，其余 15 个乘法器全被置 0；
   - 16-to-1 加法树只能把 1 个真实数字与 15 个 0 相加，**整棵加法树的硬件利用率瞬间跌入谷底（仅剩 6.25%）！**
3. **我们的微架构改造突破口在哪里？**

   - 既然 Depthwise 模式下不需要跨 16 个通道做求和，我们为什么不把这棵大树动态打散成 **4 组 4-to-1 小树**，让每一组小树同时去算图像上不同的 4 个像素点？
   - 只要在 `NV_NVDLA_CACC_calculator.v` 中插入两组 MUX，就能以不到 5% 的面积代价，让硬件利用率从 18.75% 翻 4 倍飙升到 75%！
