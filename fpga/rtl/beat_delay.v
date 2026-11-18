// A delay of N beats (pairs of clocks, ph the second) in block RAM, for a value too wide to carry in flip-flops: what
// went in at the end of a beat comes out in the second clock of the Nth beat after.
module beat_delay #(
    parameter W = 36,
    parameter N = 7
) (
    input  wire         clk,
    input  wire         ph,
    input  wire [W-1:0] din,
    output wire [W-1:0] dout
);
    (* syn_ramstyle = "block_ram" *) reg [W-1:0] mem [0:15];
    reg [3:0] wp = 0;
    integer k;
    initial for (k = 0; k < 16; k = k + 1) mem[k] = 0;
    always @(posedge clk) if (ph) begin
        mem[wp] <= din;
        wp <= wp + 1'd1;
    end
    wire [3:0] rp = wp - N[3:0];
    reg [W-1:0] q = 0;
    always @(posedge clk) q <= mem[rp];
    assign dout = q;
endmodule
