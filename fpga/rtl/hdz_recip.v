// v * 2^28 / m, as times_recip in models/hdz_stageb.py: m's top 9 bits (256..511) index a table of 2^17 / mantissa,
// and the product shifts by (bits of m) - 20. Three clocks, one result a clock.
module hdz_recip #(
    parameter VW = 26,          // v's width, signed
    parameter MW = 40,          // m's width, unsigned, m >= 1
    parameter OW = 40           // the result's width, signed
) (
    input  wire                 clk,
    input  wire signed [VW-1:0] v,
    input  wire        [MW-1:0] m,
    output reg  signed [OW-1:0] out = 0
);
    reg [9:0] rom [0:255];
    initial $readmemh("fpga/rtl/hdz_recip.hex", rom);
    // s0: bits of m, the mantissa's index
    function [6:0] bitlen(input [MW-1:0] x);
        integer b;
        begin
            bitlen = 0;
            for (b = 0; b < MW; b = b + 1) if (x[b]) bitlen = b + 1;
        end
    endfunction
    wire [MW-1:0] m1 = m == 0 ? 1 : m;
    wire [6:0] bl = bitlen(m1);
    wire [MW+8:0] up = {9'b0, m1} << (bl >= 9 ? 0 : 9 - bl);
    wire [MW-1:0] dn = m1 >> (bl >= 9 ? bl - 9 : 0);
    wire [8:0] mm = bl >= 9 ? dn[8:0] : up[8:0];
    reg [6:0] bl1 = 0;
    reg signed [VW-1:0] v1 = 0;
    reg [9:0] r1 = 0;
    always @(posedge clk) begin
        r1 <= rom[mm[7:0]];
        bl1 <= bl;
        v1 <= v;
    end
    // s1: product
    reg signed [VW+10:0] p2 = 0;
    reg [6:0] bl2 = 0;
    always @(posedge clk) begin
        p2 <= v1 * $signed({1'b0, r1});
        bl2 <= bl1;
    end
    // s2: shift
    wire signed [7:0] sh = $signed({1'b0, bl2}) - 8'sd20;
    wire signed [OW+VW+10:0] wide = $signed(p2);
    always @(posedge clk) out <= sh >= 0 ? wide >>> sh : wide <<< (-sh);
endmodule
