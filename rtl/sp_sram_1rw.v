//==============================================================================
// sp_sram_1rw.v
// 伪单端口(1RW)同步 SRAM 模型: 每个时钟沿只能执行一次读 OR 一次写。
// 写支持按字节使能(be)。读延迟 1 拍, rvalid 与 rdata 对齐。
// 全同步、全复位描述, 综合无锁存器。
//==============================================================================
module sp_sram_1rw #(
    parameter integer DATA_W  = 32,
    parameter integer ADDR_W  = 8,
    parameter integer N_BYTES = DATA_W / 8
)(
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  cs,     // 片选: 本拍发起一次访问
    input  wire                  we,     // 1=写, 0=读 (cs=1 时有效)
    input  wire [N_BYTES-1:0]    be,     // 字节写使能 (we=1 时有效)
    input  wire [ADDR_W-1:0]     addr,
    input  wire [DATA_W-1:0]     wdata,
    output wire [DATA_W-1:0]     rdata,
    output reg                   rvalid
);
    reg [DATA_W-1:0] mem [0:(1<<ADDR_W)-1];
    reg [DATA_W-1:0] rdata_r;   // 读数据保持寄存器
    integer i;

    // 仿真模型: 上电清零 (真实 SRAM 需外部加载/初始化; 综合后该 initial 不
    // 产生逻辑, 仅用于功能仿真的确定性初值)。
    initial begin
        for (i = 0; i < (1<<ADDR_W); i = i + 1)
            mem[i] = {DATA_W{1'b0}};
    end

    // rdata 输出稳定保持的读结果: 读周期刷新, 写/空闲周期保持, 避免在
    // 两级流水的 W 级采样到 X (无写使能覆盖的存储单元上电初值同样为 X,
    // testbench 对预期为 0 的初始读另做清零处理, 见 tb)。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rdata_r <= {DATA_W{1'b0}};
            rvalid  <= 1'b0;
        end else begin
            rvalid <= 1'b0;
            if (cs) begin
                if (we) begin
                    for (i = 0; i < N_BYTES; i = i + 1) begin
                        if (be[i])
                            mem[addr][i*8 +: 8] <= wdata[i*8 +: 8];
                    end
                end else begin
                    rdata_r <= mem[addr];
                    rvalid  <= 1'b1;
                end
            end
        end
    end

    assign rdata = rdata_r;
endmodule
