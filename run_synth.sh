#!/usr/bin/env bash
# run_synth.sh -- Linux/macOS/WSL 综合脚本 (Yosys), 含无锁存器检查
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p synth
yosys -s synth/synth.ys 2>&1 | tee synth/synth.log
grep -q "OK: no latches inferred" synth/synth.log
echo "Synthesis OK, no latches. Report: synth/synth.log"
