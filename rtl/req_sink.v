//==============================================================================
// req_sink.v
// 单个请求端的在途事务跟踪:
//   - 接受(valid & ready)一个请求 -> 在途 +1
//   - 该请求对应的响应发出        -> 在途 -1
//   - 在途达到 MAX_OUT 时 ready 拉低 (满在途反压)
// 每端独立, 最多 MAX_OUT(=4) 个在途事务。
//==============================================================================
module req_sink #(
    parameter integer MAX_OUT = 4
)(
    input  wire clk,
    input  wire rst_n,
    input  wire accept,   // 本拍有请求被接受
    input  wire resp_v,   // 本拍有属于该端的响应发出
    output wire ready,    // 还能接受新请求
    output wire full      // 在途已满 (调试/观察用)
);
    localparam integer CW = $clog2(MAX_OUT + 1);
    reg [CW-1:0] cnt;

    assign ready = (cnt < MAX_OUT);
    assign full  = (cnt == MAX_OUT);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            cnt <= {CW{1'b0}};
        else begin
            case ({accept, resp_v})
                2'b10:   if (cnt < MAX_OUT) cnt <= cnt + 1'b1; // 满则钳制, 防越界
                2'b01:   if (cnt > 0)       cnt <= cnt - 1'b1; // 空则钳制
                default: cnt <= cnt; // 11: 同拍进出抵消; 00: 保持
            endcase
        end
    end
endmodule
