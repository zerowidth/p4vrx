// A signed 18x18 product on a MULT18X18 whatever the operands' widths: yosys would put narrow ones on 9x9s, which
// pack into the DSP macros less well. A plain multiply in simulation.
module mul18 (
    input  wire signed [17:0] a,
    input  wire signed [17:0] b,
    output wire signed [35:0] p
);
`ifdef SYNTHESIS
    MULT18X18 m (.A(a), .B(b), .SIA(18'd0), .SIB(18'd0), .ASIGN(1'b1), .BSIGN(1'b1), .ASEL(1'b0), .BSEL(1'b0),
                 .CE(1'b1), .CLK(1'b0), .RESET(1'b0), .DOUT(p), .SOA(), .SOB());
`else
    assign p = a * b;
`endif
endmodule
