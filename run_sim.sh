#!/usr/bin/env bash
# run_sim.sh -- Linux/macOS/WSL 仿真脚本 (Icarus Verilog)
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p sim

echo "[1/2] top-level self-checking testbench"
iverilog -g2012 -Wall -o sim/tb_top.out rtl/*.v tb/tb_sram_dual_ctrl.v
vvp sim/tb_top.out

echo "[2/2] req_sink backpressure unit test"
iverilog -g2012 -Wall -o sim/tb_sink.out rtl/req_sink.v tb/tb_req_sink.v
vvp sim/tb_sink.out

echo "ALL SIMULATIONS PASSED"
