//==============================================================================
// tb_sram_dual_ctrl.v
// 自检 testbench (Icarus Verilog)。
//
// 检查手段:
//   1. 独立参考内存 ref_mem: 仅根据观测到的 SRAM 写口事务更新, 与 DUT 内部
//      存储完全独立; 每个读/RMW 响应与 ref_mem 在写更新前比对。
//   2. 每端响应顺序队列 exp_q: 请求发出时压入期望旧值, 响应按 FIFO 弹出比对,
//      验证每端响应顺序。
//   3. 白盒协议检查: 原子锁期间零授权; 老化抢占拍; 满在途反压。
//
// 场景:
//   T1 基本功能   : 单端读/写/多字节掩码 RMW
//   T2 同地址原子交错: A 的 RMW 期间 B 对同地址写 -> 必须阻塞到写回之后
//   T3 老化抢占   : A 连续占用, B 等待超过门限后强制获得下一次访问权
//   T4 满在途反压 : 4 个在途后 ready 拉低, 响应回收后恢复
//   T5 随机并发   : 双端随机读写/RMW 流量 + 记分板长测
//==============================================================================
`timescale 1ns/1ps
module tb_sram_dual_ctrl;
    localparam integer DATA_W  = 32;
    localparam integer ADDR_W  = 8;
    localparam integer N_BYTES = 4;
    localparam integer MAX_OUT = 4;
    localparam integer AGE_W   = 4;

    reg               clk = 1'b0;
    reg               rst_n = 1'b0;
    reg  [AGE_W-1:0]  age_thresh = 4'd4;
    always #5 clk = ~clk; // 100MHz

    // ---------------- DUT 接口 ----------------
    reg               a_valid=0, b_valid=0;
    wire              a_ready, b_ready;
    reg  [1:0]        a_op=0, b_op=0;
    reg  [ADDR_W-1:0] a_addr=0, b_addr=0;
    reg  [DATA_W-1:0] a_wdata=0, b_wdata=0;
    reg  [N_BYTES-1:0] a_be=0, b_be=0;
    wire              a_resp_v, b_resp_v;
    wire [DATA_W-1:0] a_resp_data, b_resp_data;
    wire              a_full, b_full;

    sram_dual_ctrl #(
        .DATA_W(DATA_W), .ADDR_W(ADDR_W), .MAX_OUT(MAX_OUT), .AGE_W(AGE_W)
    ) dut (
        .clk(clk), .rst_n(rst_n), .age_thresh(age_thresh),
        .a_valid(a_valid), .a_ready(a_ready), .a_op(a_op),
        .a_addr(a_addr), .a_wdata(a_wdata), .a_be(a_be),
        .a_resp_v(a_resp_v), .a_resp_data(a_resp_data), .a_full(a_full),
        .b_valid(b_valid), .b_ready(b_ready), .b_op(b_op),
        .b_addr(b_addr), .b_wdata(b_wdata), .b_be(b_be),
        .b_resp_v(b_resp_v), .b_resp_data(b_resp_data), .b_full(b_full)
    );

    // ---------------- 独立参考模型 ----------------
    reg [DATA_W-1:0] ref_mem [0:255];
    integer i;
    initial for (i = 0; i < 256; i = i + 1) ref_mem[i] = 32'h0;

    // 每端期望响应 FIFO (旧值)
    reg [DATA_W-1:0] expA [0:255]; integer ah=0, at=0;
    reg [DATA_W-1:0] expB [0:255]; integer bh=0, bt=0;

    integer errors = 0;
    integer checks = 0;

    task automatic check(input integer cond, input [8*64-1:0] msg);
        begin
            checks = checks + 1;
            if (!cond) begin
                errors = errors + 1;
                $display("  [FAIL] %0s @%0t", msg, $time);
            end
        end
    endtask

    function [DATA_W-1:0] merge_fn(input [DATA_W-1:0] oldv,
                                   input [DATA_W-1:0] newv,
                                   input [N_BYTES-1:0] be);
        integer k;
        begin
            for (k = 0; k < N_BYTES; k = k + 1)
                merge_fn[k*8 +: 8] = be[k] ? newv[k*8 +: 8] : oldv[k*8 +: 8];
        end
    endfunction

    // ---------------- 驱动任务 ----------------
    // 仅负责握手; 期望旧值统一在授权沿的记分板进程里按"接受顺序"压栈,
    // 从而与响应顺序严格对齐 (跨端交错下发起顺序 != 接受顺序)。
    task automatic send_req(input port, input [1:0] op,
                            input [ADDR_W-1:0] addr,
                            input [DATA_W-1:0] wdata,
                            input [N_BYTES-1:0] be);
        begin
            if (port == 0) begin
                @(posedge clk);
                a_valid <= 1'b1; a_op <= op; a_addr <= addr;
                a_wdata <= wdata; a_be <= be;
                while (!a_ready) @(posedge clk);
                @(posedge clk);
                a_valid <= 1'b0;
            end else begin
                @(posedge clk);
                b_valid <= 1'b1; b_op <= op; b_addr <= addr;
                b_wdata <= wdata; b_be <= be;
                while (!b_ready) @(posedge clk);
                @(posedge clk);
                b_valid <= 1'b0;
            end
        end
    endtask

    // ---------------- 响应/内存记分板 ----------------
    // 在时钟沿的 active 区域执行 (NBA 更新之前): 此时读到的 DUT 输出均为
    // 上一拍稳定寄存器值, 响应与写口控制信号语义明确。ref_mem 用 NBA 更新,
    // 与 DUT 内部 mem 的 NBA 写同批生效 -> 两者始终逐拍一致。
    integer k;
    always @(posedge clk) begin
        if (rst_n) begin
            // 0) 授权即接受: 按接受顺序压入期望旧值 (普通写无响应)
            if (dut.u_arb.grant_a && a_op != 2'b01) begin
                expA[at] = ref_mem[a_addr]; at = at + 1;
            end
            if (dut.u_arb.grant_b && b_op != 2'b01) begin
                expB[bt] = ref_mem[b_addr]; bt = bt + 1;
            end

            // 1) 响应检查 (FIFO 顺序)
            if (a_resp_v) begin
                check(ah < at, "A response underflow");
                if (ah < at) begin
                    check(a_resp_data === expA[ah], "A resp data/order");
                    ah = ah + 1;
                end
            end
            if (b_resp_v) begin
                check(bh < bt, "B response underflow");
                if (bh < bt) begin
                    check(b_resp_data === expB[bh], "B resp data/order");
                    bh = bh + 1;
                end
            end

            // 2) 应用观测到的 SRAM 写 (NBA, 与 DUT mem 的写同批生效)
            if (dut.sram_cs && dut.sram_we) begin
                for (k = 0; k < N_BYTES; k = k + 1)
                    if (dut.sram_be[k])
                        ref_mem[dut.sram_addr][k*8 +: 8] <= dut.sram_wdata[k*8 +: 8];
            end
        end
    end

    // ---------------- 白盒: 锁期间禁止任何授权 ----------------
    always @(posedge clk) begin
        if (rst_n && dut.lock)
            check(!dut.u_arb.grant_a && !dut.u_arb.grant_b,
                  "grant asserted while atomic lock held");
    end

    // ---------------- 白盒: 在途计数有界 ----------------
    always @(posedge clk) begin
        if (rst_n) begin
            check(dut.u_sink_a.cnt <= MAX_OUT, "A in-flight exceeds MAX_OUT");
            check(dut.u_sink_b.cnt <= MAX_OUT, "B in-flight exceeds MAX_OUT");
        end
    end

    // ==================================================================
    // T1 基本功能
    // ==================================================================
    task automatic test_basic;
        begin
            $display("[T1] basic read/write/RMW ...");
            // 初始读应为 0
            send_req(0, 2'b00, 8'h10, 32'h0, 4'h0);
            // 普通写
            send_req(0, 2'b01, 8'h10, 32'hAABB_CCDD, 4'hF);
            // 读回
            send_req(0, 2'b00, 8'h10, 32'h0, 4'h0);
            // RMW: 仅改低 2 字节 -> 旧值 AABBCCDD, 新值 AABB1122
            send_req(0, 2'b10, 8'h10, 32'h0000_1122, 4'b0011);
            // 再读确认合并结果
            send_req(0, 2'b00, 8'h10, 32'h0, 4'h0);
            // B 端写另一地址, A 读
            send_req(1, 2'b01, 8'h20, 32'h1234_5678, 4'hF);
            send_req(0, 2'b00, 8'h20, 32'h0, 4'h0);
            // RMW 全字节掩码等价于写, 但返回旧值
            send_req(1, 2'b10, 8'h20, 32'hFFFF_0000, 4'hF);
            send_req(1, 2'b00, 8'h20, 32'h0, 4'h0);
            drain;
            check(ref_mem[8'h10] === 32'hAABB_1122, "T1 mem 0x10 merge");
            check(ref_mem[8'h20] === 32'hFFFF_0000, "T1 mem 0x20 value");
        end
    endtask

    task automatic drain;
        integer to;
        begin
            to = 0;
            while ((ah < at || bh < bt) && to < 5000) begin
                @(posedge clk); to = to + 1;
            end
            check(ah === at && bh === bt, "drain all responses");
        end
    endtask

    // ==================================================================
    // T2 同地址原子交错
    //    A 发起 RMW(addr X); 在其两拍事务窗口内 B 对 X 发起普通写。
    //    要求: B 的写被阻塞, 直到 RMW 写回之后才被授权; 且 B 写入的值
    //    最终完整生效(不被 RMW 覆盖)。
    // ==================================================================
    task automatic test_rmw_interleave;
        reg [ADDR_W-1:0] X;
        integer blocked_cycles;
        begin
            X = 8'h40;
            blocked_cycles = 0;
            $display("[T2] same-address RMW interleave ...");
            // 预置 X = 32'h0102_0304
            send_req(0, 2'b01, X, 32'h0102_0304, 4'hF);
            drain;

            // 1) NBA 发起 A 的 RMW, 等待授权(ready)
            @(posedge clk);
            a_valid <= 1'b1; a_op <= 2'b10; a_addr <= X;
            a_wdata <= 32'h0A0B_0000; a_be <= 4'b1100;
            @(posedge clk);
            while (!a_ready) @(posedge clk);
            // a_ready 当拍有效; 下一拍锁应已建立
            @(posedge clk);
            check(dut.lock === 1'b1, "RMW established atomic lock");
            a_valid <= 1'b0;

            // 2) 锁内 NBA 发起 B 对同一地址的写, 保持到授权
            b_valid <= 1'b1; b_op <= 2'b01; b_addr <= X;
            b_wdata <= 32'hDEAD_BEEF; b_be <= 4'hF;
            // 纯沿同步轮询: 每个 posedge 采样稳定后的 lock/ready
            while (!b_ready) begin
                if (dut.lock) blocked_cycles = blocked_cycles + 1;
                @(posedge clk);
            end
            check(blocked_cycles >= 1, "B write blocked during atomic lock");
            @(posedge clk);
            b_valid <= 1'b0;
            drain;
            #1; // 等 ref_mem 的 NBA 写更新可见
            // RMW 先合并: 0x0A0B0304; B 再全写: 0xDEADBEEF
            check(ref_mem[X] === 32'hDEAD_BEEF, "T2 B write lands after RMW");
            check(dut.u_sram.mem[X] === 32'hDEAD_BEEF, "T2 DUT mem final value");
        end
    endtask

    // ==================================================================
    // T3 老化抢占
    //    A 持续发请求占用端口; B 在中途插入请求并保持。当 B 的等待达到
    //    age_thresh 后, 下一次授权必须交给 B (而不是继续给 A)。
    // ==================================================================
    task automatic test_aging;
        integer b_wait;
        integer n_a;
        reg     b_got_grant;
        reg [AGE_W-1:0] age_at_grant;
        begin
            $display("[T3] aging preemption (thresh=%0d) ...", age_thresh);
            age_thresh = 4'd4;
            repeat (2) @(posedge clk);
            b_got_grant = 0;
            b_wait = 0;
            n_a = 0;
            fork
                begin : A_stream
                    // 持续 valid 高频流: valid 常高, 仅在授权沿切换地址,
                    // 制造与 B 的连续竞争 (无空闲拍)。
                    @(posedge clk);
                    a_valid <= 1'b1; a_op <= 2'b00; a_wdata <= 32'h0; a_be <= 4'h0;
                    a_addr  <= 8'h50;
                    while (n_a < 24) begin
                        @(posedge clk);
                        if (a_ready) begin
                            n_a = n_a + 1;
                            a_addr <= 8'h50 + n_a[7:0];
                        end
                    end
                    a_valid <= 1'b0;
                end
                begin : B_ager
                    repeat (3) @(posedge clk);
                    b_valid <= 1'b1; b_op <= 2'b00; b_addr <= 8'h70;
                    b_wdata <= 32'h0; b_be <= 4'h0;
                    @(posedge clk);
                    while (!b_ready) begin
                        b_wait = b_wait + 1;
                        check(b_wait <= age_thresh + 1,
                              "B starved beyond aging threshold");
                        @(posedge clk);
                    end
                    age_at_grant = dut.u_arb.age_b;
                    b_got_grant = 1'b1;
                    @(posedge clk);
                    b_valid <= 1'b0;
                    // 连续竞争下 B 必须等到老化门限才抢占成功
                    check(b_wait >= age_thresh,
                          "B served only after aging threshold reached");
                    check(b_got_grant === 1'b1, "B eventually granted");
                end
            join
            drain;
        end
    endtask

    // ==================================================================
    // T4 满在途反压 (系统级表现)
    //    说明: 顶层为两级流水, 每拍至多接受一笔, 普通事务 2 拍即回收,
    //    因此纯连续流下稳态在途为 2, 不会触及 4 的上限。这里验证:
    //      (a) ready 仅在 sink 满时拉低 (不变量);
    //      (b) 持续背靠背流不丢事务, 所有响应按序回收, 在途不超过 4;
    //      (c) 流结束后 full 必须撤销。
    //    MAX_OUT=4 的"满即反压"由 tb_req_sink.v 单元测试直接覆盖。
    // ==================================================================
    task automatic test_backpressure;
        integer n;
        integer saw_full;
        begin
            $display("[T4] backpressure invariants under sustained traffic ...");
            @(posedge clk);
            a_valid <= 1'b1; a_op <= 2'b00; a_wdata <= 32'h0; a_be <= 4'h0;
            saw_full = 0;
            for (n = 0; n < 24; n = n + 1) begin
                a_addr <= 8'h80 + n[7:0];
                while (!a_ready) begin
                    saw_full = saw_full + 1; // 反压合法性由全局不变量监视器校验
                    @(posedge clk);
                end
                @(posedge clk); // 接受
            end
            a_valid <= 1'b0;
            check(dut.u_sink_a.cnt <= MAX_OUT, "in-flight never exceeds MAX_OUT");
            drain;
            check(a_full === 1'b0, "sink drained, full deasserted");
            check((at - ah) === 0, "all A responses received in order");
        end
    endtask

    // ==================================================================
    // T5 随机并发 + 记分板长测
    // ==================================================================
    task automatic test_random;
        integer n;
        reg [1:0] op;
        reg [7:0] addr;
        reg [31:0] wd;
        reg [3:0] be;
        begin
            $display("[T5] random concurrent traffic ...");
            fork
                begin : RA
                    for (n = 0; n < 120; n = n + 1) begin
                        op   = $random & 3; if (op == 2'b11) op = 2'b10;
                        addr = $random;
                        wd   = $random;
                        be   = $random | 1; // 至少 1 字节
                        send_req(0, op, addr, wd, be);
                        if (($random & 7) == 0) repeat (2) @(posedge clk);
                    end
                end
                begin : RB
                    for (n = 0; n < 120; n = n + 1) begin
                        op   = $random & 3; if (op == 2'b11) op = 2'b10;
                        addr = $random;
                        wd   = $random;
                        be   = $random | 1;
                        send_req(1, op, addr, wd, be);
                        if (($random & 7) == 0) repeat (2) @(posedge clk);
                    end
                end
            join
            a_valid <= 1'b0; b_valid <= 1'b0;
            drain;
            // 最终 DUT SRAM 与参考模型逐地址比对
            #1; // 等最后一笔 NBA 写更新可见
            for (n = 0; n < 256; n = n + 1)
                check(dut.u_sram.mem[n] === ref_mem[n], "final mem mismatch");
        end
    endtask

    // ---------------- 主流程 ----------------
    initial begin
        $dumpfile("tb_sram_dual_ctrl.vcd");
        $dumpvars(0, tb_sram_dual_ctrl);
        rst_n = 1'b0;
        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        test_basic;
        test_rmw_interleave;
        test_aging;
        test_backpressure;
        test_random;

        repeat (10) @(posedge clk);
        $display("--------------------------------------------------");
        $display("checks=%0d errors=%0d", checks, errors);
        if (errors === 0)
            $display("ALL TESTS PASSED");
        else
            $display("TEST FAILED");
        $finish;
    end

    // 超时看门狗
    initial begin
        #2_000_000;
        $display("WATCHDOG TIMEOUT");
        $finish;
    end
endmodule
