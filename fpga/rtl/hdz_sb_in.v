// Stage B's input (models/hdz_stageb.py, step 1 and the coherence of step 2): the front end's 12-bit bins, in the
// FFT's bit-reversed order, go to natural order shifted by the whole-bin CFO, turned by exp(-j 2 pi n off / 1024) to
// undo the window's timing corrections, and into one of two symbol buffers. Meanwhile each bin is compared with the
// same bin of the symbol before: sum X conj(P) and |X|^2 over the active bins; |P|^2 is the symbol before's |X|^2. At
// the symbol's end `done` gives the sums and the buffer it filled. The pass reads the buffer and the NCO table through
// second ports.
//
// Bins come at least two clocks apart: each multiplier serves one bin for two clocks, five in all.
module hdz_sb_in (
    input  wire               clk,
    input  wire               in_v,
    input  wire        [9:0]  in_pos,
    input  wire signed [11:0] in_re,
    input  wire signed [11:0] in_im,
    input  wire        [11:0] in_off,      // the symbol's window offset (with its first bin)
    input  wire               in_resync,
    input  wire signed [3:0]  kshift,
    // the pass's ports: buffer bank and bin index (bin + 512); NCO table index
    input  wire               rd_bank,
    input  wire        [9:0]  rd_addr,
    output reg  signed [12:0] rd_re = 0,
    output reg  signed [12:0] rd_im = 0,
    input  wire        [9:0]  lut_addr,
    output reg         [23:0] lut_q = 0,
    output reg                done = 0,
    output reg                done_bank = 0,
    output reg                done_coherent = 0,   // a symbol before it, and no resync between
    output reg  signed [39:0] num_re = 0,
    output reg  signed [39:0] num_im = 0,
    output reg         [39:0] ex = 0,
    output reg         [39:0] ep = 0
);
    reg [23:0] lut [0:1023];
    initial $readmemh("fpga/rtl/hdz_nco.hex", lut);
    reg [25:0] buff [0:2047];
    integer k;
    initial for (k = 0; k < 2048; k = k + 1) buff[k] = 0;

    // c: natural index, bin, table index; the turn read
    function [9:0] bitrev(input [9:0] p);
        integer b;
        for (b = 0; b < 10; b = b + 1) bitrev[b] = p[9 - b];
    endfunction
    wire [9:0] n = bitrev(in_pos);
    wire signed [11:0] n_s = n[9] ? $signed({2'b11, n}) : $signed({2'b00, n});
    wire signed [11:0] bin = n_s - kshift;
    wire signed [11:0] idx12 = bin + 12'sd512;
    // n off mod 1024, the turn's only bits, as shifted adds rather than a multiplier: pairs of terms at c, their
    // sum and the table read at c+1
    function [9:0] pair(input [1:0] nb, input [9:0] o, input [3:0] sh);
        pair = (nb[0] ? o << sh : 10'd0) + (nb[1] ? o << (sh + 1) : 10'd0);
    endfunction
    reg [9:0] np0 = 0, np1 = 0, np2 = 0, np3 = 0, np4 = 0;
    wire [9:0] noff = np0 + np1 + np2 + np3 + np4;
    wire [9:0] t_idx = -noff;
    reg [23:0] lut_a = 0;
    reg [6:0] v = 0;                  // v[k]: the bin that arrived k + 1 clocks ago
    reg bank = 0;                     // the bank being filled
    reg s0_first = 0, s0_last = 0, s0_resync = 0, s0_bank = 0;
    reg [9:0] s0_i = 0;
    reg signed [11:0] s0_re = 0, s0_im = 0;
    reg s1_first = 0, s1_last = 0, s1_resync = 0, s1_bank = 0;
    reg [9:0] s1_i = 0;
    reg signed [11:0] s1_re = 0, s1_im = 0;
    always @(posedge clk) begin
        v <= {v[5:0], in_v};
        if (in_v) begin
            np0 <= pair(n[1:0], in_off[9:0], 0);
            np1 <= pair(n[3:2], in_off[9:0], 2);
            np2 <= pair(n[5:4], in_off[9:0], 4);
            np3 <= pair(n[7:6], in_off[9:0], 6);
            np4 <= pair(n[9:8], in_off[9:0], 8);
            s0_i <= idx12[9:0];
            s0_re <= in_re;
            s0_im <= in_im;
            s0_first <= in_pos == 0;
            s0_last <= in_pos == 1023;
            s0_resync <= in_resync;
            s0_bank <= in_pos == 0 ? ~bank : bank;
            if (in_pos == 0) bank <= ~bank;
        end
        if (v[0]) begin
            lut_a <= lut[t_idx];
            {s1_i, s1_re, s1_im, s1_first, s1_last, s1_resync, s1_bank} <=
                {s0_i, s0_re, s0_im, s0_first, s0_last, s0_resync, s0_bank};
        end
        lut_q <= lut[lut_addr];
    end

    // c+2, c+3: the turn, (a + jb)(c + jd) as c(a + b) - b(c + d) and c(a + b) + a(d - c), rounded from Q11
    wire signed [11:0] lc = lut_a[11:0], ls = lut_a[23:12];
    wire signed [12:0] ab = s1_re + s1_im, dc = ls - lc, cd = lc + ls;
    reg signed [25:0] k1 = 0, k2 = 0;
    // U0 takes k1 then k3; U1 k2
    wire signed [25:0] u0 = v[1] ? lc * ab : s1_im * cd;
    wire signed [25:0] k3 = u0;
    reg signed [12:0] x_re = 0, x_im = 0;
    reg x_first = 0, x_last = 0, x_resync = 0, x_bank = 0;
    reg [9:0] x_i = 0;
    always @(posedge clk) begin
        if (v[1]) begin
            k1 <= u0;
            k2 <= s1_re * dc;
        end
        if (v[2]) begin
            x_re <= (k1 - k3 + 26'sd1024) >>> 11;
            x_im <= (k1 + k2 + 26'sd1024) >>> 11;
            x_i <= s1_i;
            x_first <= s1_first;
            x_last <= s1_last;
            x_resync <= s1_resync;
            x_bank <= s1_bank;
        end
    end

    // c+4: write; c+5: read the symbol before's bin. Port A does both, port B is the pass's.
    reg signed [12:0] p_re = 0, p_im = 0;
    reg signed [12:0] y_re = 0, y_im = 0;
    reg y_first = 0, y_last = 0, y_resync = 0, y_bank = 0;
    reg [9:0] y_i = 0;
    wire [10:0] a_addr = v[3] ? {x_bank, x_i} : {~x_bank, x_i};
    always @(posedge clk) begin
        if (v[3]) buff[a_addr] <= {x_re, x_im};
        if (v[4]) {p_re, p_im} <= buff[a_addr];
        {rd_re, rd_im} <= buff[{rd_bank, rd_addr}];
        if (v[4]) begin
            y_re <= x_re;
            y_im <= x_im;
            y_i <= x_i;
            y_first <= x_first;
            y_last <= x_last;
            y_resync <= x_resync;
            y_bank <= x_bank;
        end
    end

    // c+6, c+7: X conj(P) as c(a + b) - b(c + d) and c(a + b) + a(d - c) with c + jd = conj(P); |X|^2
    wire signed [11:0] b2 = $signed({2'b0, y_i}) - 12'sd512;
    wire active = b2 >= -444 && b2 <= 444 && !(b2 >= -7 && b2 <= 3);
    wire signed [13:0] yab = y_re + y_im, pdc = -p_im - p_re, pcd = p_re - p_im;
    reg signed [27:0] c1 = 0, c2 = 0, c4 = 0;
    // U2 takes c1 then c3, U3 c2 then c5, U4 c4
    wire signed [27:0] u2 = v[5] ? p_re * yab : y_im * pcd;
    wire signed [27:0] u3 = v[5] ? y_re * pdc : y_im * y_im;
    wire signed [27:0] c3 = u2, c5 = u3;
    reg have_prev = 0, coherent = 0;
    // 878 bins of products under 2^25: 36 bits hold the sums
    reg signed [35:0] a_re = 0, a_im = 0;
    reg [35:0] a_ex = 0, ex_prev = 0;
    wire signed [35:0] t_re = (y_first ? 36'sd0 : a_re) + (active ? c1 - c3 : 28'sd0);
    wire signed [35:0] t_im = (y_first ? 36'sd0 : a_im) + (active ? c1 + c2 : 28'sd0);
    wire signed [35:0] t_ex = (y_first ? 36'sd0 : $signed(a_ex)) + (active ? c4 + c5 : 28'sd0);
    always @(posedge clk) begin
        done <= 0;
        if (v[5]) begin
            c1 <= u2;
            c2 <= u3;
            c4 <= y_re * y_re;
        end
        if (v[6]) begin
            a_re <= t_re;
            a_im <= t_im;
            a_ex <= t_ex;
            if (y_first) coherent <= have_prev && !y_resync;
            if (y_last) begin
                done <= 1;
                done_bank <= y_bank;
                done_coherent <= y_first ? have_prev && !y_resync : coherent;
                num_re <= t_re;
                num_im <= t_im;
                ex <= t_ex;
                ep <= ex_prev;
                ex_prev <= t_ex;
                have_prev <= 1;
            end
        end
    end
endmodule
