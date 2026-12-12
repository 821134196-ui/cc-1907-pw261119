@echo off
REM ===========================================================================
REM run_sim.bat -- Windows 仿真脚本 (Icarus Verilog)
REM 前置: 安装 Icarus Verilog 并将其 bin 目录加入 PATH (含 iverilog.exe/vvp.exe)
REM ===========================================================================
setlocal
cd /d %~dp0

if not exist sim mkdir sim

echo [1/2] Compiling top-level self-checking testbench...
iverilog -g2012 -Wall -o sim\tb_top.out rtl\sp_sram_1rw.v rtl\req_sink.v rtl\sram_arbiter2.v rtl\sram_dual_ctrl.v tb\tb_sram_dual_ctrl.v
if errorlevel 1 ( echo COMPILE FAILED & exit /b 1 )

echo [2/2] Running top-level simulation...
vvp sim\tb_top.out
if errorlevel 1 ( echo SIM FAILED & exit /b 1 )

echo.
echo [unit] Compiling/running req_sink backpressure unit test...
iverilog -g2012 -Wall -o sim\tb_sink.out rtl\req_sink.v tb\tb_req_sink.v
if errorlevel 1 ( echo COMPILE FAILED & exit /b 1 )
vvp sim\tb_sink.out
if errorlevel 1 ( echo UNIT TEST FAILED & exit /b 1 )

echo.
echo ALL SIMULATIONS PASSED
endlocal
