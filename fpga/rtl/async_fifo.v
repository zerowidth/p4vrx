// A FIFO across two clocks: Gray-coded pointers, each synchronised through two flip-flops into the other clock.
// rd_data is the head; rd takes it.
module async_fifo #(
    parameter WIDTH = 16,
    parameter ABITS = 4
) (
    input  wire             wr_clk,
    input  wire             wr,
    input  wire [WIDTH-1:0] wr_data,
    output wire             full,
    input  wire             rd_clk,
    input  wire             rd,
    output wire [WIDTH-1:0] rd_data,
    output wire             empty
);
    reg [WIDTH-1:0] mem [0:(1 << ABITS) - 1];
    reg [ABITS:0] wp = 0, rp = 0, wp_g = 0, rp_g = 0;
    reg [ABITS:0] wp_g1 = 0, wp_g2 = 0, rp_g1 = 0, rp_g2 = 0;
    wire [ABITS:0] wp_n = wp + 1'd1, rp_n = rp + 1'd1;
    always @(posedge wr_clk) begin
        if (wr && !full) begin
            mem[wp[ABITS-1:0]] <= wr_data;
            wp <= wp_n;
            wp_g <= wp_n ^ (wp_n >> 1);
        end
        rp_g1 <= rp_g;
        rp_g2 <= rp_g1;
    end
    always @(posedge rd_clk) begin
        if (rd && !empty) begin
            rp <= rp_n;
            rp_g <= rp_n ^ (rp_n >> 1);
        end
        wp_g1 <= wp_g;
        wp_g2 <= wp_g1;
    end
    // full: the read pointer, synchronised, is a whole lap behind (Gray: top two bits differ, the rest equal)
    assign full = wp_g == {~rp_g2[ABITS:ABITS-1], rp_g2[ABITS-2:0]};
    assign empty = rp_g == wp_g2;
    assign rd_data = mem[rp[ABITS-1:0]];
endmodule
