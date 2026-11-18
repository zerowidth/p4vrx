// Stage B's per-symbol work after hdz_sb_in, as stage_b() in models/hdz_stageb.py:
// - the training decision;
// - for a training symbol, one pass (ACC) that accumulates Z, walks it and writes 1/H to the spare bank, which
//   becomes current when the run ends;
// - for any other symbol once H exists, a prelude (PRE: e1 and its inverse at the 24 pilots, then the interpolation
//   steps between them) and one pass (MAIN) over bins 444..-444 that equalises, tracks and demaps.
// Slots go out during the pass, the symbol's flags after it.
//
// The passes take a bin every two clocks (a beat). Stages advance at the end of a beat; nine multipliers (U0-U8) each
// serve one stage in each of the beat's two clocks, the first clock's product held, the second's taken as it is.
// Two more (V0, V1) do the once-a-symbol products.
module hdz_sb_pass (
    input  wire               clk,
    input  wire               sb_done,
    input  wire               sb_bank,
    input  wire               sb_coherent,
    input  wire signed [39:0] num_re,
    input  wire signed [39:0] num_im,
    input  wire        [39:0] ex,
    input  wire        [39:0] ep,
    output reg                rd_bank = 0,
    output reg         [9:0]  rd_addr = 0,
    input  wire signed [12:0] rd_re,
    input  wire signed [12:0] rd_im,
    output reg         [9:0]  lut_addr = 0,
    input  wire        [23:0] lut_q,
    output reg                slot_v = 0,
    output reg         [3:0]  slot = 0,
    output reg                sym_v = 0,
    output reg         [31:0] sym_t = 0,
    output reg                sym_hi = 0,
    output reg                sym_data = 0,
    output reg                sym_frame = 0,
    output reg                sym_special = 0,
    output reg         [4:0]  sym_off = 0,
    output wire               busy
);
`include "hdz_sb.vh"
    localparam ND = 409, RUN_MIN = 10;
    localparam M_NONE = 2'd0, M_ACC = 2'd1, M_PRE = 2'd2, M_MAIN = 2'd3;

    // saturation: in range when the bits above the result's all match its sign
    function signed [17:0] sat18(input signed [47:0] v);
        sat18 = &v[47:17] || ~|v[47:17] ? v[17:0] : {v[47], {17{~v[47]}}};
    endfunction
    function signed [16:0] sat17(input signed [47:0] v);
        sat17 = &v[47:16] || ~|v[47:16] ? v[16:0] : {v[47], {16{~v[47]}}};
    endfunction
    // symmetric: -65535 at the bottom, so -Er - Ei fits 18 bits
    function signed [16:0] sat17s(input signed [47:0] v);
        sat17s = &v[47:16] && v[15:0] != 0 || ~|v[47:16] ? v[16:0] : {v[47], {15{~v[47]}}, 1'b1};
    endfunction
    function signed [15:0] sat16(input signed [47:0] v);
        sat16 = &v[47:15] || ~|v[47:15] ? v[15:0] : {v[47], {15{~v[47]}}};
    endfunction
    function [5:0] bitlen(input [35:0] v);
        integer b;
        begin
            bitlen = 0;
            for (b = 0; b < 36; b = b + 1) if (v[b]) bitlen = b + 1;
        end
    endfunction
    // the reciprocal table's index: m's top 9 bits, less the leading one
    function [7:0] mant(input [35:0] m, input [5:0] bl);
        mant = bl >= 9 ? m >> (bl - 9) : m << (9 - bl);
    endfunction
    // p shifted right by sh (left if negative), saturated to 20 bits
    function signed [19:0] shift_sat20(input signed [27:0] p, input signed [7:0] sh);
        reg signed [27:0] r;
        reg signed [47:0] l;
        reg [4:0] n;
        begin
            n = sh > 27 ? 5'd27 : sh[4:0];
            r = p >>> n;
            l = $signed({{20{p[27]}}, p}) <<< (sh < -20 ? 5'd20 : -sh[4:0]);
            if (sh >= 0) shift_sat20 = sat20(r);
            else if (sh < -20 && p != 0) shift_sat20 = {p[27], {19{~p[27]}}};
            else shift_sat20 = sat20(l);
        end
    endfunction
    function signed [19:0] sat20(input signed [47:0] v);
        sat20 = &v[47:19] || ~|v[47:19] ? v[19:0] : {v[47], {19{~v[47]}}};
    endfunction

    reg ph = 0;                       // the beat's second clock
    always @(posedge clk) ph <= ~ph;

    // ---- memories
    reg signed [17:0] zr_m [0:1023], zi_m [0:1023];
    reg signed [17:0] wr_m [0:1023], wi_m [0:1023];
    reg [36:0] inv_m [0:2047];        // {re 16, im 16, e 5} per bin, two banks
    reg [9:0] rom [0:255];
    integer k0;
    initial begin
        for (k0 = 0; k0 < 1024; k0 = k0 + 1) begin
            zr_m[k0] = 0; zi_m[k0] = 0; wr_m[k0] = 18'sd16384; wi_m[k0] = 0;
        end
        for (k0 = 0; k0 < 2048; k0 = k0 + 1) inv_m[k0] = 0;
        $readmemh("fpga/rtl/hdz_recip.hex", rom);
    end

    // ---- symbol state
    reg [31:0] t = 0;
    reg [7:0] run = 0;
    reg [15:0] phi = 0;
    reg have_h = 0;
    reg ib = 0;                       // 1/H's current bank
    reg [31:0] frame_b = 0, o0_b = 0;
    reg o0_ok = 0;
    reg [4:0] o0 = 0;
    reg signed [29:0] score [0:3];
    integer k1;
    initial for (k1 = 0; k1 < 4; k1 = k1 + 1) score[k1] = 0;
    reg hi = 0, tracking = 0, boost_on = 0, clear_z = 0;
    reg [4:0] off = 0;
    reg [31:0] j = 0;
    reg signed [11:0] lc_phi = 0, ls_phi = 0;
    reg coh = 0, pending = 0;
    reg q_bank = 0, q_coh = 0;
    reg signed [39:0] q_re = 0, q_im = 0;
    reg [39:0] q_ex = 0, q_ep = 0;

    // ---- the sequencer's state
    localparam S_IDLE = 0, S_DEC = 1, S_PHI = 2, S_PHIW = 3, S_PHIL = 4, S_ISSUE = 5, S_DRAIN = 6, S_FIT = 7,
               S_POST = 8, S_EMIT = 9;
    reg [3:0] st = S_IDLE;
    reg [1:0] mode = M_NONE;
    reg signed [11:0] kk = 0;
    reg [4:0] pq = 0;
    reg [4:0] drain = 0;
    reg [4:0] step = 0;
    assign busy = st != S_IDLE || pending;

    // ---- the run's phase: an iterative CORDIC on the coherence sum, shifted under 2^15 first as the model does
    reg c_start = 0;
    reg signed [39:0] nx = 0, ny = 0;
    wire c_done;
    wire [15:0] c_ang;
    hdz_cordic #(.W(18)) cor (.clk(clk), .start(c_start), .x_in(nx), .y_in(ny), .done(c_done), .angle(c_ang),
                              .mag());
    reg phi_got = 0;
    reg [15:0] phi_ang = 0;

    // ---- the pilots' inverses, in order, shifted in at the top; per-segment records for the pass
    reg signed [16:0] pc_r [0:23], pc_i [0:23];
    integer k4;
    initial for (k4 = 0; k4 < 24; k4 = k4 + 1) begin pc_r[k4] = 0; pc_i[k4] = 0; end
    // {base re 17, base im 17, re step a bin 36, re over the gap 36, im step 36, im over the gap 36}
    reg [177:0] rec_m [0:22];
    reg [4:0] rec_a = 0;
    wire [177:0] rec_q = rec_m[rec_a];
    reg signed [16:0] c_hi_r = 0, c_hi_i = 0, c_lo_r = 0, c_lo_i = 0, cur_r = 0, cur_i = 0;
    reg signed [35:0] cur_dr = 0, cur_di = 0, acc_r = 0, acc_i = 0;
    reg [4:0] seg = 0;

    // ---- the once-a-symbol multipliers
    reg signed [17:0] v0a = 0, v0b = 0, v1a = 0, v1b = 0;
    wire signed [35:0] v0 = v0a * v0b, v1 = v1a * v1b;

    // ---- issue
    wire signed [11:0] kk_abs = kk < 0 ? -kk : kk;
    wire is_pilot = mode == M_PRE || kk == cont_pos(pq);
    wire act = kk_abs <= 444 && !(kk >= -7 && kk <= 3);
    wire near_dc = kk >= -11 && kk <= 3;
    wire offm = kk[4:0] == off;
    wire rec = act && !near_dc && !is_pilot && kk_abs <= 443;
    wire upd = act && !is_pilot && !offm;
    wire keep = rec && !offm;
    wire bsel = kk_abs < 300 && !is_pilot && !near_dc && kk[2:0] == 3'd4;
    // the interpolated inverse at kk
    wire signed [35:0] ck_r = kk >= 444 ? c_hi_r : kk <= -444 ? c_lo_r : cur_r + (acc_r >>> 16);
    wire signed [35:0] ck_i = kk >= 444 ? c_hi_i : kk <= -444 ? c_lo_i : cur_i + (acc_i >>> 16);

    // tag: {mode 2, act, pilot, vneg, upd, keep, bsel, bcls 2, kk 12}
    localparam TW = 22, DL = 14;
    reg [TW-1:0] tag0 = 0;
    reg [TW-1:0] tag [1:DL-1];
    integer k2;
    initial for (k2 = 1; k2 < DL; k2 = k2 + 1) tag[k2] = 0;
    `define T_MODE(x) x[21:20]
    `define T_ACT(x) x[19]
    `define T_PILOT(x) x[18]
    `define T_VNEG(x) x[17]
    `define T_UPD(x) x[16]
    `define T_KEEP(x) x[15]
    `define T_BSEL(x) x[14]
    `define T_BCLS(x) x[13:12]
    `define T_ADDR(x) (x[9:0] + 10'd512)

    // ---- memory reads through the beat, held at its end
    reg signed [17:0] zq_r = 0, zq_i = 0, wq_r = 0, wq_i = 0;
    reg [36:0] invq = 0;
    reg [9:0] z_addr = 0, w_addr = 0;
    always @(posedge clk) begin
        zq_r <= zr_m[z_addr];
        zq_i <= zi_m[z_addr];
        invq <= inv_m[{ib, z_addr}];
        wq_r <= wr_m[w_addr];
        wq_i <= wi_m[w_addr];
    end
    reg [7:0] ra_addr = 0, rb_addr = 0;
    reg [9:0] ra_q = 0, rb_q = 0;
    always @(posedge clk) begin
        ra_q <= rom[ra_addr];
        rb_q <= rom[rb_addr];
    end

    // ---- stage registers (sN: the inputs of stage N)
    // MAIN and PRE; ACC shares S0-S2
    reg signed [12:0] s1_xr = 0, s1_xi = 0;
    reg signed [15:0] s1_ir = 0, s1_ii = 0;       // 1/H; ACC: the turn by phi
    reg signed [4:0] s1_e = 0, s2_e = 0, s3_e = 0;
    reg signed [16:0] s0_cr = 0, s0_ci = 0, s1_cr = 0, s1_ci = 0, s2_cr = 0, s2_ci = 0, s3_cr = 0, s3_ci = 0;
    reg signed [16:0] s4_cr = 0, s4_ci = 0;
    reg signed [29:0] s2_k1 = 0, s2_k2 = 0, s2_k3 = 0;
    reg signed [30:0] s3_rr = 0, s3_ri = 0;
    reg signed [15:0] s4_e1r = 0, s4_e1i = 0;
    reg signed [16:0] s4_qr = 0, s4_qi = 0, s5_qr = 0, s5_qi = 0;    // PRE: q = e1 v
    reg signed [34:0] s5_k1 = 0, s5_k2 = 0, s5_k3 = 0;
    // E (PRE: q) from S6 on
    reg signed [16:0] s6_er = 0, s6_ei = 0, s7_er = 0, s7_ei = 0, s8_er = 0, s8_ei = 0;
    reg signed [17:0] s6_wr = 0, s6_wi = 0;
    reg signed [17:0] w_r [7:12], w_i [7:12];
    reg signed [34:0] s7_a = 0, s7_b = 0, s7_c = 0, s7_d = 0;
    reg [33:0] s7_m1 = 0, s7_m2 = 0;
    reg signed [15:0] s8_zr = 0, s8_zi = 0;
    reg [5:0] s8_bl = 0, s9_bl = 0;
    reg signed [16:0] s9_xr = 0, s9_xi = 0, s10_xr = 0, s10_xi = 0;
    reg signed [26:0] s9_pr = 0, s9_pi = 0;
    reg signed [16:0] s10_ur = 0, s10_ui = 0;
    reg signed [35:0] s11_k1 = 0, s11_k2 = 0, s11_k3 = 0;
    reg signed [21:0] s12_gr = 0, s12_gi = 0;
    // ACC
    reg signed [17:0] a1_zr = 0, a1_zi = 0, a2_zr = 0, a2_zi = 0, a3_zr = 0, a3_zi = 0;
    reg signed [17:0] a3_ar = 0, a3_ai = 0;
    reg signed [17:0] a4_zr = 0, a4_zi = 0, a5_zr = 0, a5_zi = 0;
    reg signed [35:0] a5_d1 = 0, a5_d2 = 0;
    reg signed [17:0] zp_r = 0, zp_i = 0;
    reg walk_neg = 0;
    reg signed [18:0] a6_hr = 0, a6_hi = 0;
    reg signed [15:0] a7_hr = 0, a7_hi = 0, a8_hr = 0, a8_hi = 0, a9_hr = 0, a9_hi = 0, a10_hr = 0, a10_hi = 0;
    reg signed [4:0] a7_e = 0, a8_e = 0, a9_e = 0, a10_e = 0, a11_e = 0;
    reg [30:0] a8_m1 = 0, a8_m2 = 0;
    reg [5:0] a9_bl = 0, a10_bl = 0, a11_bl = 0;
    reg [7:0] a9_mm = 0;
    reg signed [25:0] a11_pr = 0, a11_pi = 0;

    // ---- the shared multipliers: operands for the beat's first clock (ph 0) and second (ph 1)
    reg signed [17:0] ua [0:8], ub [0:8];
    wire signed [35:0] up [0:8];
    reg signed [35:0] uh [0:8];          // the first clock's product
    genvar gu;
    generate for (gu = 0; gu < 9; gu = gu + 1) begin : um
        assign up[gu] = ua[gu] * ub[gu];
        always @(posedge clk) if (!ph) uh[gu] <= up[gu];
    end endgenerate
    // (a + jb)(c + jd) as c(a + b) - b(c + d) and c(a + b) + a(d - c)
    wire signed [13:0] m_xab = s1_xr + s1_xi;
    wire signed [16:0] m_idc = s1_ii - s1_ir, m_icd = s1_ir + s1_ii;
    wire signed [16:0] m_eab = s4_e1r + s4_e1i;
    wire signed [17:0] m_cdc = s4_ci - s4_cr, m_ccd = s4_cr + s4_ci;
    wire signed [17:0] l_ab = s10_xr + s10_xi, l_dc = s10_ui - s10_ur, l_cd = s10_ur + s10_ui;
    wire signed [17:0] rq_a = {8'd0, ra_q}, rq_b = {8'd0, rb_q};
    integer ku;
    always @(*) begin
        for (ku = 0; ku < 9; ku = ku + 1) begin ua[ku] = 0; ub[ku] = 0; end
        // e1 = X (1/H), ACC: X turned by -phi: S1. The reciprocal's products: S8, second clock
        ua[0] = ph ? s1_xi : s1_ir;      ub[0] = ph ? m_icd : m_xab;
        ua[1] = ph ? -s8_ei : s1_xr;     ub[1] = ph ? rq_b : m_idc;
        ua[3] = ph ? s8_er : s4_e1r;     ub[3] = ph ? rq_b : m_cdc;
        if (mode != M_ACC) begin
            // E = e1 c: S4
            ua[2] = ph ? s4_e1i : s4_cr;     ub[2] = ph ? m_ccd : m_eab;
            // z = E w, |E|^2: S6
            ua[4] = s6_er;                   ub[4] = ph ? s6_wi : s6_wr;
            ua[5] = s6_ei;                   ub[5] = ph ? s6_wr : s6_wi;
            ua[6] = ph ? s6_ei : s6_er;      ub[6] = ph ? s6_ei : s6_er;
            // the step, err u: S10
            ua[7] = ph ? s10_xi : s10_ur;    ub[7] = ph ? l_cd : l_ab;
            ua[8] = s10_xr;                  ub[8] = l_dc;
        end else begin
            // the walk's dot product: S4
            ua[2] = a4_zr;                   ub[2] = zp_r;
            ua[3] = a4_zi;                   ub[3] = zp_i;
            // |H|^2: S7
            ua[7] = ph ? a7_hi : a7_hr;      ub[7] = ph ? a7_hi : a7_hr;
            // 1/H's table products: S10
            ua[4] = a10_hr;                  ub[4] = rq_a;
            ua[5] = -a10_hi;                 ub[5] = rq_a;
        end
    end

    wire signed [15:0] e1_r = sat16(s3_rr >>> (15 + s3_e)), e1_i = sat16(s3_ri >>> (15 + s3_e));
    // |E|^2 (PRE: |q|^2) and its table index (S7)
    wire [34:0] e_m = s7_m1 + s7_m2;
    wire [5:0] em_bl = bitlen(e_m == 0 ? 36'd1 : {1'b0, e_m});
    // the sign walk (ACC S5)
    wire signed [36:0] dot = a5_d1 + a5_d2;
    wire w_flip = dot != 0 && (dot < 0) != walk_neg;
    wire h_neg = `T_PILOT(tag[5]) ? `T_VNEG(tag[5]) : w_flip;
    // H to 15 bits (ACC S6)
    wire [17:0] h_ar = a6_hr < 0 ? -a6_hr : a6_hr, h_ai = a6_hi < 0 ? -a6_hi : a6_hi;
    wire [17:0] h_big = h_ar > h_ai ? h_ar : h_ai;
    wire [5:0] h_bl = bitlen(h_big == 0 ? 36'd1 : {18'd0, h_big});
    wire signed [5:0] h_e = $signed({1'b0, h_bl}) - 6'sd15;
    wire signed [33:0] h_wr = h_e >= 0 ? a6_hr >>> h_e : a6_hr <<< (-h_e);
    wire signed [33:0] h_wi = h_e >= 0 ? a6_hi >>> h_e : a6_hi <<< (-h_e);
    // H at 15 bits makes |H|^2 29 to 31 bits, or 0 (ACC S8)
    wire [31:0] h_m = a8_m1 + a8_m2;
    // decisions (MAIN S8)
    function signed [16:0] level(input signed [15:0] v);
        level = v > LV_T ? LV_2A : v < -LV_T ? -LV_2A : v >= 0 ? LV_A : -LV_A;
    endfunction
    wire big_r = s8_zr > LV_T || s8_zr < -LV_T, big_i = s8_zi > LV_T || s8_zi < -LV_T;
    reg [31:0] scr_hp = 0, scr_lp = 0;
    reg signed [16:0] n_spec = 0;     // special-like slots times 45, less others times 55
    // boosts
    reg [23:0] bsum [0:3];
    integer k3;
    initial for (k3 = 0; k3 < 4; k3 = k3 + 1) bsum[k3] = 0;
    wire [17:0] emag = (s7_er < 0 ? -s7_er : s7_er) + (s7_ei < 0 ? -s7_ei : s7_ei);

    // ---- the pipeline, a stage a beat
    integer kd;
    always @(posedge clk) begin
        slot_v <= 0;
        if (ph) begin
            for (kd = DL - 1; kd > 1; kd = kd - 1) tag[kd] <= tag[kd - 1];
            tag[1] <= tag0;
            // S0: reads land
            s1_xr <= rd_re;
            s1_xi <= rd_im;
            if (mode == M_ACC) {s1_ir, s1_ii, s1_e} <= {{4{lc_phi[11]}}, lc_phi, {4{ls_phi[11]}}, ls_phi, 5'd0};
            else {s1_ir, s1_ii, s1_e} <= invq;
            s1_cr <= s0_cr;
            s1_ci <= s0_ci;
            // S1: e1's products (ACC: the turn's)
            s2_k1 <= uh[0];
            s2_k2 <= uh[1];
            s2_k3 <= up[0];
            s2_e <= s1_e;
            s2_cr <= s1_cr;
            s2_ci <= s1_ci;
            // S2
            s3_rr <= s2_k1 - s2_k3;
            s3_ri <= s2_k1 + s2_k2;
            s3_e <= s2_e;
            s3_cr <= s2_cr;
            s3_ci <= s2_ci;
            // S3: e1; PRE: q = e1 v
            s4_e1r <= e1_r;
            s4_e1i <= e1_i;
            s4_cr <= s3_cr;
            s4_ci <= s3_ci;
            s4_qr <= `T_VNEG(tag[3]) ? -e1_r : e1_r;
            s4_qi <= `T_VNEG(tag[3]) ? -e1_i : e1_i;
            // S4: E's products; the tap's read address
            s5_k1 <= uh[2];
            s5_k2 <= uh[3];
            s5_k3 <= up[2];
            s5_qr <= s4_qr;
            s5_qi <= s4_qi;
            w_addr <= `T_ADDR(tag[4]);
            // S5: E (PRE: q); the tap
            s6_er <= mode == M_PRE ? s5_qr : sat17s((s5_k1 - s5_k3) >>> 11);
            s6_ei <= mode == M_PRE ? s5_qi : sat17s((s5_k1 + s5_k2) >>> 11);
            s6_wr <= wq_r;
            s6_wi <= wq_i;
            // S6: z's products, |E|^2's
            s7_a <= uh[4];
            s7_b <= uh[5];
            s7_c <= up[4];
            s7_d <= up[5];
            s7_m1 <= uh[6];
            s7_m2 <= up[6];
            s7_er <= s6_er;
            s7_ei <= s6_ei;
            w_r[7] <= s6_wr;
            w_i[7] <= s6_wi;
            for (kd = 8; kd <= 12; kd = kd + 1) begin w_r[kd] <= w_r[kd - 1]; w_i[kd] <= w_i[kd - 1]; end
            if (st == S_FIT) for (kd = 0; kd < 4; kd = kd + 1) bsum[kd] <= 0;
            else if (`T_MODE(tag[7]) == M_MAIN && `T_BSEL(tag[7])) bsum[`T_BCLS(tag[7])] <= bsum[`T_BCLS(tag[7])] + emag;
            // S7: z; the reciprocal's table index
            s8_zr <= sat16((s7_a - s7_b) >>> 14);
            s8_zi <= sat16((s7_c + s7_d) >>> 14);
            s8_er <= s7_er;
            s8_ei <= s7_ei;
            s8_bl <= em_bl;
            rb_addr <= mant({1'b0, e_m}, em_bl);
            // S8: decisions, error, the slot; the reciprocal's products
            s9_xr <= level(s8_zr) - s8_zr;
            s9_xi <= level(s8_zi) - s8_zi;
            s9_pr <= up[3];
            s9_pi <= up[1];
            s9_bl <= s8_bl;
            if (st == S_FIT) begin
                scr_hp <= SEED_HP;
                scr_lp <= SEED_LP;
                n_spec <= 0;
            end else if (`T_MODE(tag[8]) == M_MAIN && `T_KEEP(tag[8]) && tracking) begin
                slot_v <= 1;
                slot <= {big_i ^ ~scr_lp[1], big_r ^ ~scr_lp[0], (s8_zi > 0) ^ scr_hp[1], (s8_zr > 0) ^ scr_hp[0]};
                // the scramblers' recurrence s[r] = s[r-18] ^ s[r-25] ^ s[r-29] ^ s[r-32], two steps
                scr_hp <= {scr_hp[15] ^ scr_hp[8] ^ scr_hp[4] ^ scr_hp[1], scr_hp[14] ^ scr_hp[7] ^ scr_hp[3] ^ scr_hp[0],
                           scr_hp[31:2]};
                scr_lp <= {scr_lp[15] ^ scr_lp[8] ^ scr_lp[4] ^ scr_lp[1], scr_lp[14] ^ scr_lp[7] ^ scr_lp[3] ^ scr_lp[0],
                           scr_lp[31:2]};
                n_spec <= n_spec + (big_r && !big_i ? 17'sd45 : -17'sd55);
            end
            // S9: u = 2^24 conj(E) / |E|^2 (PRE: the pilot's inverse, 2^22 / q), 17 bits
            s10_ur <= sat17(shift_sat20($signed({s9_pr[26], s9_pr}), $signed({2'b0, s9_bl}) - (mode == M_PRE ? 8'sd14 : 8'sd16)));
            s10_ui <= sat17(shift_sat20($signed({s9_pi[26], s9_pi}), $signed({2'b0, s9_bl}) - (mode == M_PRE ? 8'sd14 : 8'sd16)));
            s10_xr <= s9_xr;
            s10_xi <= s9_xi;
            // S10: the step's products, err u
            s11_k1 <= uh[7];
            s11_k2 <= uh[8];
            s11_k3 <= up[7];
            // S11: the step
            s12_gr <= (s11_k1 - s11_k3) >>> 14;
            s12_gi <= (s11_k1 + s11_k2) >>> 14;
            // S12: the tap
            if (`T_MODE(tag[12]) == M_MAIN && `T_UPD(tag[12]) && tracking) begin
                wr_m[`T_ADDR(tag[12])] <= sat18(w_r[12] + s12_gr);
                wi_m[`T_ADDR(tag[12])] <= sat18(w_i[12] + s12_gi);
            end

            // ACC S0
            a1_zr <= zq_r;
            a1_zi <= zq_i;
            // S1
            a2_zr <= a1_zr;
            a2_zi <= a1_zi;
            // S2: the turn
            a3_ar <= (s2_k1 - s2_k3 + 30'sd1024) >>> 11;
            a3_ai <= (s2_k1 + s2_k2 + 30'sd1024) >>> 11;
            a3_zr <= a2_zr;
            a3_zi <= a2_zi;
            // S3: Z
            a4_zr <= sat18((clear_z ? 0 : a3_zr) + a3_ar);
            a4_zi <= sat18((clear_z ? 0 : a3_zi) + a3_ai);
            if (`T_MODE(tag[3]) == M_ACC && `T_ACT(tag[3])) begin
                zr_m[`T_ADDR(tag[3])] <= sat18((clear_z ? 0 : a3_zr) + a3_ar);
                zi_m[`T_ADDR(tag[3])] <= sat18((clear_z ? 0 : a3_zi) + a3_ai);
            end
            // S4: the dot product with the bin before
            a5_d1 <= uh[2];
            a5_d2 <= uh[3];
            a5_zr <= a4_zr;
            a5_zi <= a4_zi;
            if (`T_MODE(tag[4]) == M_ACC && `T_ACT(tag[4])) begin
                zp_r <= a4_zr;
                zp_i <= a4_zi;
            end
            // S5: the walk
            a6_hr <= h_neg ? -a5_zr : a5_zr;
            a6_hi <= h_neg ? -a5_zi : a5_zi;
            if (`T_MODE(tag[5]) == M_ACC && `T_ACT(tag[5])) walk_neg <= h_neg;
            // S6: H to 15 bits
            a7_hr <= h_wr[15:0];
            a7_hi <= h_wi[15:0];
            a7_e <= h_e[4:0];
            // S7: |H|^2's products
            a8_m1 <= uh[7];
            a8_m2 <= up[7];
            a8_hr <= a7_hr;
            a8_hi <= a7_hi;
            a8_e <= a7_e;
            // S8: the table index
            a9_bl <= h_m[30] ? 6'd31 : h_m[29] ? 6'd30 : h_m[28] ? 6'd29 : 6'd1;
            a9_mm <= h_m[30] ? h_m[29:22] : h_m[29] ? h_m[28:21] : h_m[27:20];
            // S9: the table read
            ra_addr <= a9_mm;
            a9_hr <= a8_hr;
            a9_hi <= a8_hi;
            a9_e <= a8_e;
            a10_bl <= a9_bl;
            a10_hr <= a9_hr;
            a10_hi <= a9_hi;
            a10_e <= a9_e;
            // S10: the products
            a11_pr <= up[4];
            a11_pi <= up[5];
            a11_bl <= a10_bl;
            a11_e <= a10_e;
            // S11: 1/H into the spare bank (p is 0 when |H|^2 is)
            if (`T_MODE(tag[11]) == M_ACC && `T_ACT(tag[11]))
                inv_m[{~ib, `T_ADDR(tag[11])}] <= {h_inv(a11_pr, a11_bl), h_inv(a11_pi, a11_bl), a11_e};
        end
    end
    function [15:0] h_inv(input signed [25:0] p, input [5:0] bl);
        reg signed [25:0] w;
        begin
            w = bl == 31 ? p >>> 11 : bl == 30 ? p >>> 10 : p >>> 9;
            h_inv = w[15:0];
        end
    endfunction

    // ---- the sequencer: steps at the end of a beat; sb_done, pilot inverses and the CORDIC are caught every clock
    // the coherence test's operands, shifted together until all are under 2^17 (judged on magnitudes)
    reg signed [27:0] da = 0, db = 0;
    reg [27:0] dma = 0, dmb = 0, dce = 0, dcp = 0;
    wire dec_big = dma[27:17] != 0 || dmb[27:17] != 0 || dce[27:17] != 0 || dcp[27:17] != 0;
    wire nx_big = (nx < 0 ? -nx : nx) >= 40'sd32768 || (ny < 0 ? -ny : ny) >= 40'sd32768;
    reg signed [47:0] p_aa = 0;
    wire [31:0] tf = t - frame_b;
    wire [31:0] t_o0 = t - o0_b;
    reg signed [21:0] cm [0:3], bval [0:3];
    reg signed [23:0] cm_sum = 0;
    reg signed [29:0] best_v = 0;
    wire signed [47:0] v_hl = ($signed({{12{v0[35]}}, v0}) <<< 17) + v1;     // h 2^17 + l, each times K
    reg [1:0] best = 0;
    integer kt;
    reg [4:0] fq = 0;
    wire signed [17:0] dcr = pc_r[1] - pc_r[0], dci = pc_i[1] - pc_i[0];
    reg signed [35:0] t_dr = 0, t_ar = 0;
    always @(posedge clk) begin
        sym_v <= 0;
        c_start <= 0;
        if (sb_done) begin
            pending <= 1;
            q_bank <= sb_bank;
            q_coh <= sb_coherent;
            q_re <= num_re;
            q_im <= num_im;
            q_ex <= ex;
            q_ep <= ep;
        end
        if (c_done) begin phi_got <= 1; phi_ang <= c_ang; end
        // PRE S10: the pilot's inverse shifted in at the top; S_FIT shifts the same way
        if (ph && (`T_MODE(tag[10]) == M_PRE || st == S_FIT && step == 2)) begin
            for (kt = 0; kt < 23; kt = kt + 1) begin pc_r[kt] <= pc_r[kt + 1]; pc_i[kt] <= pc_i[kt + 1]; end
            pc_r[23] <= s10_ur;
            pc_i[23] <= s10_ui;
        end
        if (ph) case (st)
            S_IDLE: if (pending) begin
                pending <= 0;
                rd_bank <= q_bank;
                coh <= q_coh;
                nx <= q_re;
                ny <= q_im;
                da <= q_re >>> 12;
                db <= q_im >>> 12;
                dma <= (q_re < 0 ? -q_re : q_re) >> 12;
                dmb <= (q_im < 0 ? -q_im : q_im) >> 12;
                dce <= q_ex >> 12;
                dcp <= q_ep >> 12;
                st <= S_DEC;
                step <= 0;
            end
            S_DEC: case (step)
                0: if (dec_big) begin
                    da <= da >>> 1;
                    db <= db >>> 1;
                    dma <= dma >> 1;
                    dmb <= dmb >> 1;
                    dce <= dce >> 1;
                    dcp <= dcp >> 1;
                end else begin
                    // |a + jb|^2 64 > 23 ce cp
                    v0a <= da;
                    v0b <= da;
                    v1a <= db;
                    v1b <= db;
                    step <= 1;
                end
                1: begin
                    p_aa <= v0 + v1;
                    v0a <= dce;
                    v0b <= dcp;
                    step <= 2;
                end
                2: begin
                    hi <= coh && (p_aa <<< 6) > 23 * v0;
                    sym_t <= t;
                    if (coh && (p_aa <<< 6) > 23 * v0) begin
                        clear_z <= run == 0;
                        if (run == 0) phi <= 0;
                        step <= 0;
                        st <= S_PHI;
                    end else begin
                        sym_frame <= coh && run >= RUN_MIN;
                        if (coh && run >= RUN_MIN) begin
                            frame_b <= t;
                            have_h <= 1;
                            ib <= ~ib;
                        end
                        run <= 0;
                        tracking <= o0_ok;
                        off <= (o0 - {t_o0[1:0], 3'd0}) & 5'd31;
                        if (have_h || (coh && run >= RUN_MIN)) begin
                            j <= coh && run >= RUN_MIN ? 0 : tf;
                            boost_on <= !o0_ok && (coh && run >= RUN_MIN || tf < ND);
                            mode <= M_PRE;
                            pq <= 0;
                            kk <= cont_pos(0);
                            st <= S_ISSUE;
                        end else st <= S_EMIT;
                    end
                end
            endcase
            S_PHI: case (step)
                // the sum under 2^23, then the CORDIC; the run's phase turned on by its angle
                0: if (nx_big) begin
                    nx <= nx >>> 1;
                    ny <= ny >>> 1;
                end else begin
                    c_start <= 1;
                    phi_got <= 0;
                    step <= 1;
                end
                1: if (phi_got) begin
                    phi <= phi + phi_ang;
                    lut_addr <= -((phi + phi_ang) >> 6);
                    st <= S_PHIW;
                end
            endcase
            S_PHIW: st <= S_PHIL;      // the table read
            S_PHIL: begin
                lc_phi <= lut_q[11:0];
                ls_phi <= lut_q[23:12];
                mode <= M_ACC;
                kk <= 444;
                pq <= 23;
                run <= run == 8'hff ? run : run + 1'd1;
                st <= S_ISSUE;
            end
            S_ISSUE: begin
                rd_addr <= kk[9:0] + 10'd512;
                z_addr <= kk[9:0] + 10'd512;
                tag0 <= {mode, act || mode == M_PRE, is_pilot, cont_neg(pq) && is_pilot, upd, keep, bsel, kk[4:3], kk};
                s0_cr <= sat17(ck_r);
                s0_ci <= sat17(ck_i);
                if (mode == M_PRE) begin
                    if (pq == 23) begin st <= S_DRAIN; drain <= 0; end
                    else begin pq <= pq + 1'd1; kk <= cont_pos(pq + 1'd1); end
                end else begin
                    if (is_pilot && pq != 0) pq <= pq - 1'd1;
                    if (mode == M_MAIN) begin
                        if (kk - 1 == cont_pos(seg) && seg != 0) begin
                            seg <= seg - 1'd1;
                            {cur_r, cur_i, cur_dr, acc_r, cur_di, acc_i} <= rec_q;
                            rec_a <= rec_a - 1'd1;
                        end else begin
                            acc_r <= acc_r - cur_dr;
                            acc_i <= acc_i - cur_di;
                        end
                    end
                    if (kk == -444) begin st <= S_DRAIN; drain <= 0; end
                    else kk <= kk - 1'd1;
                end
            end
            S_DRAIN: begin
                tag0 <= 0;
                drain <= drain + 1'd1;
                if (drain == DL) case (mode)
                    M_ACC: st <= S_EMIT;
                    M_PRE: begin st <= S_FIT; fq <= 0; step <= 0; end
                    default: begin st <= S_POST; step <= 0; end
                endcase
            end
            S_FIT: case (step)
                // per segment, from its lower pilot: the inverse's step a bin and over the gap, in 2^-16
                0: begin
                    if (fq == 0) begin
                        c_lo_r <= pc_r[0];
                        c_lo_i <= pc_i[0];
                        c_hi_r <= pc_r[23];
                        c_hi_i <= pc_i[23];
                    end
                    v0a <= dcr;
                    v0b <= gap_k(fq);
                    v1a <= dcr;
                    v1b <= gap_gk(fq);
                    step <= 1;
                end
                1: begin
                    t_dr <= v0;
                    t_ar <= v1;
                    v0a <= dci;
                    v0b <= gap_k(fq);
                    v1a <= dci;
                    v1b <= gap_gk(fq);
                    step <= 2;
                end
                2: begin
                    rec_m[fq] <= {pc_r[0], pc_i[0], t_dr, t_ar, v0, v1};
                    if (fq == 22) begin rec_a <= 22; step <= 3; end
                    else begin fq <= fq + 1'd1; step <= 0; end
                end
                3: begin
                    seg <= 22;
                    {cur_r, cur_i, cur_dr, acc_r, cur_di, acc_i} <= rec_q;
                    rec_a <= 21;
                    pq <= 23;
                    kk <= 444;
                    mode <= M_MAIN;
                    st <= S_ISSUE;
                end
            endcase
            S_POST: begin
                // a class a beat, the four values in shift registers: cm = bsum K >> 16 (as h 2^17 + l), then
                // bval = cm - ((sum - cm) 21845 >> 16), then each score plus the bval of its class this symbol,
                // then the argmax, first on ties
                step <= step + 1'd1;
                if (step < 4) begin
                    v0a <= $signed({11'd0, bsum[step[1:0]][23:17]});
                    v0b <= $signed({1'b0, boost_k(step[1:0])});
                    v1a <= $signed({1'b0, bsum[step[1:0]][16:0]});
                    v1b <= $signed({1'b0, boost_k(step[1:0])});
                    if (step == 0) cm_sum <= 0;
                end
                if (step >= 1 && step <= 4) begin
                    cm[3] <= v_hl >>> 16;
                    for (kt = 0; kt < 3; kt = kt + 1) cm[kt] <= cm[kt + 1];
                    cm_sum <= cm_sum + (v_hl >>> 16);
                end
                if (step >= 5 && step <= 8) begin
                    v0a <= (cm_sum - cm[0]) >>> 17;
                    v0b <= 18'sd21845;
                    v1a <= $signed({1'b0, cm_sum - cm[0]}) & 18'h1ffff;
                    v1b <= 18'sd21845;
                    for (kt = 0; kt < 3; kt = kt + 1) cm[kt] <= cm[kt + 1];
                    cm[3] <= cm[0];
                end
                if (step >= 6 && step <= 9) begin
                    bval[3] <= cm[3] - (v_hl >>> 16);
                    for (kt = 0; kt < 3; kt = kt + 1) bval[kt] <= bval[kt + 1];
                end
                // turn the bvals so bval[0] is the one score 0 takes: class (k - j) mod 4 for score k
                if (step >= 10 && step < 13 && step - 5'd10 < (5'd4 - j[1:0]) % 4) begin
                    for (kt = 0; kt < 3; kt = kt + 1) bval[kt] <= bval[kt + 1];
                    bval[3] <= bval[0];
                end
                if (step >= 13 && step <= 16) begin
                    if (boost_on) score[3] <= score[0] + bval[0];
                    else score[3] <= score[0];
                    for (kt = 0; kt < 3; kt = kt + 1) begin score[kt] <= score[kt + 1]; bval[kt] <= bval[kt + 1]; end
                    bval[3] <= bval[0];
                end
                if (step >= 17 && step <= 20) begin
                    if (step == 17 || score[0] > best_v) begin best_v <= score[0]; best <= step - 5'd17; end
                    for (kt = 0; kt < 3; kt = kt + 1) score[kt] <= score[kt + 1];
                    score[3] <= score[0];
                end
                if (step == 21) begin
                    if (boost_on && j == ND - 1) begin
                        o0 <= 5'd4 + {best, 3'd0};
                        o0_ok <= 1;
                        o0_b <= frame_b;
                    end
                    st <= S_EMIT;
                end
            end
            S_EMIT: begin
                sym_v <= 1;
                sym_hi <= hi;
                sym_data <= !hi && have_h && tracking;
                if (hi) sym_frame <= 0;
                sym_special <= !hi && have_h && tracking && n_spec > 0;
                sym_off <= off;
                t <= t + 1'd1;
                mode <= M_NONE;
                st <= S_IDLE;
            end
        endcase
    end
endmodule
