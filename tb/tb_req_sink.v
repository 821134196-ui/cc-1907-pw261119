//==============================================================================
// tb_req_sink.v
// req_sink 单元测试: 直接驱动 accept / resp_v, 验证
//   - 在途计数 0 -> MAX_OUT(4)
//   - 满 4 后 ready 拉低 (满在途反压), 即使外部仍在请求也不能再接受
//   - 回收一笔后 ready 恢复, 可再接受
//   - 同拍 accept+resp 抵消
//   - 计数永不越界
// 所有检查在时钟沿后经 #1 进入 NBA 之后区域, 读到更新后的寄存器值。
//==============================================================================
`timescale 1ns/1ps
module tb_req_sink;
    localparam integer MAX_OUT = 4;
    reg clk = 1'b0, rst_n = 1'b0;
    always #5 clk = ~clk;

    reg accept = 1'b0, resp_v = 1'b0;
    wire ready, full;
    integer errors = 0, checks = 0;

    req_sink #(.MAX_OUT(MAX_OUT)) dut (
        .clk(clk), .rst_n(rst_n),
        .accept(accept), .resp_v(resp_v),
        .ready(ready), .full(full)
    );

    task automatic chk(input cond, input [8*40-1:0] m);
        begin
            checks = checks + 1;
            if (!cond) begin errors = errors + 1; $display("  [FAIL] %0s (cnt=%0d)", m, dut.cnt); end
        end
    endtask

    // 沿后脉冲一拍并在更新后检查计数
    task automatic pulse(input a, input r, input integer exp_cnt,
                         input [8*40-1:0] m);
        begin
            @(posedge clk);
            accept <= a; resp_v <= r;
            @(posedge clk);
            accept <= 1'b0; resp_v <= 1'b0;
            #1;
            chk(dut.cnt === exp_cnt, m);
        end
    endtask

    integer j;
    initial begin
        repeat (3) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);
        #1 chk(dut.cnt === 0 && ready && !full, "idle state");

        // 填满 4 个在途
        for (j = 1; j <= MAX_OUT; j = j + 1) begin
            pulse(1'b1, 1'b0, j, "count up");
            #1 chk(ready === (j < MAX_OUT), "ready before full");
            #1 chk(full  === (j == MAX_OUT), "full level while filling");
        end

        // 满后外部仍请求: ready=0 使顶层不会真正接受; 模拟 accept 被强制
        // 拉高一拍, 计数器也不得越界 (ready 已指示反压)
        @(posedge clk); accept <= 1'b1;
        @(posedge clk); accept <= 1'b0; #1;
        chk(dut.cnt === MAX_OUT, "no overflow while full");
        chk(ready === 1'b0 && full === 1'b1, "held full");

        // 回收一笔 -> 恢复
        pulse(1'b0, 1'b1, MAX_OUT-1, "recover after release");
        #1 chk(ready === 1'b1 && full === 1'b0, "ready recovered");

        // 再接受一笔重新填满
        pulse(1'b1, 1'b0, MAX_OUT, "refill to full");
        #1 chk(ready === 1'b0 && full === 1'b1, "refill full level");

        // 同拍进出抵消
        pulse(1'b1, 1'b1, MAX_OUT, "simult cancel");
        #1 chk(full === 1'b1, "still full after cancel");

        // 全部排空
        for (j = 0; j < MAX_OUT; j = j + 1)
            pulse(1'b0, 1'b1, MAX_OUT-1-j, "drain");

        #1 chk(dut.cnt === 0 && ready === 1'b1 && full === 1'b0, "drained zero");

        $display("tb_req_sink: checks=%0d errors=%0d", checks, errors);
        if (errors === 0) $display("REQ_SINK TEST PASSED");
        else $display("REQ_SINK TEST FAILED");
        $finish;
    end
endmodule
