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
// Between passes U0 and U1 do the once-a-symbol products.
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
    output wire               busy,
    // the run phase's CORDIC, the front end's (hdz_cordic_svc.v), in its clock: toggle cr_req with cr_x, cr_y
    output reg                cr_req = 0,
    output reg  signed [15:0] cr_x = 0,
    output reg  signed [15:0] cr_y = 0,
    input  wire               cr_ack,
    input  wire        [15:0] cr_ang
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
    reg [11:0] t = 0;
    reg [9:0] since = 0;              // symbols since the frame began, to 1023
    reg [1:0] o0_ph = 0;              // symbols since o0 was set, mod 4
    reg [7:0] run = 0;
    reg [15:0] phi = 0;
    reg have_h = 0;
    reg ib = 0;                       // 1/H's current bank
    reg o0_ok = 0;
    reg [4:0] o0 = 0;
    reg signed [29:0] score [0:3];
    integer k1;
    initial for (k1 = 0; k1 < 4; k1 = k1 + 1) score[k1] = 0;
    reg hi = 0, tracking = 0, boost_on = 0, clear_z = 0;
    reg [4:0] off = 0;
    reg [9:0] j = 0;
    reg signed [11:0] lc_phi = 0, ls_phi = 0;
    reg coh = 0, pending = 0;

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

    // ---- the run's phase: the coherence sum shifted under 2^15 as the model does, then the front end's CORDIC
    reg signed [39:0] nx = 0, ny = 0;
    reg [1:0] ack_s = 0;
    reg ack_seen = 0;
    reg phi_got = 0;
    reg [15:0] phi_ang = 0;

    // ---- the pilots' inverses, in order, shifted in at the top; per-segment records for the pass
    (* syn_ramstyle = "block_ram" *) reg [33:0] pcm [0:31];       // {re, im}, written in pilot order
    reg [4:0] pw = 0;
    reg signed [16:0] pv_r = 0, pv_i = 0;     // the segment's lower pilot
    // per segment, from its upper pilot down: {the pilot's inverse re 17, im 17; the step a bin, 2^-16, re 30, im 30}
    (* syn_ramstyle = "block_ram" *) reg [93:0] rec_m [0:31];
    reg [4:0] rec_a = 0;
    reg [93:0] rec_q = 0;
    always @(posedge clk) rec_q <= rec_m[rec_a];
    reg signed [16:0] c_hi_r = 0, c_hi_i = 0, c_lo_r = 0, c_lo_i = 0, cur_r = 0, cur_i = 0;
    reg signed [29:0] cur_dr = 0, cur_di = 0;
    reg signed [35:0] acc_r = 0, acc_i = 0;
    reg [4:0] seg = 0;

    // ---- the once-a-symbol products, on U0 and U1 while no pass runs
    reg signed [17:0] v0a = 0, v0b = 0, v1a = 0, v1b = 0;
    wire signed [35:0] v0, v1;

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
    reg signed [11:0] kk_i = 0;      // the bin in S3, whose inverse goes into S4 at the beat's end
    wire signed [35:0] ck_r = kk_i >= 444 ? c_hi_r : kk_i <= -444 ? c_lo_r : cur_r + (acc_r >>> 16);
    wire signed [35:0] ck_i = kk_i >= 444 ? c_hi_i : kk_i <= -444 ? c_lo_i : cur_i + (acc_i >>> 16);

    // tag: {mode 2, act, pilot, vneg, upd, keep, bsel, bcls 2, kk 12}
    localparam TW = 22, DL = 15;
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
    reg [7:0] rb_addr = 0;
    reg [9:0] rb_q = 0;
    always @(posedge clk) rb_q <= rom[rb_addr];

    // ---- stage registers (sN: the inputs of stage N)
    // MAIN and PRE; ACC shares S0-S2
    reg signed [12:0] s1_xr = 0, s1_xi = 0;
    reg signed [15:0] s1_ir = 0, s1_ii = 0;       // 1/H; ACC: the turn by phi
    reg signed [4:0] s1_e = 0, s2_e = 0;
    reg [5:0] s3_sh = 0;              // e1's shift, 15 + the exponent (63 for -1: all sign)
    reg signed [16:0] s4_cr = 0, s4_ci = 0;
    reg signed [29:0] s2_k1 = 0, s2_k2 = 0, s2_k3 = 0;
    reg signed [30:0] s3_ri = 0;
    reg signed [15:0] s4_e1r = 0, s4_e1i = 0;
    reg signed [16:0] s4_qr = 0, s4_qi = 0, s5_qr = 0, s5_qi = 0;    // PRE: q = e1 v
    reg signed [34:0] s5_k1 = 0, s5_k2 = 0, s5_k3 = 0;
    // E (PRE: q) from S6 on
    reg signed [16:0] s6_er = 0, s6_ei = 0, s7_er = 0, s7_ei = 0, s8_er = 0, s8_ei = 0;
    reg signed [17:0] s6_wr = 0, s6_wi = 0;
    wire signed [17:0] w13_r, w13_i;
    beat_delay #(.W(36), .N(7)) wdly (.clk(clk), .ph(ph), .din({s6_wr, s6_wi}), .dout({w13_r, w13_i}));
    reg signed [34:0] s7_a = 0, s7_b = 0, s7_c = 0, s7_d = 0;
    reg [33:0] s7_m1 = 0, s7_m2 = 0;
    reg signed [15:0] s8_zr = 0, s8_zi = 0;
    reg [5:0] s8_bl = 0, s9_bl = 0;
    reg signed [16:0] s9_xr = 0, s9_xi = 0, s10_xr = 0, s10_xi = 0;
    reg signed [26:0] s9_pr = 0, s9_pi = 0;
    reg signed [26:0] s10_rr = 0, s10_ri = 0;
    reg signed [16:0] s10_lr = 0, s10_li = 0;
    reg signed [7:0] s10_sh = 0;
    reg s10_or = 0, s10_oi = 0, s10_zr = 0, s10_zi = 0, s10_sr = 0, s10_si = 0;
    reg signed [16:0] s11_ur = 0, s11_ui = 0, s11_xr = 0, s11_xi = 0;
    reg signed [35:0] s12_k1 = 0, s12_k2 = 0, s12_k3 = 0;
    reg signed [21:0] s13_gr = 0, s13_gi = 0;
    // ACC
    reg signed [17:0] a1_zr = 0, a1_zi = 0, a2_zr = 0, a2_zi = 0, a3_zr = 0, a3_zi = 0;
    reg signed [17:0] a3_ar = 0, a3_ai = 0;
    reg signed [17:0] a4_zr = 0, a4_zi = 0, a5_zr = 0, a5_zi = 0;
    reg signed [35:0] a5_d1 = 0, a5_d2 = 0;
    reg signed [17:0] zp_r = 0, zp_i = 0;
    reg walk_neg = 0;
    reg signed [18:0] a6_hr = 0, a6_hi = 0;
    reg signed [4:0] a8_e = 0, a9_e = 0, a10_e = 0, a11_e = 0, a12_e = 0, a13_e = 0;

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
    wire signed [17:0] l_ab = s11_xr + s11_xi, l_dc = s11_ui - s11_ur, l_cd = s11_ur + s11_ui;
    wire signed [17:0] rq_b = {8'd0, rb_q};
    integer ku;
    wire scalar = st == S_DEC || st == S_FIT || st == S_POST;
    assign v0 = up[0];
    assign v1 = up[1];
    always @(*) begin
        for (ku = 0; ku < 9; ku = ku + 1) begin ua[ku] = 0; ub[ku] = 0; end
        // e1 = X (1/H), ACC: X turned by -phi: S1. The reciprocal's products: S8, second clock
        ua[0] = ph ? s1_xi : s1_ir;      ub[0] = ph ? m_icd : m_xab;
        ua[1] = ph ? -s8_ei : s1_xr;     ub[1] = ph ? rq_b : m_idc;
        ua[3] = ph ? s8_er : s4_e1r;     ub[3] = ph ? rq_b : m_cdc;
        // |E|^2 (PRE: |q|^2, ACC: |H|^2): S6
        ua[6] = ph ? s6_ei : s6_er;      ub[6] = ph ? s6_ei : s6_er;
        if (scalar) begin
            ua[0] = v0a;                     ub[0] = v0b;
            ua[1] = v1a;                     ub[1] = v1b;
        end
        if (mode != M_ACC) begin
            // E = e1 c: S4
            ua[2] = ph ? s4_e1i : s4_cr;     ub[2] = ph ? m_ccd : m_eab;
            // z = E w, |E|^2: S6
            ua[4] = s6_er;                   ub[4] = ph ? s6_wi : s6_wr;
            ua[5] = s6_ei;                   ub[5] = ph ? s6_wr : s6_wi;
            // the step, err u: S11
            ua[7] = ph ? s11_xi : s11_ur;    ub[7] = ph ? l_cd : l_ab;
            ua[8] = s11_xr;                  ub[8] = l_dc;
        end else begin
            // the walk's dot product: S4, first clock
            ua[2] = a4_zr;                   ub[2] = zp_r;
            if (!ph) begin ua[3] = a4_zi;    ub[3] = zp_i; end
        end
    end

    // the beat's stages hold still over both clocks, so each re/im pair shares one shifter: re on the first clock,
    // held, im on the second, both taken as the beat ends
    // the shifter's input from a register, re as S3 loads and im the clock after, so the path starts at the shift
    reg signed [30:0] e1_in = 0;
    always @(posedge clk) e1_in <= ph ? s2_k1 - s2_k3 : s3_ri;
    wire signed [15:0] e1_x = sat16(e1_in >>> s3_sh);
    reg signed [15:0] e1_rh = 0;
    always @(posedge clk) if (!ph) e1_rh <= e1_x;
    wire signed [15:0] e1_r = e1_rh, e1_i = e1_x;
    wire signed [7:0] u_sh = mode == M_PRE ? 8'sd14 : mode == M_ACC ? 8'sd20 : 8'sd16;
    // u's shift: right by u_n when not negative, left by u_l when it is
    wire signed [7:0] u_shift = $signed({2'b0, s9_bl}) - u_sh;
    wire [4:0] u_n = u_shift > 26 ? 5'd26 : u_shift[4:0];
    wire [7:0] u_l = -u_shift;
    wire signed [26:0] u_in = ph ? s9_pi : s9_pr;
    wire signed [26:0] u_rx = u_in >>> u_n;
    wire signed [16:0] u_lx = u_in[16:0] << u_l[4:0];
    wire u_ox = u_shift < -16 || {2'b0, bitlen({9'd0, u_in[26] ? ~u_in : u_in})} + u_l > 16;
    reg signed [26:0] u_rh = 0;
    reg signed [16:0] u_lh = 0;
    reg u_oh = 0;
    always @(posedge clk) if (!ph) begin u_rh <= u_rx; u_lh <= u_lx; u_oh <= u_ox; end
    // |E|^2 (PRE: |q|^2) and its table index (S7)
    wire [34:0] e_m = s7_m1 + s7_m2;
    wire [5:0] em_bl = bitlen(e_m == 0 ? 36'd1 : {1'b0, e_m});
    // the sign walk (ACC S5)
    wire signed [36:0] dot = a5_d1 + a5_d2;
    wire w_flip = dot != 0 && (dot < 0) != walk_neg;
    wire h_neg = `T_PILOT(tag[5]) ? `T_VNEG(tag[5]) : w_flip;
    // H to 15 bits: its larger part's length (ACC S6), then the shift (S7)
    wire [17:0] h_ar = a6_hr < 0 ? -a6_hr : a6_hr, h_ai = a6_hi < 0 ? -a6_hi : a6_hi;
    wire [17:0] h_big = h_ar > h_ai ? h_ar : h_ai;
    wire [5:0] h_bl = bitlen(h_big == 0 ? 36'd1 : {18'd0, h_big});
    reg signed [18:0] a7_hr = 0, a7_hi = 0;
    reg signed [5:0] a7_e6 = 0;
    wire signed [18:0] h_in = ph ? a7_hi : a7_hr;
    wire signed [33:0] h_x = a7_e6 >= 0 ? h_in >>> a7_e6 : h_in <<< (-a7_e6);
    reg signed [15:0] h_rh = 0;
    always @(posedge clk) if (!ph) h_rh <= h_x[15:0];
    wire signed [15:0] h_wr = h_rh, h_wi = h_x[15:0];
    // decisions (MAIN S8)
    function signed [16:0] level(input signed [15:0] v);
        level = v > LV_T ? LV_2A : v < -LV_T ? -LV_2A : v >= 0 ? LV_A : -LV_A;
    endfunction
    wire big_r = s8_zr > LV_T || s8_zr < -LV_T, big_i = s8_zi > LV_T || s8_zi < -LV_T;
    reg [31:0] scr_hp = 0, scr_lp = 0;
    reg signed [16:0] n_spec = 0;     // special-like slots times 45, less others times 55
    // boosts
    reg [16:0] bsum [0:3];            // saturating: the terms are never negative, so it is the model's min at the end
    integer k3;
    initial for (k3 = 0; k3 < 4; k3 = k3 + 1) bsum[k3] = 0;
    wire [17:0] emag = (s7_er < 0 ? -s7_er : s7_er) + (s7_ei < 0 ? -s7_ei : s7_ei);
    wire [17:0] bsum_n = bsum[`T_BCLS(tag[7])] + emag;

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
            // S1: e1's products (ACC: the turn's)
            s2_k1 <= uh[0];
            s2_k2 <= uh[1];
            s2_k3 <= up[0];
            s2_e <= s1_e;
            // S2
            s3_ri <= s2_k1 + s2_k2;
            s3_sh <= s2_e == -5'sd16 ? 6'd63 : 6'd15 + {s2_e[4], s2_e};
            // S3: e1; PRE: q = e1 v
            s4_e1r <= e1_r;
            s4_e1i <= e1_i;
            s4_cr <= sat17(ck_r);
            s4_ci <= sat17(ck_i);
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
            s6_er <= mode == M_PRE ? s5_qr : mode == M_ACC ? h_wr : sat17s((s5_k1 - s5_k3) >>> 11);
            s6_ei <= mode == M_PRE ? s5_qi : mode == M_ACC ? h_wi : sat17s((s5_k1 + s5_k2) >>> 11);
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
            if (st == S_FIT) for (kd = 0; kd < 4; kd = kd + 1) bsum[kd] <= 0;
            else if (`T_MODE(tag[7]) == M_MAIN && `T_BSEL(tag[7])) bsum[`T_BCLS(tag[7])] <= bsum_n[17] ? 17'h1ffff : bsum_n[16:0];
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
            // S9, S10: u = 2^24 conj(E) / |E|^2 (PRE: the pilot's inverse, 2^22 / q; ACC: 1/H, 2^28 / H at 15 bits),
            // shifted, then saturated to 17 bits
            s10_sh <= u_shift;
            s10_rr <= u_rh;
            s10_ri <= u_rx;
            s10_lr <= u_lh;
            s10_li <= u_lx;
            s10_or <= u_oh;
            s10_oi <= u_ox;
            s10_zr <= s9_pr == 0;
            s10_zi <= s9_pi == 0;
            s10_sr <= s9_pr[26];
            s10_si <= s9_pi[26];
            s10_xr <= s9_xr;
            s10_xi <= s9_xi;
            s11_ur <= s10_sh >= 0 ? sat17(s10_rr) : s10_zr ? 17'sd0 : s10_or ? {s10_sr, {16{~s10_sr}}} : s10_lr;
            s11_ui <= s10_sh >= 0 ? sat17(s10_ri) : s10_zi ? 17'sd0 : s10_oi ? {s10_si, {16{~s10_si}}} : s10_li;
            s11_xr <= s10_xr;
            s11_xi <= s10_xi;
            // S11: the step's products, err u
            s12_k1 <= uh[7];
            s12_k2 <= uh[8];
            s12_k3 <= up[7];
            // S12: the step
            s13_gr <= (s12_k1 - s12_k3) >>> 14;
            s13_gi <= (s12_k1 + s12_k2) >>> 14;
            // S13: the tap
            if (`T_MODE(tag[13]) == M_MAIN && `T_UPD(tag[13]) && tracking) begin
                wr_m[`T_ADDR(tag[13])] <= sat18(w13_r + s13_gr);
                wi_m[`T_ADDR(tag[13])] <= sat18(w13_i + s13_gi);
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
            // S6: H's length; S7: H to 15 bits, into S6-S9 as E; its exponent alongside
            a7_hr <= a6_hr;
            a7_hi <= a6_hi;
            a7_e6 <= $signed({1'b0, h_bl}) - 6'sd15;
            a8_e <= a7_e6[4:0];
            a9_e <= a8_e;
            a10_e <= a9_e;
            a11_e <= a10_e;
            a12_e <= a11_e;
            a13_e <= a12_e;
            // S13: 1/H into the spare bank
            if (`T_MODE(tag[13]) == M_ACC && `T_ACT(tag[13])) inv_m[{~ib, `T_ADDR(tag[13])}] <= {s11_ur[15:0], s11_ui[15:0], a13_e};
        end
    end
    // ---- the sequencer: steps at the end of a beat; sb_done, pilot inverses and the CORDIC are caught every clock
    // the coherence test's operands, shifted together until all are under 2^17 (judged on magnitudes)
    reg signed [27:0] da = 0, db = 0;
    reg [27:0] dce = 0, dcp = 0;
    wire dec_big = big17(da) || big17(db) || dce[27:17] != 0 || dcp[27:17] != 0;
    // |v| >= 2^15: v's bits from 15 up don't all match, or v is -2^15
    function big15(input signed [39:0] v);
        big15 = !(&v[39:15] || ~|v[39:15]) || (&v[39:15] && v[14:0] == 0);
    endfunction
    function big17(input signed [27:0] v);
        big17 = !(&v[27:17] || ~|v[27:17]) || (&v[27:17] && v[16:0] == 0);
    endfunction
    wire nx_big = big15(nx) || big15(ny);
    reg signed [43:0] p_aa = 0;       // |a + jb|^2 64 less 23 ce cp, a term a beat
    wire signed [43:0] v0w = v0;
    reg signed [15:0] cm [0:3];
    reg signed [17:0] bval [0:3];
    reg signed [29:0] best_v = 0;
    reg [1:0] best = 0;
    integer kt;
    reg [4:0] fq = 0;
    reg [33:0] pcur = 0;
    always @(posedge clk) pcur <= pcm[fq + 1'd1];
    wire signed [16:0] pcur_r = pcur[33:17], pcur_i = pcur[16:0];
    always @(posedge clk) begin
        sym_v <= 0;
        ack_s <= {ack_s[0], cr_ack};
        // hdz_sb_in holds the sums until its next symbol ends, a symbol after this one
        if (sb_done) pending <= 1;
        if (ack_s[1] != ack_seen) begin ack_seen <= ack_s[1]; phi_got <= 1; phi_ang <= cr_ang; end
        // PRE S11: the pilot's inverse, in order; the first and last also kept for the ends
        if (ph && `T_MODE(tag[11]) == M_PRE) begin
            pcm[pw] <= {s11_ur, s11_ui};
            pw <= pw + 1'd1;
            if (pw == 0) begin c_lo_r <= s11_ur; c_lo_i <= s11_ui; pv_r <= s11_ur; pv_i <= s11_ui; end
            if (pw == 23) begin c_hi_r <= s11_ur; c_hi_i <= s11_ui; end
        end
        // the interpolation follows the bins into S4
        if (ph && `T_MODE(tag[3]) == M_MAIN) begin
            kk_i <= kk_i - 1'd1;
            if (kk_i - 1 == cont_pos(seg) && seg != 0) begin
                seg <= seg - 1'd1;
                {cur_r, cur_i, cur_dr, cur_di} <= rec_q;
                acc_r <= 0;
                acc_i <= 0;
                rec_a <= rec_a - 1'd1;
            end else begin
                acc_r <= acc_r + cur_dr;
                acc_i <= acc_i + cur_di;
            end
        end
        if (ph) case (st)
            S_IDLE: if (pending) begin
                pending <= 0;
                rd_bank <= sb_bank;
                coh <= sb_coherent;
                nx <= num_re;
                ny <= num_im;
                da <= num_re >>> 12;
                db <= num_im >>> 12;
                dce <= ex >> 12;
                dcp <= ep >> 12;
                st <= S_DEC;
                step <= 0;
            end
            S_DEC: case (step)
                0: if (dec_big) begin
                    da <= da >>> 1;
                    db <= db >>> 1;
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
                    p_aa <= (v0 + v1) <<< 6;
                    v0a <= dce;
                    v0b <= dcp;
                    step <= 2;
                end
                2: begin p_aa <= p_aa - (v0w <<< 4); step <= 3; end
                3: begin p_aa <= p_aa - (v0w <<< 2); step <= 4; end
                4: begin p_aa <= p_aa - (v0w <<< 1); step <= 5; end
                5: begin p_aa <= p_aa - v0w; step <= 6; end
                6: begin
                    hi <= coh && p_aa > 0;
                    sym_t <= {20'd0, t};
                    if (coh && p_aa > 0) begin
                        clear_z <= run == 0;
                        if (run == 0) phi <= 0;
                        step <= 0;
                        st <= S_PHI;
                    end else begin
                        sym_frame <= coh && run >= RUN_MIN;
                        if (coh && run >= RUN_MIN) begin
                            since <= 0;
                            have_h <= 1;
                            ib <= ~ib;
                        end
                        run <= 0;
                        tracking <= o0_ok;
                        off <= (o0 - {o0_ph, 3'd0}) & 5'd31;
                        if (have_h || (coh && run >= RUN_MIN)) begin
                            j <= coh && run >= RUN_MIN ? 10'd0 : since;
                            boost_on <= !o0_ok && (coh && run >= RUN_MIN || since < ND);
                            mode <= M_PRE;
                            pq <= 0;
                            pw <= 0;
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
                    cr_x <= nx[15:0];
                    cr_y <= ny[15:0];
                    cr_req <= ~cr_req;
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
                if (mode == M_PRE) begin
                    if (pq == 23) begin st <= S_DRAIN; drain <= 0; end
                    else begin pq <= pq + 1'd1; kk <= cont_pos(pq + 1'd1); end
                end else begin
                    if (is_pilot && pq != 0) pq <= pq - 1'd1;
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
                // per segment: its upper pilot's inverse, and the step a bin down from it, in 2^-16
                0: begin
                    v0a <= pv_r - pcur_r;
                    v0b <= gap_k(fq);
                    v1a <= pv_i - pcur_i;
                    v1b <= gap_k(fq);
                    step <= 1;
                end
                1: begin
                    rec_m[fq] <= {pcur_r, pcur_i, v0[29:0], v1[29:0]};
                    pv_r <= pcur_r;
                    pv_i <= pcur_i;
                    if (fq == 22) begin rec_a <= 22; step <= 2; end
                    else begin fq <= fq + 1'd1; step <= 0; end
                end
                2: step <= 3;      // the record's read
                3: begin
                    kk_i <= 444;
                    seg <= 22;
                    {cur_r, cur_i, cur_dr, cur_di} <= rec_q;
                    acc_r <= 0;
                    acc_i <= 0;
                    rec_a <= 21;
                    pq <= 23;
                    kk <= 444;
                    mode <= M_MAIN;
                    st <= S_ISSUE;
                end
            endcase
            S_POST: begin
                // a class's mean, its sum held to 17 bits, times 4 less all four's sum: three times hdzrx's boost;
                // each score takes its class this symbol, (k - j) mod 4, then the argmax, first on ties
                step <= step + 1'd1;
                if (step == 0 || step == 1) begin
                    v0a <= $signed({1'b0, bsum[{step[0], 1'b0}]});
                    v0b <= $signed({1'b0, boost_k({step[0], 1'b0})});
                    v1a <= $signed({1'b0, bsum[{step[0], 1'b1}]});
                    v1b <= $signed({1'b0, boost_k({step[0], 1'b1})});
                end
                if (step == 1 || step == 2) begin
                    cm[2] <= v0 >>> 16;
                    cm[3] <= v1 >>> 16;
                    cm[0] <= cm[2];
                    cm[1] <= cm[3];
                end
                if (step == 3)
                    for (kt = 0; kt < 4; kt = kt + 1) bval[kt] <= (cm[kt] <<< 2) - (cm[0] + cm[1] + cm[2] + cm[3]);
                // turn the bvals so bval[0] is the one score 0 takes
                if (step >= 4 && step < 7 && step - 5'd4 < (5'd4 - j[1:0]) % 4) begin
                    for (kt = 0; kt < 3; kt = kt + 1) bval[kt] <= bval[kt + 1];
                    bval[3] <= bval[0];
                end
                if (step >= 7 && step <= 10) begin
                    score[3] <= boost_on ? score[0] + bval[0] : score[0];
                    for (kt = 0; kt < 3; kt = kt + 1) begin score[kt] <= score[kt + 1]; bval[kt] <= bval[kt + 1]; end
                    bval[3] <= bval[0];
                end
                if (step >= 11 && step <= 14) begin
                    if (step == 11 || score[0] > best_v) begin best_v <= score[0]; best <= step - 5'd11; end
                    for (kt = 0; kt < 3; kt = kt + 1) score[kt] <= score[kt + 1];
                    score[3] <= score[0];
                end
                if (step == 15) begin
                    if (boost_on && j == ND - 1) begin
                        o0 <= 5'd4 + {best, 3'd0};
                        o0_ok <= 1;
                        o0_ph <= j[1:0];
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
                since <= since == 10'd1023 ? since : since + 1'd1;
                o0_ph <= o0_ph + 1'd1;
                mode <= M_NONE;
                st <= S_IDLE;
            end
        endcase
    end
endmodule
