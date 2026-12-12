# 双请求端单端口 SRAM 共享控制器

两个请求端（A/B）共享一块 **256×32 位伪单端口（1RW）SRAM**，支持：

- 普通读（`op=00`）：2 拍返回数据
- 普通写（`op=01`）：按字节掩码 `be` 写入，无数据响应
- 原子读-改-写 RMW（`op=10`）：两拍完成——第 1 拍读出旧值，第 2 拍按字节
  掩码合并新值并写回，同时把**旧值**返回给请求端

## 关键机制

| 需求 | 实现 |
|------|------|
| RMW 期间另一端同地址写阻塞 | 原子锁 FSM：授权 RMW 即进入 `LOCKED`，锁内所有授权关闭，写回拍 `unlock` 后才放行 |
| 高频占用下的老化抢占 | 每端独立等待计数器，达到可配置 `age_thresh` 后强制获得下一次访问权；两端同时老化回退固定优先级（A>B）防抖动 |
| 每端最多 4 个在途事务 | `req_sink` 向上/下计数器（带上下限钳制），满则该端 `ready=0` 反压 |
| 每端响应顺序 | 单端口每拍至多接受一笔，严格按接受顺序进两级流水，响应顺序天然等于接受顺序 |

## 微架构 / 时序

```
grant(T) → Q级发射寄存器驱动SRAM(T+1) → W级上下文产生响应/写回(T+2)
```

- **Q 级**：发射寄存器，有效时直接驱动 SRAM 地址/控制
- **W 级**：上下文寄存器，普通读在此返回 `rdata`；RMW 在此用旧值合并出写回数据
- RMW 事务：读周期 + 写回周期各占一拍，原子锁覆盖这两拍
- 普通事务延迟 2 拍，RMW 占用端口 2 拍

## 文件结构

```
rtl/
  sp_sram_1rw.v     伪单端口 SRAM 模型 (同步读 1 拍 + 字节写使能 + 输出保持)
  req_sink.v        单端在途计数器 (0..MAX_OUT=4, 满反压)
  sram_arbiter2.v   双端仲裁: 固定优先级 + 老化抢占 + 原子锁 FSM
  sram_dual_ctrl.v  顶层: 两级流水 + RMW 合并/写回 + 记分接口
tb/
  tb_sram_dual_ctrl.v  自检 testbench (独立参考内存 + 每端响应 FIFO + 白盒检查)
  tb_req_sink.v        在途计数器单元测试 (满反压/回收/同拍抵消)
synth/synth.ys         Yosys 综合脚本 (含无锁存器断言)
run_sim.bat / run_synth.bat   Windows 一键命令
run_sim.sh  / run_synth.sh    Linux/macOS/WSL 一键命令
```

## 测试场景（tb_sram_dual_ctrl.v）

- **T1 基本功能**：单端读/写/多字节掩码 RMW、双端访问
- **T2 同地址原子交错**：A 的 RMW 窗口内 B 对同地址写，验证 B 被阻塞到写回
  之后且最终值正确（含锁内零授权白盒检查）
- **T3 老化抢占**：A 持续 valid 高频占用，B 等待达门限后强制获得访问权
- **T4 满在途反压**：持续流量下在途不超过 4、响应按序回收、流结束 full 撤销
  （4 项上限的直接反压由 `tb_req_sink.v` 单元测试覆盖）
- **T5 随机并发**：双端 240 笔随机读/写/RMW，参考内存逐笔记分板 + 结束时
  256 地址全量比对

## 运行

### Windows（前置：安装 Icarus Verilog、Yosys 并加入 PATH）

```bat
run_sim.bat
run_synth.bat
```

### Linux / macOS / WSL

```bash
./run_sim.sh
./run_synth.sh
```

### 手动命令

```bash
# 仿真
iverilog -g2012 -Wall -o sim/tb_top.out rtl/*.v tb/tb_sram_dual_ctrl.v
vvp sim/tb_top.out
# 综合 (无锁存器检查 + 资源统计)
yosys -s synth/synth.ys
```

## 综合结果

Yosys `synth` 后 `select -assert-none t:$_DLATCH*` 通过，**设计中零锁存器**，
全部为边沿触发器（DFF/DFFE）。SRAM 模型的 8192 位在通用综合下展开为带使能
DFF；落地真实工艺时应替换为内存编译器生成的单端口 SRAM 宏（接口已对齐：
`cs/we/be/addr/wdata/rdata/rvalid`）。
