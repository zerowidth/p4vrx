// Feeds hdz_sb_in the symbols in hdz_sb_in_in.txt ("off resync" then 1,024 "re im" lines a symbol, in the FFT's
// output order) with gaps, and after each symbol writes its sums and its buffer, read back through the pass's port,
// to hdz_sb_in_out.txt, for models/hdz_sb_in_check.py.
`timescale 1ns/1ps
module hdz_sb_in_tb;
    reg clk = 0;
    always #12.5 clk = ~clk;
    reg in_v = 0;
    reg [9:0] pos = 0;
    reg signed [11:0] re = 0, im = 0;
    reg [11:0] off = 0;
    reg resync = 0;
    reg rd_bank = 0;
    reg [9:0] rd_addr = 0;
    wire signed [12:0] rd_re, rd_im;
    wire done, done_bank, done_coh;
    wire signed [39:0] nre, nim;
    wire [39:0] ex, ep;
    hdz_sb_in dut (.clk(clk), .in_v(in_v), .in_pos(pos), .in_re(re), .in_im(im), .in_off(off), .in_resync(resync),
                   .kshift(-4'sd1), .rd_bank(rd_bank), .rd_addr(rd_addr), .rd_re(rd_re), .rd_im(rd_im), .lut_addr(10'd0), .lut_q(), .done(done),
                   .done_bank(done_bank), .done_coherent(done_coh), .num_re(nre), .num_im(nim), .ex(ex), .ep(ep));
    integer fin, fout, n, a, b, o, r, nsym, s, k, seed;
    reg got;
    initial begin
        seed = 3;
        fin = $fopen("hdz_sb_in_in.txt", "r");
        fout = $fopen("hdz_sb_in_out.txt", "w");
        n = $fscanf(fin, "%d\n", nsym);
        for (s = 0; s < nsym; s = s + 1) begin
            n = $fscanf(fin, "%d %d\n", o, r);
            off = o;
            resync = r;
            for (k = 0; k < 1024; k = k + 1) begin
                n = $fscanf(fin, "%d %d\n", a, b);
                @(negedge clk) in_v = 0;
                @(negedge clk);
                while ($random(seed) % 3 == 0) @(negedge clk);
                re = a; im = b; pos = k; in_v = 1;
            end
            @(negedge clk) in_v = 0;
            repeat (8) @(negedge clk);
            $fwrite(fout, "%0d %0d %0d %0d %0d\n", done_coh, nre, nim, ex, ep);
            rd_bank = done_bank;
            for (k = 0; k < 1024; k = k + 1) begin
                rd_addr = k;
                @(negedge clk);
                @(negedge clk);
                $fwrite(fout, "%0d %0d\n", rd_re, rd_im);
            end
        end
        $fclose(fout);
        $finish;
    end
endmodule
