//==============================================================================
// sram_dual_ctrl.v
// 双请求端共享 256x32 伪单端口 SRAM 的顶层控制器。
//
// 请求端接口 (每端独立, valid/ready 握手, master 在 ready 拉高前须保持
// valid 与载荷稳定):
//   op=2'b00 普通读   : 2 拍后 resp_v/resp_data 返回旧数据
//   op=2'b01 普通写   : be 字节掩码写入, 无数据响应
//   op=2'b10 原子RMW  : 读出旧值 -> 按 be 合并 wdata -> 写回, 旧值经
//                       resp_data 返回; 整个两拍事务期间锁定端口, 另一
//                      端的任何访问(含同地址写)阻塞到写回完成
//
// 仲裁: 固定优先级 A>B + 可配置老化抢占 (age_thresh), 见 sram_arbiter2。
// 在途: 每端 req_sink 计数, 上限 MAX_OUT(=4), 满则该端不再获得授权(反压)。
// 顺序: 单端口每拍至多接受一个事务, 且严格按接受顺序进入两级流水,
//       响应顺序与请求接受顺序天然一致 (每端 FIFO 等价于全局顺序的投影)。
//
// 流水: Q 级(发射寄存器, 直接驱动 SRAM) -> W 级(上下文, 产生响应/写回)。
//       grant(T) -> SRAM 访问(T+1) -> 响应/写回(T+2)。
//==============================================================================
module sram_dual_ctrl #(
    parameter integer DATA_W   = 32,
    parameter integer ADDR_W   = 8,
    parameter integer N_BYTES  = DATA_W / 8,
    parameter integer MAX_OUT  = 4,
    parameter integer AGE_W    = 4
)(
    input  wire              clk,
    input  wire              rst_n,
    input  wire [AGE_W-1:0]  age_thresh,

    // 请求端 A
    input  wire              a_valid,
    output wire              a_ready,
    input  wire [1:0]        a_op,       // 00 读 / 01 写 / 10 RMW
    input  wire [ADDR_W-1:0] a_addr,
    input  wire [DATA_W-1:0] a_wdata,
    input  wire [N_BYTES-1:0] a_be,
    output wire              a_resp_v,
    output wire [DATA_W-1:0] a_resp_data,
    output wire              a_full,     // 观察口: A 在途已满

    // 请求端 B
    input  wire              b_valid,
    output wire              b_ready,
    input  wire [1:0]        b_op,
    input  wire [ADDR_W-1:0] b_addr,
    input  wire [DATA_W-1:0] b_wdata,
    input  wire [N_BYTES-1:0] b_be,
    output wire              b_resp_v,
    output wire [DATA_W-1:0] b_resp_data,
    output wire              b_full
);
    localparam [1:0] OP_RD  = 2'b00;
    localparam [1:0] OP_WR  = 2'b01;
    localparam [1:0] OP_RMW = 2'b10;

    // ------------------------------------------------------------------
    // 在途计数器
    // ------------------------------------------------------------------
    wire sinkA_ready, sinkB_ready;
    wire accept_a, accept_b;
    wire release_a, release_b;

    req_sink #(.MAX_OUT(MAX_OUT)) u_sink_a (
        .clk(clk), .rst_n(rst_n),
        .accept(accept_a), .resp_v(release_a),
        .ready(sinkA_ready), .full(a_full)
    );
    req_sink #(.MAX_OUT(MAX_OUT)) u_sink_b (
        .clk(clk), .rst_n(rst_n),
        .accept(accept_b), .resp_v(release_b),
        .ready(sinkB_ready), .full(b_full)
    );

    // 仲裁请求 = 外部有效 且 在途未满
    wire req_a = a_valid & sinkA_ready;
    wire req_b = b_valid & sinkB_ready;
    wire rmw_a = req_a & (a_op == OP_RMW);
    wire rmw_b = req_b & (b_op == OP_RMW);

    // ------------------------------------------------------------------
    // 仲裁器 + 原子锁
    // ------------------------------------------------------------------
    wire grant_a, grant_b;
    wire lock, lock_owner;
    wire [AGE_W-1:0] age_a, age_b;
    wire unlock;

    sram_arbiter2 #(.AW_W(AGE_W)) u_arb (
        .clk(clk), .rst_n(rst_n),
        .req_a(req_a), .req_b(req_b),
        .rmw_a(rmw_a), .rmw_b(rmw_b),
        .age_thresh(age_thresh),
        .unlock(unlock),
        .grant_a(grant_a), .grant_b(grant_b),
        .lock(lock), .lock_owner(lock_owner),
        .age_a(age_a), .age_b(age_b)
    );

    assign accept_a = grant_a;
    assign accept_b = grant_b;
    assign a_ready  = grant_a;
    assign b_ready  = grant_b;

    // 授权事务的载荷选择
    wire              g_is_rmw = grant_a ? (a_op == OP_RMW) : (b_op == OP_RMW);
    wire              g_is_wr  = grant_a ? (a_op == OP_WR)  : (b_op == OP_WR);
    wire [ADDR_W-1:0] g_addr   = grant_a ? a_addr  : b_addr;
    wire [DATA_W-1:0] g_wdata  = grant_a ? a_wdata : b_wdata;
    wire [N_BYTES-1:0] g_be    = grant_a ? a_be    : b_be;
    wire              g_owner  = grant_b; // 0=A 1=B
    wire              grant_any = grant_a | grant_b;

    // ------------------------------------------------------------------
    // Q 级: 发射寄存器 (本寄存器有效时直接驱动 SRAM)
    // ------------------------------------------------------------------
    reg               q_v;
    reg               q_owner;
    reg               q_rmw;
    reg               q_wr;
    reg [ADDR_W-1:0]  q_addr;
    reg [DATA_W-1:0]  q_wdata;
    reg [N_BYTES-1:0] q_be;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            q_v     <= 1'b0;
            q_owner <= 1'b0;
            q_rmw   <= 1'b0;
            q_wr    <= 1'b0;
            q_addr  <= {ADDR_W{1'b0}};
            q_wdata <= {DATA_W{1'b0}};
            q_be    <= {N_BYTES{1'b0}};
        end else begin
            q_v     <= grant_any;
            if (grant_any) begin
                q_owner <= g_owner;
                q_rmw   <= g_is_rmw;
                q_wr    <= g_is_wr;
                q_addr  <= g_addr;
                q_wdata <= g_wdata;
                q_be    <= g_be;
            end
        end
    end

    // ------------------------------------------------------------------
    // W 级: 上下文寄存器 (SRAM 读出的数据在本级周期已稳定在 rdata)
    // ------------------------------------------------------------------
    reg               w_v;
    reg               w_owner;
    reg               w_rmw;
    reg               w_wr;
    reg [ADDR_W-1:0]  w_addr;
    reg [DATA_W-1:0]  w_wdata;
    reg [N_BYTES-1:0] w_be;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_v     <= 1'b0;
            w_owner <= 1'b0;
            w_rmw   <= 1'b0;
            w_wr    <= 1'b0;
            w_addr  <= {ADDR_W{1'b0}};
            w_wdata <= {DATA_W{1'b0}};
            w_be    <= {N_BYTES{1'b0}};
        end else begin
            w_v     <= q_v;
            w_owner <= q_owner;
            w_rmw   <= q_rmw;
            w_wr    <= q_wr;
            w_addr  <= q_addr;
            w_wdata <= q_wdata;
            w_be    <= q_be;
        end
    end

    // ------------------------------------------------------------------
    // RMW 写回: W 级周期内用 SRAM 当前输出(旧值)合并新值
    // ------------------------------------------------------------------
    wire rmw_writeback = w_v & w_rmw;
    assign unlock = rmw_writeback;

    wire [DATA_W-1:0] sram_rdata;
    wire              sram_rvalid;
    wire [DATA_W-1:0] merge_data;
    genvar gi;
    generate
        for (gi = 0; gi < N_BYTES; gi = gi + 1) begin : g_merge
            assign merge_data[gi*8 +: 8] =
                   w_be[gi] ? w_wdata[gi*8 +: 8] : sram_rdata[gi*8 +: 8];
        end
    endgenerate

    // ------------------------------------------------------------------
    // SRAM 口驱动: RMW 写回优先, 其次 Q 级普通访问
    // ------------------------------------------------------------------
    wire              sram_cs   = rmw_writeback | q_v;
    wire              sram_we   = rmw_writeback | (q_v & q_wr);
    wire [ADDR_W-1:0] sram_addr = rmw_writeback ? w_addr : q_addr;
    wire [N_BYTES-1:0] sram_be  = rmw_writeback ? w_be   : q_be;
    wire [DATA_W-1:0] sram_wdata = rmw_writeback ? merge_data : q_wdata;

    sp_sram_1rw #(
        .DATA_W(DATA_W), .ADDR_W(ADDR_W)
    ) u_sram (
        .clk(clk), .rst_n(rst_n),
        .cs(sram_cs), .we(sram_we), .be(sram_be),
        .addr(sram_addr), .wdata(sram_wdata),
        .rdata(sram_rdata), .rvalid(sram_rvalid)
    );

    // ------------------------------------------------------------------
    // 响应 (读/RMW 在 W 级返回旧值; 普通写无数据响应) 与在途释放
    // ------------------------------------------------------------------
    wire resp_v = w_v & ~w_wr;

    assign a_resp_v    = resp_v & ~w_owner;
    assign b_resp_v    = resp_v &  w_owner;
    assign a_resp_data = sram_rdata;
    assign b_resp_data = sram_rdata;

    assign release_a = w_v & ~w_owner;
    assign release_b = w_v &  w_owner;

endmodule
