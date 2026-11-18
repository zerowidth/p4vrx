// Feeds hdz_sb_in and hdz_sb_pass the symbols in hdz_sb_in.txt ("off resync" then 1,024 "re im" lines a symbol, in
// the FFT's output order), 1,024 bins at 27/40 of the clock in a symbol of 1,564 clocks, and writes each symbol's
// flags ("t hi data frame special off nslots") and slots to hdz_sb_out.txt, for models/hdz_sb_check.py.
`timescale 1ns/1ps
module hdz_sb_tb;
    reg clk = 0;
    always #12.5 clk = ~clk;
    reg in_v = 0;
    reg [9:0] pos = 0;
    reg signed [11:0] re = 0, im = 0;
    reg [11:0] off = 0;
    reg resync = 0;
    wire rd_bank;
    wire [9:0] rd_addr;
    wire signed [12:0] rd_re, rd_im;
    wire done, done_bank, done_coh;
    wire signed [39:0] nre, nim;
    wire [39:0] ex, ep;
    hdz_sb_in sbi (.clk(clk), .in_v(in_v), .in_pos(pos), .in_re(re), .in_im(im), .in_off(off), .in_resync(resync),
                   .kshift(-4'sd1), .rd_bank(rd_bank), .rd_addr(rd_addr), .rd_re(rd_re), .rd_im(rd_im), .done(done),
                   .done_bank(done_bank), .done_coherent(done_coh), .num_re(nre), .num_im(nim), .ex(ex), .ep(ep));
    wire slot_v, sym_v, sym_hi, sym_data, sym_frame, sym_special, busy;
    wire [3:0] slot;
    wire [31:0] sym_t;
    wire [4:0] sym_off;
    hdz_sb_pass sbp (.clk(clk), .sb_done(done), .sb_bank(done_bank), .sb_coherent(done_coh), .num_re(nre),
                     .num_im(nim), .ex(ex), .ep(ep), .rd_bank(rd_bank), .rd_addr(rd_addr), .rd_re(rd_re), .rd_im(rd_im),
                     .slot_v(slot_v), .slot(slot), .sym_v(sym_v), .sym_t(sym_t), .sym_hi(sym_hi), .sym_data(sym_data),
                     .sym_frame(sym_frame), .sym_special(sym_special), .sym_off(sym_off), .busy(busy));
    integer fin, fout, n, a, b, o, r, nsym, s, k, kw, ph, clocks, nslot, overruns, maxbusy, busyc;
    reg [3:0] slots [0:1023];
    always @(posedge clk) begin
        if (slot_v) begin slots[nslot] = slot; nslot = nslot + 1; end
        if (sym_v) begin
            $fwrite(fout, "%0d %0d %0d %0d %0d %0d %0d\n", sym_t, sym_hi, sym_data, sym_frame, sym_special, sym_off, nslot);
            for (kw = 0; kw < nslot; kw = kw + 1) $fwrite(fout, "%h", slots[kw]);
            $fwrite(fout, "\n");
            nslot = 0;
        end
        if (done && busy) overruns = overruns + 1;
        busyc = busy ? busyc + 1 : 0;
        if (busyc > maxbusy) maxbusy = busyc;
    end
    initial begin
        nslot = 0; overruns = 0; maxbusy = 0; busyc = 0;
        fin = $fopen("hdz_sb_in.txt", "r");
        fout = $fopen("hdz_sb_out.txt", "w");
        n = $fscanf(fin, "%d\n", nsym);
        for (s = 0; s < nsym; s = s + 1) begin
            n = $fscanf(fin, "%d %d\n", o, r);
            off = o;
            resync = r;
            clocks = 0;
            ph = 0;
            for (k = 0; k < 1024; k = k + 1) begin
                n = $fscanf(fin, "%d %d\n", a, b);
                @(negedge clk); clocks = clocks + 1;
                in_v = 0;
                while (ph >= 27) begin ph = ph - 27; @(negedge clk); clocks = clocks + 1; end
                ph = ph + 13;
                re = a; im = b; pos = k; in_v = 1;
            end
            @(negedge clk) in_v = 0;
            while (clocks < 1563) begin @(negedge clk); clocks = clocks + 1; end
        end
        repeat (3000) @(negedge clk);
        $display("overruns %0d, longest busy %0d clocks", overruns, maxbusy);
        $fclose(fout);
        $finish;
    end
endmodule
