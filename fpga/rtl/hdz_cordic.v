// Vectoring CORDIC as cordic() in models/hdz_stageb.py: (x, y) to its angle in 2^-16 turns and its magnitude times
// 1.6468. The input is first shifted right, a bit a clock, until both are under 2^15, and the magnitude shifted back.
// One result at a time: `start`, then `done` some 16-30 clocks later. W is the internal width: 40 takes any 40-bit
// input; inputs already under 2^15 need only 18.
module hdz_cordic #(
    parameter W = 40
) (
    input  wire               clk,
    input  wire               start,
    input  wire signed [39:0] x_in,
    input  wire signed [39:0] y_in,
    output reg                done = 0,
    output reg         [15:0] angle = 0,
    output reg         [47:0] mag = 0
);
    localparam [16 * 14 - 1:0] ATAN = {16'd1, 16'd3, 16'd5, 16'd10, 16'd20, 16'd41, 16'd81, 16'd163, 16'd326,
                                      16'd651, 16'd1297, 16'd2555, 16'd4836, 16'd8192};
    reg [1:0] st = 0;
    reg [3:0] it = 0;
    reg [5:0] sh = 0;
    reg signed [W-1:0] x = 0, y = 0;
    reg [15:0] z = 0;
    wire [W-1:0] ax = x[W-1] ? -x : x, ay = y[W-1] ? -y : y;
    always @(posedge clk) begin
        done <= 0;
        case (st)
            0: if (start) begin
                x <= x_in;
                y <= y_in;
                sh <= 0;
                st <= 1;
            end
            1: if (W > 18 && (ax >= (1 << 15) || ay >= (1 << 15))) begin
                x <= x >>> 1;
                y <= y >>> 1;
                sh <= sh + 1'd1;
            end else begin
                if (x < 0) begin x <= -x; y <= -y; z <= 16'h8000; end
                else z <= 0;
                it <= 0;
                st <= 2;
            end
            2: begin
                if (y >= 0) begin
                    x <= x + (y >>> it);
                    y <= y - (x >>> it);
                    z <= z + ATAN[16 * it +: 16];
                end else begin
                    x <= x - (y >>> it);
                    y <= y + (x >>> it);
                    z <= z - ATAN[16 * it +: 16];
                end
                it <= it + 1'd1;
                if (it == 13) st <= 3;
            end
            3: begin
                angle <= z;
                mag <= $unsigned({{(48 - W){1'b0}}, x}) << sh;
                done <= 1;
                st <= 0;
            end
        endcase
    end
endmodule
