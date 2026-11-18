// Stage B's input (models/hdz_stageb.py, step 1 and the coherence of step 2): the front end's 12-bit bins, in the
// FFT's bit-reversed order, go to natural order shifted by the whole-bin CFO, turned by exp(-j 2 pi n off / 1024) to
// undo the window's timing corrections, and into one of two symbol buffers. Meanwhile each bin is compared with the
// same bin of the symbol before: sum X conj(P), |X|^2 and |P|^2 over the active bins. At the symbol's end `done`
// gives the sums and the buffer it filled. A second read port lets stage B's pass read the finished symbol.
module hdz_sb_in (
    input  wire               clk,
    input  wire               in_v,
    input  wire        [9:0]  in_pos,
    input  wire signed [11:0] in_re,
    input  wire signed [11:0] in_im,
    input  wire        [11:0] in_off,      // the symbol's window offset (with its first bin)
    input  wire               in_resync,
    input  wire signed [3:0]  kshift,
    // the pass's read port: bank and bin index (bin + 512)
    input  wire               rd_bank,
    input  wire        [9:0]  rd_addr,
    output reg  signed [12:0] rd_re = 0,
    output reg  signed [12:0] rd_im = 0,
    output reg                done = 0,
    output reg                done_bank = 0,
    output reg                done_coherent = 0,   // a symbol before it, and no resync between
    output reg  signed [39:0] num_re = 0,
    output reg  signed [39:0] num_im = 0,
    output reg         [39:0] ex = 0,
    output reg         [39:0] ep = 0
);
    // ---- s0: natural index, bin, table index
    function [9:0] bitrev(input [9:0] p);
        integer b;
        for (b = 0; b < 10; b = b + 1) bitrev[b] = p[9 - b];
    endfunction
    wire [9:0] n = bitrev(in_pos);
    wire signed [11:0] n_s = n[9] ? $signed({2'b11, n}) : $signed({2'b00, n});
    wire signed [11:0] bin = n_s - kshift;                    // the bin this natural index lands on
    wire signed [11:0] idx12 = bin + 12'sd512;       // mod 1024, as the model wraps
    wire [21:0] noff = n * in_off;
    wire [9:0] t_idx = -noff[9:0];
    reg [23:0] lut [0:1023];
    initial $readmemh("fpga/rtl/hdz_nco.hex", lut);
    reg [23:0] lut_q = 0;
    reg s1_v = 0, s1_first = 0, s1_last = 0, s1_ok = 0;
    reg [9:0] s1_i = 0;
    reg signed [11:0] s1_re = 0, s1_im = 0;
    reg s1_resync = 0;
    always @(posedge clk) begin
        s1_v <= in_v;
        if (in_v) begin
            lut_q <= lut[t_idx];
            s1_i <= idx12[9:0];
            s1_ok <= 1'b1;
            s1_re <= in_re;
            s1_im <= in_im;
            s1_first <= in_pos == 0;
            s1_last <= in_pos == 1023;
            s1_resync <= in_resync;
        end
    end

    // ---- s1: turn (Q11 table, rounded)
    wire signed [11:0] lc = lut_q[11:0], ls = lut_q[23:12];
    wire signed [25:0] xr = s1_re * lc - s1_im * ls + 26'sd1024, xi = s1_re * ls + s1_im * lc + 26'sd1024;
    reg s2_v = 0, s2_first = 0, s2_last = 0, s2_ok = 0, s2_resync = 0;
    reg [9:0] s2_i = 0;
    reg signed [12:0] s2_re = 0, s2_im = 0;
    always @(posedge clk) begin
        s2_v <= s1_v;
        if (s1_v) begin
            s2_re <= xr >>> 11;
            s2_im <= xi >>> 11;
            s2_i <= s1_i;
            s2_ok <= s1_ok;
            s2_first <= s1_first;
            s2_last <= s1_last;
            s2_resync <= s1_resync;
        end
    end

    // ---- s2: write the bin; the coherence copy reads the other bank's same bin (one clock, so read at s1)
    reg bank = 0;             // the bank being filled
    reg [25:0] buf_c [0:2047];
    reg [25:0] buf_p [0:2047];
    integer k;
    initial for (k = 0; k < 2048; k = k + 1) begin buf_c[k] = 0; buf_p[k] = 0; end
    reg [25:0] prev_q = 0;
    wire cur_bank = s1_v && s1_first ? ~bank : bank;          // a new symbol starts a new bank
    always @(posedge clk) begin
        prev_q <= buf_c[{~cur_bank, s1_i}];
        if (s2_v && s2_ok) begin
            buf_c[{bank, s2_i}] <= {s2_re, s2_im};
            buf_p[{bank, s2_i}] <= {s2_re, s2_im};
        end
        {rd_re, rd_im} <= buf_p[{rd_bank, rd_addr}];
    end
    always @(posedge clk) if (s1_v && s1_first) bank <= ~bank;

    // ---- s3: sums over the active bins
    wire signed [11:0] b2 = $signed({2'b0, s2_i}) - 12'sd512;
    wire active = s2_ok && b2 >= -444 && b2 <= 444 && !(b2 >= -7 && b2 <= 3);
    wire signed [12:0] pr = prev_q[25:13], pi = prev_q[12:0];
    reg have_prev = 0, coherent = 0;
    reg signed [39:0] a_re = 0, a_im = 0;
    reg [39:0] a_ex = 0, a_ep = 0;
    wire signed [26:0] c_re = s2_re * pr + s2_im * pi, c_im = s2_im * pr - s2_re * pi;
    wire signed [26:0] c_ex = s2_re * s2_re + s2_im * s2_im, c_ep = pr * pr + pi * pi;
    wire signed [39:0] t_re = (s2_first ? 40'sd0 : a_re) + (active ? c_re : 27'sd0);
    wire signed [39:0] t_im = (s2_first ? 40'sd0 : a_im) + (active ? c_im : 27'sd0);
    wire signed [39:0] t_ex = (s2_first ? 40'sd0 : $signed(a_ex)) + (active ? c_ex : 27'sd0);
    wire signed [39:0] t_ep = (s2_first ? 40'sd0 : $signed(a_ep)) + (active ? c_ep : 27'sd0);
    always @(posedge clk) begin
        done <= 0;
        if (s2_v) begin
            a_re <= t_re;
            a_im <= t_im;
            a_ex <= t_ex;
            a_ep <= t_ep;
            if (s2_first) coherent <= have_prev && !s2_resync;
            if (s2_last) begin
                done <= 1;
                done_bank <= bank;
                done_coherent <= s2_first ? have_prev && !s2_resync : coherent;
                num_re <= t_re;
                num_im <= t_im;
                ex <= t_ex;
                ep <= t_ep;
                have_prev <= 1;
            end
        end
    end
endmodule
