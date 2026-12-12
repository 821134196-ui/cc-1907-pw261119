@echo off
REM ===========================================================================
REM run_synth.bat -- Windows 综合脚本 (Yosys)
REM 前置: 安装 Yosys 并将其 bin 目录加入 PATH (含 yosys.exe)
REM 产物: synth\synth.log (含无锁存器检查与资源统计)
REM ===========================================================================
setlocal
cd /d %~dp0

echo Running Yosys synthesis (latch check + stat)...
yosys -s synth\synth.ys > synth\synth.log
if errorlevel 1 (
  echo SYNTHESIS / LATCH CHECK FAILED. See synth\synth.log
  type synth\synth.log | findstr /C:"LATCH" /C:"ERROR"
  exit /b 1
)

echo.
type synth\synth.log | findstr /C:"no latches"
echo Synthesis succeeded. Full report: synth\synth.log
endlocal
