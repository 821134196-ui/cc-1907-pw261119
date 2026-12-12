//==============================================================================
// sram_arbiter2.v
// 双请求端仲裁器:
//   1. 固定优先级: A 高于 B; 仅 A 请求 -> A, 仅 B 请求 -> B。
//   2. 老化抢占: 某端等待计数达到 age_thresh 且另一端未老化时, 下一次
//      访问权强制交给老化端 (两端同时老化时回到固定优先级, 保证不抖动)。
//   3. 原子锁: 授权 RMW 后进入 LOCKED 并记录 owner, LOCKED 期间所有授权
//      关闭 (另一端同地址/任意地址的写均被阻塞), 直到顶层在写回拍给
//      unlock 脉冲才释放。
// 全同步时序 + 组合授权, 无锁存器。
//==============================================================================
module sram_arbiter2 #(
    parameter integer AW_W = 4          // 老化计数器宽度
)(
    input  wire             clk,
    input  wire             rst_n,
    // 请求 (已包含在途未满条件)
    input  wire             req_a,
    input  wire             req_b,
    input  wire             rmw_a,
    input  wire             rmw_b,
    input  wire [AW_W-1:0]  age_thresh, // 老化门限 (拍数, 可配置)
    input  wire             unlock,     // 原子写回完成脉冲 (顶层输入)
    output reg              grant_a,
    output reg              grant_b,
    output wire             lock,       // 原子事务进行中
    output wire             lock_owner, // 0=A 1=B
    // 观察口
    output wire [AW_W-1:0]  age_a,
    output wire [AW_W-1:0]  age_b
);
    localparam FREE   = 1'b0;
    localparam LOCKED = 1'b1;

    reg             lock_r;
    reg             owner_r;
    reg [AW_W-1:0]  age_a_r;
    reg [AW_W-1:0]  age_b_r;

    wire aged_a = req_a & (age_a_r >= age_thresh);
    wire aged_b = req_b & (age_b_r >= age_thresh);

    // ------------------------------------------------------------------
    // 老化计数器: 请求未被授权则累加, 被授权或撤请求则清零; 饱和防回卷
    // ------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            age_a_r <= {AW_W{1'b0}};
            age_b_r <= {AW_W{1'b0}};
        end else begin
            if (grant_a)
                age_a_r <= {AW_W{1'b0}};
            else if (req_a && age_a_r != {AW_W{1'b1}})
                age_a_r <= age_a_r + 1'b1;
            else if (!req_a)
                age_a_r <= {AW_W{1'b0}};

            if (grant_b)
                age_b_r <= {AW_W{1'b0}};
            else if (req_b && age_b_r != {AW_W{1'b1}})
                age_b_r <= age_b_r + 1'b1;
            else if (!req_b)
                age_b_r <= {AW_W{1'b0}};
        end
    end

    // ------------------------------------------------------------------
    // 组合授权
    // ------------------------------------------------------------------
    always @(*) begin
        grant_a = 1'b0;
        grant_b = 1'b0;
        if (!lock_r) begin
            case ({req_a, req_b})
                2'b10: grant_a = 1'b1;
                2'b01: grant_b = 1'b1;
                2'b11: begin
                    if (aged_a && !aged_b)
                        grant_a = 1'b1;          // A 老化 -> 抢占
                    else if (aged_b && !aged_a)
                        grant_b = 1'b1;          // B 老化 -> 抢占
                    else
                        grant_a = 1'b1;          // 同时老化/均未老化 -> A
                end
                default: ;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // 原子锁 FSM
    // ------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lock_r  <= FREE;
            owner_r <= 1'b0;
        end else begin
            if (lock_r == FREE) begin
                if (grant_a & rmw_a) begin
                    lock_r  <= LOCKED;
                    owner_r <= 1'b0;
                end else if (grant_b & rmw_b) begin
                    lock_r  <= LOCKED;
                    owner_r <= 1'b1;
                end
            end else if (unlock) begin
                lock_r <= FREE;
            end
        end
    end

    assign lock       = lock_r;
    assign lock_owner = owner_r;
    assign age_a      = age_a_r;
    assign age_b      = age_b_r;
endmodule
