`ifndef KSHIFT
`define KSHIFT (-4'sd1)
`endif
// hdz_sb as hdz_top runs it: the symbols in hdz_sb_in.txt (as hdz_sb_tb.v) come in on clk40 at the front end's
// 27 MS/s pace, stage B runs on 67.5 MHz, and the bus takes a word every third clk40; every word taken goes to
// hdz_sb_words.txt as hex, for models/hdz_sb_check.py --top.
`timescale 1ps/1ps
module hdz_sb_top_tb;
    reg clk40 = 0, clk = 0;
    always #12500 clk40 = ~clk40;
    always #7407 clk = ~clk;
    reg in_v = 0, resync = 0;
    reg [9:0] pos = 0, off = 0;
    reg signed [11:0] re = 0, im = 0;
    reg [1:0] third = 0;
    wire [13:0] word;
    wire overrun;
    wire [15:0] symbols;
    wire cr_req, cr_ack;
    wire signed [15:0] cr_x, cr_y;
    wire [15:0] cr_ang;
    hdz_sb dut (.clk40(clk40), .in_v(in_v), .in_pos(pos), .in_re(re), .in_im(im), .in_off(off), .in_resync(resync), .kshift(`KSHIFT),
                .take(third == 2), .word(word), .clk(clk), .overrun(overrun), .symbols(symbols), .cr_req(cr_req),
                .cr_x(cr_x), .cr_y(cr_y), .cr_ack(cr_ack), .cr_ang(cr_ang));
    // the CORDIC the front end lends, on clk40
    hdz_cordic_svc svc (.clk(clk40), .l_start(1'b0), .l_x(40'sd0), .l_y(40'sd0), .l_done(), .l_ang(), .r_req(cr_req),
                        .r_x(cr_x), .r_y(cr_y), .r_ack(cr_ack), .r_ang(cr_ang));
    integer fin, fout, n, a, b, o, r, nsym, s, k, clocks;
    always @(posedge clk40) begin
        third <= third == 2 ? 2'd0 : third + 1'd1;
        if (third == 2) $fwrite(fout, "%h\n", word);
    end
    initial begin
        clocks = 0;
        fin = $fopen("hdz_sb_in.txt", "r");
        fout = $fopen("hdz_sb_words.txt", "w");
        n = $fscanf(fin, "%d\n", nsym);
        for (s = 0; s < nsym; s = s + 1) begin
            n = $fscanf(fin, "%d %d\n", o, r);
            for (k = 0; k < 1056; k = k + 1) begin
                if (k < 1024) n = $fscanf(fin, "%d %d\n", a, b);
                while (clocks < ((s * 1056 + k) * 40) / 27) begin @(negedge clk40); clocks = clocks + 1; in_v = 0; end
                if (k < 1024) begin re = a; im = b; pos = k; off = o; resync = r; in_v = 1; end
            end
        end
        repeat (8000) @(negedge clk40);
        $display("overrun %0d, %0d symbols worked", overrun, symbols);
        $fclose(fout);
        $finish;
    end
endmodule
