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

### 1. 硬件数据流与总线交互架构图

```text
    ┌────────────────────────────────────────────────────────────────┐
    ▼                                                                ▼
┌───────┐     ┌──────────┐                                      ┌────────┐           ┌───────┐
│       │◄───►│   CDMA   │◄────┐                                │        │           │       │
│       │     └────┬─────┘     │                                │        │           │       │
│       │          │           │                                │        │           │       │
│       │          ▼           │                                │        │           │       │
│       │     ┌──────────┐     │                                │        │           │       │
│       │     │   CBUF   │     │                                │        │           │       │
│       │     └────┬─────┘     │                                │        │           │       │
│       │          │           │                                │        │           │       │
│       │          ▼           │                                │        │           │       │
│       │     ┌──────────┐     │                                │        │           │       │
│       │◄───►│   CSC    │     └───────(cdma_dat / cdma_wt)─────┤        │           │       │
│       │     └────┬─────┘                                      │        │           │       │
│  CSB  │          │                                            │  MCIF  │◄──AXI_R───┤  DDR  │
│       │          ▼                                            │        │           │       │
│       │     ┌──────────┐                                      │        ├───AXI_W──►│       │
│       │◄───►│   CMAC   │                                      │        │           │       │
│       │     └────┬─────┘                                      │        │           │       │
│       │          │                                            │        │           │       │
│       │          ▼                                            │        │           │       │
│       │     ┌──────────┐                                      │        │           │       │
│       │◄───►│   CACC   │     ┌───────(WDMA: out)──────────────►│        │           │       │
│       │     │  (abuf)  │     │  ┌────(RDMA: param/bypass)─────┤        │           │       │
│       │     └────┬─────┘     │  │                             └────────┘           │       │
│       │          │           │  │                                                  │       │
│       │          ▼           │  │                                                  │       │
│       │     ┌──────────┐     │  │                                                  │       │
│       │◄───►│   SDP    ├─────┘  │                                                  │       │
│       │     │          │◄───────┘                                                  │       │
└───────┘     └──────────┘                                                           └───────┘
```

> 📌 **架构图关键细节说明**：
>
> - **控制面（左侧 `CSB`）**：`CBUF` 是纯片上 SRAM 缓冲池，不挂接 `CSB`，其 Data/Weight Bank 划分由 `CDMA` 与 `CSC` 协同配置；`CSB` 对 `MCIF` 的连接用于配置各访存通道的仲裁权重（`reg2dp_rd_weight_*`）。
> - **计算面（中间主干）**：`CMAC` 内部拆分为 **`CMAC_A` 与 `CMAC_B`** 两半并行计算；`CACC` 内部包含部分和累加缓冲 **`abuf`**，用于暂存并累加跨周期的部分和结果。流控方面：`CDMA <-> CSC` 之间通过双向 Credit 协同（`cdma2sc_*_updt` / `sc2cdma_*_updt`），`CACC -> CSC` 之间通过反向 Credit（`accu2sc_credit_vld/size`）防止写爆 `abuf`，`CACC -> SDP` 之间采用标准 `valid/ready` 握手（本图聚焦主数据流向，省略流控虚线）。
> - **访存面（右侧 `MCIF <-> DDR`）**：`CDMA` 经 `MCIF` 仅做只读搬运（分特征图 `cdma_dat` 与权重 `cdma_wt` 两路）；`SDP` 支持经 `MCIF` 双向访存（`WDMA` 写回输出特征图；`RDMA` 用于读取 Bias/BN/EW 参数或第二路特征图，本例 `conv_8x8_fc_int16` 中 `SDP_RDMA` 关闭）。

### 2. 端到端六步曲时序流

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

> 💡 **阶段 2 与阶段 3 的硬件配合细节（配置挂起与逆流使能机制）**：
>
> 1. **先全量下发参数，使能前不会执行**：在 `CDMA` 真正开始读数据前，CSB 必须先把 `CDMA`、`CSC`、`CMAC`、`CACC`、`SDP` 的参数全部写入各自的寄存器组（如 `d0`）。此时若 `dp2reg_consumer=0`，`d0` 参数线虽已通过 2 选 1 MUX 挂在模块输入端口外，但只要 `D_OP_ENABLE_0=0`（门控时钟 `slcg_op_en` 关闭），各模块状态机就不会采样或执行这些参数；若是双缓冲乒乓流水，写入备用组 `d1` 的参数更是要等上一层 `dp2reg_done=1` 翻转 `dp2reg_consumer` 后才会切到端口上。
> 2. **逆数据流依次使能（下游先就绪，上游后放水）**：阶段 3 写入 `D_OP_ENABLE_0=1` 时必须**从下游往上游逆向开启**——先开 `SDP` $\to$ `CACC` $\to$ `CMAC_A/B` $\to$ `CSC` $\to$ 最后开启最上游的 `CDMA`（见 `input.txn` L211~L224）。这样可确保下游接收与写回通路全部进入就绪状态后，`CDMA` 才向 DDR 发出读请求并往 `CBUF` 灌入数据。
> 3. **`OP_ENABLE` 是电平保持信号（非单拍脉冲）**：软件写 `1` 后，内部触发器（如 `NV_NVDLA_CDMA_regfile.v` 中的 `reg2dp_d0_op_en` / `reg2dp_op_en`）会在整个任务期间持续保持高电平 `1`，用于维持模块门控时钟 `slcg_op_en` 开启并硬件锁死当前寄存器组禁止改写；直到任务全部完成、数据通路回传 `dp2reg_done=1` 时，硬件才自动将其清零归位。
> 4. **MCIF 访存汇聚与仲裁权重**：阶段 4 中 `CDMA`（只读）与 `SDP`（读参数/写结果）并不各自直连 `DDR`，而是先汇聚到 **MCIF（Memory Controller Interface，统一访存总线桥）**。MCIF 对内收集 `cdma_dat`、`cdma_wt`、`sdp` 等多路 DMA 请求并做加权仲裁，对外转成 **1 组标准 AXI 主接口**访问 `DDR`（`AXI_W` 写向 DDR，`AXI_R` 从 DDR 读回并按 `rid` 路由回原引擎）。CSB 还可向 MCIF 下发**仲裁权重**（`reg2dp_rd_weight_*`），用于调节多引擎并发抢占 DDR 时的带宽配额。

---

## 三、 CSB 寄存器配置全流程解密（input.txn 导读）

打开 `hw/verif/traces/traceplayer/conv_8x8_fc_int16/input.txn`，你可以清晰地观察到驱动这颗芯片的每一个寄存器动作：

> 💡 **补充说明：什么是“仲裁权重（Arbitration Weight）”？**
> 在阅读下面的 `S_ARBITER_0` 及 `MCIF` 配置时，注意区分**总线仲裁权重**与**神经网络模型权重（`input_weight.dat`）**：
>
> - **MCIF 全局访存仲裁（`NV_NVDLA_mcif.v`）**：因为 NVDLA 对外只有 1 组 AXI 通道连向 DDR，内部却有 `cdma_dat`、`cdma_wt`、`sdp`、`pdp`、`cdp` 等十余路引擎并发抢总线。CSB 配置的 `reg2dp_rd_weight_*` 就是各引擎在 MCIF 里的**带宽配额权重**（类似加权轮询，权重越高，多路同时请求 DDR 时分到的发射机会越多，避免主计算流饿死）。
> - **CDMA 内部仲裁（`S_ARBITER_0`）**：同理，`CDMA` 内部也要协调读特征图、读权重（`ARB_WEIGHT`）与读 WMB（`ARB_WMB`）请求谁先发往 MCIF，其本质也是总线调度配额而非模型参数。

### 1. CDMA（张量 DMA）参数配置（Line 5 ~ 82, 223）

> 💡 **CSB 路由与 `GROUP_0 / GROUP_1` 双缓冲乒乓机制**：
> - **为什么分 `GROUP_0` 和 `GROUP_1`？** NVDLA 将所有算子参数寄存器（`D_*` 前缀，Dual Register）物理复制为两套——`GROUP_0`（`u_dual_reg_d0`）与 `GROUP_1`（`u_dual_reg_d1`），而全局控制寄存器（`S_*` 前缀，Single Register）仅保留 1 套。这样当硬件（`consumer` 指针）正在使用 `GROUP_0` 全速运行当前层时，CPU 可通过 `S_POINTER_0` 将 `producer` 指针切到 `GROUP_1` 提前预填下一层（如激活/池化之后的下一层卷积）参数，实现**“计算与配置并行”**，消除层间切换气泡；
> - **本用例路径**：外部激励通过 `csb2cdma_req_pd[62:0]`（`[21:0]` 地址、`[53:22]` 数据、`[54]` 写标志）写入 CDMA 的 `u_regfile`。因本用例只有单层卷积，`S_POINTER_0 = 0` 仅选中 `GROUP_0`，所有参数经 `dp2reg_consumer = 0` 的 2 选 1 MUX 挂在 `u_dc`/`u_wt` 输入端，待 `D_OP_ENABLE_0 = 1` 时锁存启动。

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
    > 💡 **什么是 `Batch`？它与 `Channel = 32` 有何区别？**
    > - **维度区分**：本用例的 `32` 组 $8\times 8$ 属于**同 1 张图**的 32 个输入通道（$C_{in}=32$，计算时需跨通道相加归约）；而 `Batch`（$N$）代表**有多少张相互独立的输入图**（本例 `Batch=1` 即只有 1 个 $8\times 8\times 32$ 立方体）。
    > - **多 Batch 硬件调度与收益（`NV_NVDLA_CSC_dl.v`）**：若配置 `Batch=4`，4 张图在物理上仍分 4 拍顺序流过 CMAC（不会 1 拍并行算 4 张），但 CSC 通过内部 `batch_cnt` 做**最内层交织**——CMAC 加载好当前 $(x_k, y_k)$ 位置的 16 核权重后保持不动，CSC 连续喂入 Batch 0~3 的同位置像素连算 4 拍再切权重。相比分 4 次执行单 Batch，平均分摊到每张图的 DDR 权重读取量与片内 CMAC 16 拍权重加载开销均摊薄到了 $1/4$（在权重超出 CBUF 容量的超大层中也可避免反复从 DDR 重读权重）。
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

  | 寄存器名          | `CMAC_A` 地址 | `CMAC_B` 地址 |   写入值   | 作用说明                                                                                  |
  | :---------------- | :-------------: | :-------------: | :--------: | :---------------------------------------------------------------------------------------- |
  | `S_POINTER_0`   | `0xffff1c01` | `0xffff2001` |  `0x0`  | `producer = 0`，选中各自内部的 **`GROUP_0`** 寄存器组                           |
  | `D_MISC_CFG_0`  | `0xffff1c03` | `0xffff2003` | `0x1000` | bit `[13:12]=2'b01`（**INT16** 精度），bit `[0]=0`（**Direct** 直接卷积） |
  | `D_OP_ENABLE_0` | `0xffff1c02` | `0xffff2002` |  `0x1`  | Line 217/219 写入，唤醒并启动 CMAC-A / CMAC-B 阵列                                        |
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
    >
    > 1. **`BS`（Bias & Scale 级，`NV_NVDLA_SDP_CORE_x.v`）**：负责 **加偏置（ALU）$\to$ 乘缩放（MUL）$\to$ ReLU 激活**；
    >    - *为什么需要 `BS` 缩放？* 主要服务两大场景：**① Per-Channel 逐通道定点量化校准**（不同卷积核权重量化尺度不同，需在 ReLU 前按通道乘以定点重缩放因子 $M[k]$ 拉齐尺度）；**② 算子融合**（推理期 BatchNorm 可化简为“加偏置 + 乘缩放”，以及 LeakyReLU/PReLU 负数乘斜率 $\alpha$，均可直接融合在片上一次算完，避免额外 DDR 读写）。它与文末 `D_CVT_SCALE_0` 的区别在于：`BS` 缩放支持逐通道不同系数，而 `CVT` 仅做全通道统一的定点输出压缩截断。
    > 2. **`BN`（Batch Normalization 级）**：负责 **批归一化**；
    > 3. **`EW`（Element-Wise 级，`NV_NVDLA_SDP_CORE_y.v`）**：负责 **逐元素相加/乘（如残差 Shortcut）或 LUT 查表**。
    >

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
| `top.nvdla_top.u_partition_c.u_NV_NVDLA_cbuf` | **`cdma2buf_dat_wr_en`**`cdma2buf_dat_wr_addr[11:0]cdma2buf_dat_wr_hsel[1:0]``cdma2buf_dat_wr_data[1023:0]`                                                                                                                           | **特征图写 CBUF 缓冲**：CDMA 将读取的特征图按 1024-bit 位宽写入片上 SRAM（单拍写入 64 个 INT16 数，详见下方 2.1 节微架构精析）                                            |
| `top.nvdla_top.u_partition_c.u_NV_NVDLA_cbuf` | **`cdma2buf_wt_wr_en`**`cdma2buf_wt_wr_addr[11:0]cdma2buf_wt_wr_hsel``cdma2buf_wt_wr_data[511:0]`                                                                                                                                     | **权重写 CBUF 缓冲**：CDMA 将读取的权重按 512-bit 位宽写入片上 SRAM                                                                                                       |

### 2.1 特征图微架构精析：从 DDR 读入到 1024-bit 写入 CBUF 详细流程

从外部 DDR 的 512-bit 读入，到片上 CBUF 以 1024-bit 超宽总线落盘，特征图数据经历了 **“DDR 突发接收 $\to$ 片内 SBUF 缓冲 $\to$ CVT 汇聚拼接 $\to$ CBUF 双半体 SRAM 写入”** 四个硬件阶段：

1. **从 DDR 读进来的数据以何种方式进入？**
   - **单拍载荷（Beat）**：外部 MCIF 接口通过 `mcif2cdma_dat_rd_rsp_*` 信号进行 Valid/Ready 流式握手，每拍返回 **512-bit 数据总线（64 字节）**。
   - **INT16 数据组织**：单拍 512 位包含 **32 个 INT16 数据**，它**不是单个像素的 32 个通道**，而是**空间上相邻 2 个像素（如像素 0、1）的前 16 个通道（$C=0\sim 15$）**。
   - **分批突发读取顺序（按行切片 Line/Slice 交替突发推进）**：
     硬件**并不是**等全图 $8\times 8$ 所有 64 个像素的 Surface 0 全部搬完再去搬 Surface 1（否则 CBUF 无法流水计算且拍数严重不符），而是**以“行/切片（Line Grain / Slice）”为粒度，前 16 通道与后 16 通道交替突发读取**：
     - **每行需要发起 2 次独立突发读请求（每次 `size = 7` 即 8 个 32B 原子块 = 256B，总线各返回 4 拍，合计 8 拍共 512 字节）**：
       - **第 1 次突发（4 拍，Surface 0）**：从当前行 Surface 0 基地址发起突发读请求，连续返回 4 拍（每拍 2 个像素），读回本行 8 个像素的 **前 16 个通道（$C=0\sim 15$）**；
       - **第 2 次突发（4 拍，Surface 1）**：地址跳跃 `+SURF_STRIDE`（`+0x800`）后再发起第 2 次突发读请求，连续返回 4 拍，读回本行 8 个像素的 **后 16 个通道（$C=16\sim 31$）**；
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
   - **双向 Credit 协同机制（防读空 / 防写爆覆盖）**：CBUF 本身是一块纯片上 SRAM 池，没有自带硬件握手流控，因此 `CDMA`（生产者）与 `CSC`（消费者）之间通过按数据流方向划分的**双向 Credit 计数闭环**进行同步（特征图与权重各有独立通道）：
     - **正向 Credit（顺数据流 `CDMA -> CSC`，通知“有货可读”）**：
       - 权重写入片上 CBUF 的同时，CDMA 权重引擎通过 **`cdma2sc_wt_updt`** 脉冲，携带 **`cdma2sc_wt_entries[11:0]`**（新增占用 Entry 数）和 **`cdma2sc_wt_kernels[13:0]`**（新增就绪卷积核数）上报给 CSC（特征图侧同理走 `cdma2sc_dat_updt` + `cdma2sc_dat_slices`）。
       - **CSC 侧维护“当前可读数据量”**（`NV_NVDLA_CSC_sg.v` 中的 `kernels_avl` / `slices_avl`）：收到 `cdma2sc_*_updt` 时累加对应计数，凑够当前计算组所需数量后立即启动从 CBUF 读数并向 CMAC 发射（实现**边搬边算**）；消费释放时再扣减该计数。
     - **反向 Credit（逆数据流 `CSC -> CDMA`，通知“有空位可写”）**：
       - 当 CSC 确认某一批数据已全部读出送往 CMAC 且不再复用时（`NV_NVDLA_CSC_wl.v` / `NV_NVDLA_CSC_sg.v`），拉高 **`sc2cdma_wt_updt`**（特征图侧为 `sc2cdma_dat_updt`）脉冲，将释放掉的 **`sc2cdma_wt_entries[11:0]`** 归还给 CDMA。
       - **CDMA 侧维护“已占用 + 在途预订空间”**（`NV_NVDLA_CDMA_wt.v` 中的 `wt_data_onfly + wt_data_stored + wt_data_avl`）：每发 DDR 读请求则增加 `onfly`，上报 `cdma2sc_wt_updt` 后转入 `wt_data_avl`；收到 `sc2cdma_wt_updt` 后执行 **`wt_data_avl -= sc_wt_entries`** 释放额度。CDMA 每次发读请求前检查“已占用总量 < 软件划拨的 Bank 总容量”，满额即反压暂停搬运，防止覆盖未算完的旧数据。
     - **本用例表现**：`conv_8x8_fc_int16` 划拨的 CBUF 容量（特征图 512 Entry / 权重 768 Entry）大于实际占用（32 / 512 Entry），整层可一次性装入，因此正向 Credit 主要用于触发“边搬边算”流水启动，反向 Credit 不会触发写满反压（仅在算完后释放计数）。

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
| `top.nvdla_top.u_partition_ma.u_NV_NVDLA_cmac` | `sc2mac_dat_pvldsc2mac_wt_pvld``sc2mac_wt_sel[7:0]`      | **输入握手与选通**：CSC 向 CMAC 送入特征图广播数据与权重点名加载使能（`wt_sel` 为 One-Hot 选通核号） |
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

  | Core 归属               |     对应卷积核     | Valid 与掩码信号                                                                         | Data 输出信号（8 组 × 176-bit，INT16 取 `[37:0]`）            | Verdi 层级路径                                   |
  | :---------------------- | :-----------------: | :--------------------------------------------------------------------------------------- | :--------------------------------------------------------------- | :----------------------------------------------- |
  | **CMAC-A**        |  $K_0 \sim K_7$  | `mac2accu_pvldmac2accu_mask[7:0]`                                                      | `mac2accu_data0[175:0]` ~ `mac2accu_data7[175:0]`            | `top.nvdla_top.u_partition_ma.u_NV_NVDLA_cmac` |
  | **CMAC-B**        | $K_8 \sim K_{15}$ | `mac2accu_pvldmac2accu_mask[7:0]`                                                      | `mac2accu_data0[175:0]` ~ `mac2accu_data7[175:0]`            | `top.nvdla_top.u_partition_mb.u_NV_NVDLA_cmac` |
  | **CACC 入口汇合** | $K_0 \sim K_{15}$ | `mac_a2accu_pvld` / `mac_b2accu_pvldmac_a2accu_mask[7:0]` / `mac_b2accu_mask[7:0]` | `mac_a2accu_data0 ~ 7`（A 侧）`mac_b2accu_data0 ~ 7`（B 侧） | `top.nvdla_top.u_partition_a.u_NV_NVDLA_cacc`  |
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

| 信号路径                                        | 精确 RTL 信号名称                                              | 观察目的                                                                 |
| :---------------------------------------------- | :------------------------------------------------------------- | :----------------------------------------------------------------------- |
| `top.nvdla_top.u_partition_a.u_NV_NVDLA_cacc` | **`mac_a2accu_pvld`****`mac_b2accu_pvld`**           | 接收来自 CMAC-A 和 CMAC-B 乘法阵列的输入有效信号                         |
| `top.nvdla_top.u_partition_a.u_NV_NVDLA_cacc` | **`mac_a2accu_data0 ~ 7`****`mac_b2accu_data0 ~ 7`** | CACC 接收到的待累加原始乘积数据                                          |
| `top.nvdla_top.u_partition_a.u_NV_NVDLA_cacc` | **`accu_ctrl_valid`**                                  | 加法树运算使能有效信号                                                   |
| `top.nvdla_top.u_partition_a.u_NV_NVDLA_cacc` | `abuf_wr_en[7:0]abuf_wr_data_0 ~ 7`                          | **部分和累加锁存**：加法树规约求和后的中间结果写入 Assembly Buffer |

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

> 💡 **第 1~4 站源码精读核心机制串讲**：
>
> 1. **CDMA 跨步搬运**：DDR 是线性一维地址，特征图按每 16 通道一个 Surface 存放。`CDMA` 通过 `LINE_STRIDE`（换行）与 `SURF_STRIDE`（换通道面）跳着生成读地址，再把 DDR 返回的 512-bit 数据两拍拼成 1024-bit 写入 `CBUF`。
> 2. **CSC 时空调度（`NV_NVDLA_CSC_sg u_sg`）**：`CMAC` 阵列没有空间坐标概念，因此由 `u_sg` 把 $8\times 8$ 空间坐标展开成 64 拍时钟序列，每拍同步发出 `sg2dl_pvld/pd`（取特征图）与 `sg2wl_pvld/pd`（取权重），确保同一 $(x, y)$ 位置的 32 通道特征图与 16 核权重在同一个时钟周期严丝合缝地送进 `CMAC_A/B`。
> 3. **CMAC 无反压纯流水线 + CACC 跨级 Credit 流控**：
>    - 从 `NV_NVDLA_cmac.v` 端口可见，`CSC -> CMAC -> CACC` 全程只有 `pvld` 没有 `ready` 反压——`CMAC` 内部无缓存、不暂停，只管来一拍算一拍、固定拍数后直接吐给 `CACC`。
>    - 真正有缓冲上限的是 `CACC`（内部用 `abuf` 累加部分和、用后端输出缓存 `dbuf` 暂存算完待送往 `SDP` 的结果）。因此由 `CACC` 跨级向总闸门 `CSC` 归还信用额度（`accu2sc_credit_vld / accu2sc_credit_size`）：`CSC` 内部维护着剩余额度计数器，手里有 credit 才放行序列，确保数据穿过无反压的 `CMAC` 后 `CACC` 一定接得住；若下游 `SDP` 写回堵住，会反压 `CACC -> SDP` 出口，进而减缓 credit 归还，从源头稳住整条计算流水线。
>    - **Credit 粒度与本案例的一拍归还波形**：`NV_NVDLA_CACC_delivery_ctrl.v` 中 `accu2sc_credit_size` 固定为 `3'h1`（表示这次释放了 1 个 `dbuf` 的 512-bit 槽位，即 1 个输出像素的 16 个 32-bit 累加通道），且 `accu2sc_credit_vld <= cacc2sdp_valid & cacc2sdp_ready`。在 `conv_8x8_fc_int16` 用例中，输出只有 $1\times 1$ 共 1 个像素（16 个输出通道在 `abuf` 累加 64 次后打包成 1 个 512-bit 包发给 `SDP`），`CSC` 靠初始额度即可一口气发完全部 64 拍，调度上无需等反馈续发；但在硬件波形上，只要 `CACC -> SDP` 完成这唯一 1 次握手，下一拍 `accu2sc_credit_vld` 仍会例行拉高 1 拍把额度还满，供后续层使用。
> 4. **CMAC 底层乘法算法：多精度 Radix-4 Booth + CSA 融合压缩（`NV_NVDLA_CMAC_CORE_MAC_mul.v`）**：
>    - **部分积减半原理（以 4-bit 补码 $B = -3$ 为例）**：
>      1. **先把 `-3` 的补码按位权展开**：4-bit `-3` 的原码是 `1011`，补码是 **`1101`**（$b_3=1, b_2=1, b_1=0, b_0=1$）。按补码定义展开为：
>         $$B = -8\,b_3 + 4\,b_2 + 2\,b_1 + 1\,b_0 = -8\times 1 + 4\times 1 + 2\times 0 + 1\times 1 = -3$$
>      2. **把展开式拆成 2 组（每组 3-bit）**：利用 $2\,b_1 = 4\,b_1 - 2\,b_1$，并在最右补一个虚拟 $b_{-1}=0$，上述展开式可严格改写为 2 组相加：
>         $$B = \underbrace{(-2\,b_3 + b_2 + b_1)}_{\text{第 1 组}} \cdot 4^1 + \underbrace{(-2\,b_1 + b_0 + b_{-1})}_{\text{第 0 组}} \cdot 4^0$$
>         两边同时乘以 $A$（利用乘法分配律），$A \times B$ 就变形为 $A$ 分别乘以第 1 组和第 0 组：
>         $$A \times B = \underbrace{\big[A \times (-2\,b_3 + b_2 + b_1)\big]}_{\text{只可能是 } 0,\,\pm A,\,\pm 2A} \cdot 4^1 \;+\; \underbrace{\big[A \times (-2\,b_1 + b_0 + b_{-1})\big]}_{\text{只可能是 } 0,\,\pm A,\,\pm 2A} \cdot 4^0$$
>         - **第 1 组**（取 `{b3, b2, b1} = 110`，权重 $4^1=4$）：$-2(1) + 1 + 0 = \mathbf{-1}$；
>         - **第 0 组**（取 `{b1, b0, b_{-1}} = 010`，权重 $4^0=1$）：$-2(0) + 1 + 0 = \mathbf{+1}$；
>         - 两组代回：$(-1)\times 4 + (+1)\times 1 = \mathbf{-3}$，于是 $A\times (-3) = (-1A \ll 2) + (+1A)$。
>    - **`case` 查表生成部分积（`NV_NVDLA_CMAC_CORE_MAC_booth`）**：把上面切出来的 `{b3, b2, b1}`、`{b1, b0, b_{-1}}` 直接送进组合逻辑 `case` 查表，即可映射为 $\{-2, -1, 0, +1, +2\} \times A$：
>      - 承接 `-3` 例子：第 1 组 `{b3, b2, b1} = 110` 命中 `-A`（按位取反 `~A` 并置 `out_inv=1` 留待后级补 `+1`，同时接线上固定左移 2 位对齐）；第 0 组 `{b1, b0, b_{-1}} = 010` 命中 `+A`；
>      - 完整 8 种 `code` 规则：`000/111 -> 0`、`001/010 -> +A`、`011 -> +2A`（左移 1 位）、`101/110 -> -A`（`~A` + `out_inv=1`）、`100 -> -2A`（左移 1 位取反 + `out_inv=1`）。
>    - **通用抽象**：推广到任意偶数位宽 $N$-bit，乘数 $B$ 固定分成 **$N/2$ 组，每组永远只取 3-bit**（例如 4-bit $\to 2$ 组、8-bit $\to 4$ 组、16-bit $\to 8$ 组，每组都是 3-bit）。任意补码 $B$ 都可写成 $B = \sum_{i=0}^{N/2-1} (-2\,b_{2i+1} + b_{2i} + b_{2i-1})\cdot 4^i$，每组系数永远只落在 $\{-2,-1,0,+1,+2\}$ 中；因此 16×16 乘法只需 **8 组**部分积（8×8 只需 **4 组**），数量直接砍半，且天然统一正负数补码乘法。
>    - **多精度切换与 CSA 树压缩**：每个乘法单元内含 `u_booth_0 ~ u_booth_7` 共 8 个 Booth 模块，通过 `is_8bit` 切换工作模式——`is_8bit=1` 时拆成两半并行算 **2 路 8×8**，`is_8bit=0` 时协同算 **1 路 16×16**；生成的所有部分积与 `out_inv` 补偿位直接送入 **CSA（进位保留加法器）压缩树**，一路“只压缩、不走长进位链”，直到末级才做一次快速进位加法输出。
>    - **符号位取反消除扩展（`{~src_data[15], src_data}`）**：为避免把每个 17-bit 部分积的符号位 $s$ 一路复制到高位，硬件利用 $-s\cdot 2^k = \overline{s}\cdot 2^k - 2^k$，只在各部分积最高位放 1 bit 取反符号位 `~s`（连 `0 * src_data` 也输出 `17'h10000`），高位全补 0，留下的固定常数偏置（INT16 为 `32'h55550000`，INT8 为 `32'h55005500`，亦即门控信号 `res_a_gate` 的默认值）待上级树尾一次性减除。以 4-bit $(-3)\times 5 = -15$ 为例（固定偏置 $2^4+2^6=80$）：$P_0'$ 取 `0_1101`（13）、$P_1'$ 左移 2 位取 `0011_0100`（52），树和 $13+52-80 = -15$；若为 $0\times 5$ 则 $16+64-80=0$。
> 5. **CMAC 扩展：FP16 浮点乘加的数学推理与硬件映射（`NV_NVDLA_CMAC_CORE_active.v` & `MAC_exp.v` & `MAC_mul.v`）**：
>    - **1) FP16 的整数尾数表达（补回隐含 `1`）**：以规格化数（$E_{x,i} \neq 0,\, E_{w,i} \neq 0$）为例，10-bit 尾数 $M$ 存的是小数点后的 10 位二进制小数，因此把 $M$ 当无符号整数读出时需乘以 $2^{-10}$（如 `1.5` 的尾数 $M=512$，$1 + 512\times 2^{-10} = 1.5$）：
>      $$x_i = (-1)^{S_{x,i}} \cdot \left(1 + M_{x,i} \cdot 2^{-10}\right) \cdot 2^{E_{x,i} - 15}, \qquad w_i = (-1)^{S_{w,i}} \cdot \left(1 + M_{w,i} \cdot 2^{-10}\right) \cdot 2^{E_{w,i} - 15}$$
>      将括号内乘以 $2^{10}$ 化为整数尾数 $\tilde{M} = 2^{10} + M$（补回隐含 `1`，对应 `NV_NVDLA_CMAC_CORE_active.v` L29213~29215），同时外部乘以 $2^{-10}$ 保持数值不变，并合入指数项（$2^{-10}\cdot 2^{E-15} = 2^{E-25}$）：
>      $$x_i = (-1)^{S_{x,i}} \cdot \underbrace{\left[\left(1 + M_{x,i} \cdot 2^{-10}\right) \cdot 2^{10}\right]}_{\tilde{M}_{x,i} = 2^{10} + M_{x,i}} \cdot \left(2^{-10} \cdot 2^{E_{x,i} - 15}\right) = (-1)^{S_{x,i}} \cdot \tilde{M}_{x,i} \cdot 2^{E_{x,i} - 25}$$
>      同理 $w_i = (-1)^{S_{w,i}} \cdot \tilde{M}_{w,i} \cdot 2^{E_{w,i} - 25}$。
>    - **2) 指数拆分（高 3 位粗指数 + 低 2 位左移进尾数，完成 11-bit $\to$ 16-bit 拓展）**：将 5-bit 指数拆为 $E = 4 E^{\text{hi}} + E^{\text{lo}}$（$E^{\text{hi}}=E[4:2]$，$E^{\text{lo}}=E[1:0]\in\{0,1,2,3\}$），并把低 2 位在乘前左移进尾数（$\widehat{M} = \tilde{M} \cdot 2^{E^{\text{lo}}}$）：
>      - **位宽逐级拓展**：11-bit 有效尾数补前导 `0` 先组成 12-bit `mts_ori[11:0] = {2'b1, M[9:0]}`；左移 `E[1:0]`（最多 3 位，即 $\times 8$）后，有效数据占 14-bit（`bit[13:0]`），连同前导 `0` 形成 15-bit `mts_sft[14:0]`（`bit[14]` 恒为 `0`）；随后在 `active` 输出端由第 16 位暂存符号位 `{S, mts_sft[14:0]}`。
>      $$x_i = (-1)^{S_{x,i}} \cdot \widehat{M}_{x,i} \cdot 2^{4 E_{x,i}^{\text{hi}} - 25}, \qquad w_i = (-1)^{S_{w,i}} \cdot \widehat{M}_{w,i} \cdot 2^{4 E_{w,i}^{\text{hi}} - 25}$$
>    - **3) 单路乘法（第 15 位清零补成 16-bit 无符号正数 + Booth 编码异或变号）**：进入 `MAC_mul.v` 后先用原 `bit[15]` 异或算出乘积符号 $S_i = S_{x,i} \oplus S_{w,i}$（`fp16_sign`），再把送入 Booth 的 `bit[15]` 强制清零（`op_a_cur_dat = {(~cfg_is_fp16_d1[0] & op_a_dat[15]), op_a_dat[14:0]}`），使 16-bit 操作数最高位为 `0`、按无符号正整数相乘。当 $S_i=1$ 时，将 3-bit Booth 编码 `^ 3'b111` 即可使每项系数 $d_k \to -d_k$，直接输出负补码尾数乘积 $P_i = (-1)^{S_i} \cdot (\widehat{M}_{x,i} \cdot \widehat{M}_{w,i})$：
>      $$x_i \cdot w_i = P_i \cdot 2^{4 E_{\text{sum},i}^{\text{hi}} - 50}, \qquad E_{\text{sum},i}^{\text{hi}} = E_{x,i}^{\text{hi}} + E_{w,i}^{\text{hi}}$$
>    - **4) 64 路对阶右移与 CSA 大树求和**：`u_exp` 找出最大粗指数 $E_{\max}^{\text{hi}} = \max_{0\le i\le 63} E_{\text{sum},i}^{\text{hi}}$，并算出每路与最大值的差值 $\Delta E_i = E_{\max}^{\text{hi}} - E_{\text{sum},i}^{\text{hi}} \ge 0$（即源码里的 `exp_sft`）。移项可得：
>      $$E_{\text{sum},i}^{\text{hi}} = E_{\max}^{\text{hi}} - \Delta E_i \quad \Longrightarrow \quad 2^{4 E_{\text{sum},i}^{\text{hi}} - 50} = 2^{-4\Delta E_i} \cdot 2^{4 E_{\max}^{\text{hi}} - 50}$$
>      代回 64 路求和式，把 $P_i \cdot 2^{-4\Delta E_i}$ 写成右移 $P_i \gg 4\Delta E_i$，再将与 $i$ 无关的公共因子 $2^{4 E_{\max}^{\text{hi}} - 50}$ 提到求和号外部：
>      $$\begin{aligned}
>      \sum_{i=0}^{63} x_i \cdot w_i
>      &= \sum_{i=0}^{63} P_i \cdot 2^{4\left(E_{\max}^{\text{hi}} - \Delta E_i\right) - 50} \\
>      &= \sum_{i=0}^{63} \left( P_i \cdot 2^{-4\Delta E_i} \right) \cdot 2^{4 E_{\max}^{\text{hi}} - 50} \\
>      &= \underbrace{\left( \sum_{i=0}^{63} \left(P_i \gg 4\Delta E_i\right) \right)}_{\text{大加法树求和 } \texttt{sop\_0[37:0]}} \cdot 2^{\,\left(4 E_{\max}^{\text{hi}}\right) - 50}
>      \end{aligned}$$
>      其中各部分与硬件的对应关系如下：
>      - **定点求和项**：$\sum_{i=0}^{63}(P_i \gg 4\Delta E_i) \Longleftrightarrow \texttt{sop\_0[37:0]}$（每路乘积右移 `{exp_sft[2:0], 2'b0}` 即 $4\Delta E_i$ 位对齐后，送入与 INT16 共用的大加法树求和）；
>      - **还原后真实指数项**：$4 E_{\max}^{\text{hi}} \Longleftrightarrow \texttt{sop\_exp = \{pp\_exp\_d3, 2'b0\}}$（旁路打拍透传的 `pp_exp_d3` 即粗指数 `exp_max` = $E_{\max}^{\text{hi}}$，在输出端尾部补两个 `0` 即乘以 4，随 `sop_0` 一并送往 `CACC`）；
>      - **全局常数偏置项**：`- 50` 来自两个操作数各自的偏移 `(-15 - 10) × 2 = -50`，是所有通道与周期共有的固定小数点基准，`CMAC`/`CACC` 中间累加无需做减 `50` 运算，待 `CACC` 最终将结果规格化转回 FP16 时再统一按该基准编码即可。
>    - **5) INT16 vs FP16 在 CMAC 中的核心差异小结**：两者复用同一套 Booth + CSA 乘法/求和主体，但 FP16 多了 4 项配套逻辑——① 入口拆出指数与补 `1` 尾数并将第 15 位清零；② 用 `op_a_dat[15] ^ op_b_dat[15]` 算 `fp16_sign` 并经 `code ^ 3'b111` 变号；③ 乘后按 `exp_sft` 右移对阶对齐（INT16 无移位）；④ 传递 `NaN` 标记并使用 `pp_sign_tag` 补偿。

---

## 六、 思考与启发：从 8×8 算子迈向加法树改造

研读完 `conv_8x8_fc_int16` 用例后，请深入思考以下三个问题，这正是通往顶级芯片架构师的核心思考路径：

1. **为什么在 `conv_8x8` 用例中计算与加法树利用率较高？**

   - **跨输入通道规约在 `CMAC` 内一拍完成**：在 Full Config 下，`CMAC` 每个 MAC Cell 内部实际具备 **64 个** 16-bit 并行乘法器（`NV_NVDLA_CMAC_CORE_mac.v` 中的 `u_mul_0 ~ u_mul_63`，对应 `1024-bit` 输入位宽）与 CSA 压缩加法树。本案例输入通道为 32 个，**1 个时钟周期内即可全部并行算完并完成跨通道规约**（占用 64 路中的一半，即 50% 算力，与第一章计算的 512 MACs/cycle 一致）。
   - **跨空间部分和累加在 `CACC` 内并行完成**：`CMAC_A`（8 核）与 `CMAC_B`（8 核）每拍将 **16 个相互独立的输出通道**部分和送入 `CACC`（`NV_NVDLA_CACC_calculator.v`）；`CACC` 并非把这 16 个输出通道加在一起，而是以 **16 路并行累加器**各自独立地与 `abuf` 中的历史部分和相加（在本算子中各累加 64 次），16 核与 16 路累加器全部满载工作。
2. **如果把这个算子换成 MobileNet 的 Depthwise 卷积，会发生什么？**

   - Depthwise 卷积中每个输出通道只依赖 **1 个输入通道（$C_{in}=1$）**，不再需要跨几十个输入通道做求和；
   - 在 `CMAC` 每个 MAC Cell 内部的 64 路（INT16）或 128 路（INT8）输入通道乘法器中，**每拍只有 1 路乘法器在算当前通道**，其余 63 路（或 127 路）乘法器全部被置 0；
   - `CMAC` 内部的跨通道归约加法树只能把 1 个有效乘积与一大堆 0 相加，**硬件利用率瞬间跌入谷底（INT16 下仅 1/64 ≈ 1.56%，INT8 下仅 1/128 ≈ 0.78%）！**
3. **我们的微架构改造突破口在哪里？**

   - **核心方案：可重构 `4 × 16-to-1` 小加法树 + “行内 4 相邻像素 × 纵向 16 通道”映射**
   - **1) `CMAC` 树切分（利用 CSA 压缩树 `l2` 级天然 4 分组截断，改动最小）**：
     - 在 `NV_NVDLA_CMAC_CORE_mac.v` 中，64 个乘法器 `u_mul_0 ~ u_mul_63` 各自输出一对 `(res_a, res_b)`（即 `Sum` 与 `Carry`），共 **128 个待加数**混入同一棵 CSA 压缩树：`l0` 级（`u_tree_l0n00 ~ l0n15`）每 4 个乘法器一组压成 16 组 `(Sum, Carry)`，`l1` 级（`u_tree_l1n0 ~ l1n7`）合并为 8 组，`l2` 级（`u_tree_l2n0 ~ l2n3`）进一步合并为 **4 组 `(Sum, Carry)`**（每组恰好覆盖 16 个乘法器，对应 `0~15`、`16~31`、`32~47`、`48~63`）。
     - 只需在 **`l2` 级输出（4 组、每组 16 乘法器）这一层截断并旁路至 4 个末端 CPA**（其中 1 个复用原末端 CPA，新增 3 个小 CPA 及模式位 `cfg_is_dw` 控制的 MUX），即可在“原生 64 乘法器合 1 的普通卷积”与“**4 组独立 16 乘法器小树**的 Depthwise 卷积”之间无缝切换；
     - 每组 16-to-1 小树使用前 9 个乘法器计算 1 个 $3\times 3$ 卷积窗口，单行有效乘法器达到 $4\times 9 = 36$ 个，整体阵列利用率从 **1.56% 直接飙升到 36/64 = 56.25%（提升 36 倍）**，且完全不破坏原本规整的二叉树布线。
   - **2) 推荐二维映射方式（“行内 4 相邻像素 × 纵向 16 通道”）**：
     - **纵向（16 个 MAC Cell）**：`CMAC_A` + `CMAC_B` 的 16 行依然分别负责 **16 个独立输出通道**（32 通道分 2 批），与 `CACC` 原生 16 通道结构天然对齐；
     - **横向（每行 4 组小树）**：同一行内的 4 组同时计算**同一个通道上水平相邻的 4 个输出像素**。这样不仅**行内 4 组共享同一份 $3\times 3$ 权重**（只需 9 个权重广播即可），而且 4 个水平相邻的 $3\times 3$ 窗口高度重叠，每行每拍只需喂入 **$3\times (4+2) = 18$ 个**输入像素，特征图带宽直接减半。
   - **3) 前端 `CSC` 与后端 `CACC` 协同配套**：
     - **`CSC` 侧**：由于 `CBUF` 按通道打包存储而非按 $3\times 3$ 空间窗口存储，可在 `CSC` 内增设轻量级 **3 行滑窗移位寄存器（Line Buffer）**，流式读入特征图后每滑一拍即零重复读取地拼齐 4 个相邻窗口所需的 18 个像素；
     - **`CACC` 侧**：将每行引出的 4 路结果（共 64 路）送入 `CACC` 对应通道的多像素缓冲槽位（$3\times 3$ 已在 1 拍内加完，无需跨拍部分和累加），随后分拍经 `dbuf` 吐给 `SDP` 写回。
