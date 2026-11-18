// Stage B's per-symbol work after hdz_sb_in, as stage_b() in models/hdz_stageb.py: the training decision, Z
// accumulation, and for other symbols once H exists a pilot prelude (e1 and CORDIC at the 24 pilots, the phase line
// fit) and one descending pass over bins 444..-444 that walks H, makes 1/H, equalises, tracks and demaps. Slots go
// out during the pass, the symbol's flags after it.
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

    function signed [23:0] sat24(input signed [63:0] v);
        sat24 = v > 64'sd8388607 ? 24'sd8388607 : v < -64'sd8388608 ? -24'sd8388608 : v[23:0];
    endfunction
    function [6:0] bitlen(input [63:0] v);
        integer b;
        begin
            bitlen = 0;
            for (b = 0; b < 64; b = b + 1) if (v[b]) bitlen = b + 1;
        end
    endfunction

    // ---- memories: Z, 1/H, LMS taps (Q14), the NCO table, the descrambler
    reg signed [23:0] zr_m [0:1023], zi_m [0:1023];
    reg signed [31:0] ir_m [0:1023], ii_m [0:1023];
    reg signed [23:0] wr_m [0:1023], wi_m [0:1023];
    reg [23:0] lut [0:1023];
    reg [3:0] scr [0:823];
    integer k0, k1, k2, k3, kd, kb, kt;
    initial begin
        for (k0 = 0; k0 < 1024; k0 = k0 + 1) begin
            zr_m[k0] = 0; zi_m[k0] = 0; ir_m[k0] = 0; ii_m[k0] = 0; wr_m[k0] = 24'sd16384; wi_m[k0] = 0;
        end
        $readmemh("fpga/rtl/hdz_nco.hex", lut);
        $readmemh("fpga/rtl/hdz_sb_scr.hex", scr);
    end

    // ---- symbol state
    reg [31:0] t = 0;
    reg [7:0] run = 0;
    reg [15:0] phi = 0;
    reg have_h = 0;
    reg [4:0] sh = 0;
    reg [24:0] zmax = 0;
    reg [31:0] frame_b = 0, o0_b = 0;
    reg o0_ok = 0;
    reg [4:0] o0 = 0;
    reg signed [47:0] score [0:3];
    initial for (k1 = 0; k1 < 4; k1 = k1 + 1) score[k1] = 0;
    // this symbol
    reg hi = 0, new_h = 0, tracking = 0, boost_on = 0, clear_z = 0;
    reg [4:0] off = 0;
    reg [31:0] j = 0;
    reg signed [11:0] lc_phi = 0, ls_phi = 0;
    reg signed [39:0] n_re = 0, n_im = 0;
    reg [39:0] n_ex = 0, n_ep = 0;
    reg coh = 0;

    // ---- the sequencer
    localparam S_IDLE = 0, S_DEC = 1, S_PHI = 2, S_PHIW = 3, S_PHIL = 4, S_ISSUE = 5, S_DRAIN = 6, S_COR = 7,
               S_CORW = 8, S_FIT = 9, S_POST = 10, S_EMIT = 11;
    reg [3:0] st = S_IDLE;
    reg [1:0] mode = M_NONE;          // the pass being issued
    reg signed [11:0] kk = 0;
    reg [4:0] pq = 0;                 // PRE: the pilot issued; MAIN: the next pilot at or below kk
    reg [4:0] drain = 0;
    assign busy = st != S_IDLE;

    // ---- CORDICs: unit 0 also takes the coherence sum
    reg [3:0] c_start = 0;
    reg signed [39:0] c_x [0:3], c_y [0:3];
    wire [3:0] c_done;
    wire [15:0] c_ang [0:3];
    wire [47:0] c_mag [0:3];
    genvar g;
    generate for (g = 0; g < 4; g = g + 1) begin : cu
        hdz_cordic u (.clk(clk), .start(c_start[g]), .x_in(c_x[g]), .y_in(c_y[g]), .done(c_done[g]),
                      .angle(c_ang[g]), .mag(c_mag[g]));
    end endgenerate
    reg [3:0] c_seen = 0;
    reg [2:0] c_round = 0;

    // ---- pilot prelude results and the fit
    reg signed [31:0] pe_r [0:23], pe_i [0:23];   // e1 times the pilot's value
    reg [15:0] p_ang [0:23];
    reg signed [63:0] p_amp [0:23];
    reg signed [63:0] ph [0:23], res [0:23];
    reg signed [63:0] d_res [0:22], a_res [0:22], d_amp [0:22], a_amp [0:22];
    reg signed [63:0] sum_xph = 0, sum_ph = 0, slope = 0, inter = 0;
    reg [2:0] fit_step = 0;
    reg [4:0] fq = 0;
    wire [15:0] dph_u = p_ang[fq] - p_ang[fq - 1'd1];
    wire signed [15:0] dph = dph_u;
    // interpolation and phase line state for the pass
    reg [4:0] seg = 0;
    reg signed [63:0] acc_r = 0, acc_a = 0, lin = 0;

    // ---- issue: one bin a clock
    wire signed [11:0] kk_abs = kk < 0 ? -kk : kk;
    wire is_pilot = mode == M_PRE || (kk == cont_pos(pq));
    wire act = kk_abs <= 444 && !(kk >= -7 && kk <= 3);
    wire near_dc = kk >= -11 && kk <= 3;
    wire offm = kk[4:0] == off;
    wire rec = act && !near_dc && !is_pilot && kk_abs <= 443;
    wire upd = act && !is_pilot && !offm;
    wire keep = rec && !offm;
    wire bsel = kk_abs < 300 && !is_pilot && !near_dc && kk[2:0] == 3'd4;
    wire signed [63:0] i_res = kk >= 444 ? res[23] : kk <= -444 ? res[0] : res[seg] + (acc_r >>> 16);
    wire signed [63:0] i_amp = kk >= 444 ? p_amp[23] : kk <= -444 ? p_amp[0] : p_amp[seg] + (acc_a >>> 16);
    wire signed [63:0] theta = inter + (lin >>> 16) + i_res;
    wire signed [63:0] a_k = i_amp < 1 ? 64'sd1 : i_amp;
    wire signed [63:0] th6 = theta >>> 6;

    // tag: {mode 2, act, pilot, vneg, upd, keep, bsel, bcls 2, q 5, kk 12}
    localparam TW = 29, DL = 16;
    reg [TW-1:0] tag [0:DL-1];
    reg [9:0] lidx [0:1];
    reg signed [29:0] ak_d [0:DL-1];
    initial for (k2 = 0; k2 < DL; k2 = k2 + 1) begin tag[k2] = 0; ak_d[k2] = 0; end
    `define T_MODE(x) x[28:27]
    `define T_ACT(x) x[26]
    `define T_PILOT(x) x[25]
    `define T_VNEG(x) x[24]
    `define T_UPD(x) x[23]
    `define T_KEEP(x) x[22]
    `define T_BSEL(x) x[21]
    `define T_BCLS(x) x[20:19]
    `define T_Q(x) x[16:12]
    `define T_KK(x) $signed(x[11:0])
    `define T_ADDR(x) (x[9:0] + 10'd512)

    // ---- stage 1: memory reads (rd_re/rd_im from hdz_sb_in, the rest here)
    reg signed [23:0] zq_r = 0, zq_i = 0, wq_r = 0, wq_i = 0;
    reg signed [31:0] iq_r = 0, iq_i = 0;
    reg [23:0] lutq = 0;
    always @(posedge clk) begin
        zq_r <= zr_m[rd_addr];
        zq_i <= zi_m[rd_addr];
        iq_r <= ir_m[rd_addr];
        iq_i <= ii_m[rd_addr];
        wq_r <= wr_m[rd_addr];
        wq_i <= wi_m[rd_addr];
        lutq <= lut[lidx[0]];
    end

    // delay lines for the values read at stage 1
    reg signed [12:0] x_r [2:DL-1], x_i [2:DL-1];
    reg signed [23:0] w_r [2:DL-1], w_i [2:DL-1], z_r [2:DL-1], z_i [2:DL-1];
    reg signed [31:0] inv_r [2:DL-1], inv_i [2:DL-1];
    reg [23:0] lut_d [2:DL-1];
    always @(posedge clk) begin
        x_r[2] <= rd_re; x_i[2] <= rd_im;
        w_r[2] <= wq_r; w_i[2] <= wq_i;
        z_r[2] <= zq_r; z_i[2] <= zq_i;
        inv_r[2] <= iq_r; inv_i[2] <= iq_i;
        lut_d[2] <= lutq;
        for (kd = 3; kd < DL; kd = kd + 1) begin
            x_r[kd] <= x_r[kd - 1]; x_i[kd] <= x_i[kd - 1];
            w_r[kd] <= w_r[kd - 1]; w_i[kd] <= w_i[kd - 1];
            z_r[kd] <= z_r[kd - 1]; z_i[kd] <= z_i[kd - 1];
            inv_r[kd] <= inv_r[kd - 1]; inv_i[kd] <= inv_i[kd - 1];
            lut_d[kd] <= lut_d[kd - 1];
        end
    end

    // ---- stage 2: the sign walk (MAIN), H >> sh; the ACC rotation
    reg walk_neg = 0;
    reg signed [23:0] zp_r = 0, zp_i = 0;
    wire signed [48:0] dot = zq_r * zp_r + zq_i * zp_i;
    wire w_flip = dot != 0 && (dot < 0) != walk_neg;
    wire h_neg = `T_PILOT(tag[1]) ? `T_VNEG(tag[1]) : w_flip;
    wire signed [24:0] h_r = h_neg ? -zq_r : zq_r, h_i = h_neg ? -zq_i : zq_i;
    reg signed [15:0] hr2 = 0, hi2 = 0;
    wire signed [11:0] plc = lc_phi, pls = ls_phi;
    reg signed [24:0] ar2 = 0, ai2 = 0;
    wire signed [39:0] ar_w = rd_re * plc - rd_im * pls + 40'sd1024, ai_w = rd_re * pls + rd_im * plc + 40'sd1024;
    always @(posedge clk) begin
        hr2 <= h_r >>> sh;
        hi2 <= h_i >>> sh;
        ar2 <= ar_w >>> 11;
        ai2 <= ai_w >>> 11;
        if (`T_MODE(tag[1]) == M_MAIN && `T_ACT(tag[1])) begin
            walk_neg <= h_neg;
            zp_r <= zq_r;
            zp_i <= zq_i;
        end
    end

    // ---- stage 3: ACC writes Z
    wire signed [24:0] zb_r = clear_z ? 25'sd0 : z_r[2], zb_i = clear_z ? 25'sd0 : z_i[2];
    wire signed [23:0] zn_r = sat24(zb_r + ar2), zn_i = sat24(zb_i + ai2);
    wire [24:0] za_r = zn_r < 0 ? -{zn_r[23], zn_r} : {1'b0, zn_r}, za_i = zn_i < 0 ? -{zn_i[23], zn_i} : {1'b0, zn_i};
    wire [24:0] zn_abs = za_r > za_i ? za_r : za_i;
    always @(posedge clk) begin
        if (`T_MODE(tag[2]) == M_ACC && `T_ACT(tag[2])) begin
            zr_m[`T_ADDR(tag[2])] <= zn_r;
            zi_m[`T_ADDR(tag[2])] <= zn_i;
            if (zn_abs > zmax) zmax <= zn_abs;
        end
        if (st == S_PHIL) zmax <= 0;
    end

    // ---- stages 3-5: 1/H (recip_h), the pilot gain's reciprocal (recip_g)
    wire signed [31:0] rh_r, rh_i;
    wire [31:0] hm = hr2 * hr2 + hi2 * hi2;
    hdz_recip #(.VW(17), .MW(32), .OW(32)) rhr (.clk(clk), .v({hr2[15], hr2}), .m(hm), .out(rh_r));
    hdz_recip #(.VW(17), .MW(32), .OW(32)) rhi (.clk(clk), .v(-{hi2[15], hi2}), .m(hm), .out(rh_i));
    wire signed [41:0] rg;
    hdz_recip #(.VW(16), .MW(30), .OW(42)) rgu (.clk(clk), .v(GAIN_Q11), .m(ak_d[4]), .out(rg));

    // ---- stage 6: e1 = X / H
    wire signed [31:0] u_r = new_h ? rh_r : inv_r[5], u_i = new_h ? rh_i : inv_i[5];
    wire signed [47:0] e1r_w = (x_r[5] * u_r - x_i[5] * u_i) >>> 15, e1i_w = (x_r[5] * u_i + x_i[5] * u_r) >>> 15;
    reg signed [31:0] e1r = 0, e1i = 0;
    always @(posedge clk) begin
        e1r <= e1r_w;
        e1i <= e1i_w;
        if (`T_MODE(tag[5]) == M_MAIN && `T_ACT(tag[5]) && new_h) begin
            ir_m[`T_ADDR(tag[5])] <= u_r;
            ii_m[`T_ADDR(tag[5])] <= u_i;
        end
        if (`T_MODE(tag[5]) == M_PRE) begin
            pe_r[`T_Q(tag[5])] <= `T_VNEG(tag[5]) ? -e1r_w : e1r_w;
            pe_i[`T_Q(tag[5])] <= `T_VNEG(tag[5]) ? -e1i_w : e1i_w;
        end
    end

    // ---- stage 7: turn by -theta; stage 8: gain; stage 9: LMS tap
    wire signed [11:0] tlc = lut_d[6][11:0], tls = lut_d[6][23:12];
    reg signed [31:0] rr7 = 0, ri7 = 0;
    wire signed [23:0] gq = rg >>> 17;
    reg signed [23:0] er8 = 0, ei8 = 0, er9 = 0, ei9 = 0;
    reg signed [23:0] zr9 = 0, zi9 = 0;
    always @(posedge clk) begin
        rr7 <= (e1r * tlc - e1i * tls + 64'sd1024) >>> 11;
        ri7 <= (e1r * tls + e1i * tlc + 64'sd1024) >>> 11;
        er8 <= sat24((rr7 * gq) >>> 11);
        ei8 <= sat24((ri7 * gq) >>> 11);
        er9 <= er8;
        ei9 <= ei8;
        zr9 <= sat24((er8 * w_r[8] - ei8 * w_i[8]) >>> 14);
        zi9 <= sat24((er8 * w_i[8] + ei8 * w_r[8]) >>> 14);
    end

    // boosts, from stage 8's E
    reg signed [47:0] bsum [0:3];
    initial for (k3 = 0; k3 < 4; k3 = k3 + 1) bsum[k3] = 0;
    wire [24:0] emag = (er8 < 0 ? -{er8[23], er8} : {1'b0, er8}) + (ei8 < 0 ? -{ei8[23], ei8} : {1'b0, ei8});
    always @(posedge clk) begin
        if (st == S_FIT && fit_step == 0) for (kb = 0; kb < 4; kb = kb + 1) bsum[kb] <= 0;
        else if (`T_MODE(tag[8]) == M_MAIN && `T_BSEL(tag[8])) bsum[`T_BCLS(tag[8])] <= bsum[`T_BCLS(tag[8])] + emag;
    end

    // ---- stage 10: decisions, error, demap
    function signed [24:0] level(input signed [23:0] v);
        level = v > LV_T ? LV_2A : v < -LV_T ? -LV_2A : v >= 0 ? LV_A : -LV_A;
    endfunction
    wire signed [24:0] xe_r = level(zr9) - zr9, xe_i = level(zi9) - zi9;
    reg signed [49:0] nr10 = 0, ni10 = 0;
    reg [47:0] m10 = 0;
    reg [9:0] n_slot = 0, n_special = 0;
    wire [3:0] sc = scr[n_slot];
    wire big_r = zr9 > LV_T || zr9 < -LV_T, big_i = zi9 > LV_T || zi9 < -LV_T;
    always @(posedge clk) begin
        nr10 <= xe_r * er9 + xe_i * ei9;
        ni10 <= xe_i * er9 - xe_r * ei9;
        m10 <= er9 * er9 + ei9 * ei9;
        slot_v <= 0;
        if (st == S_FIT && fit_step == 0) begin
            n_slot <= 0;
            n_special <= 0;
        end else if (`T_MODE(tag[9]) == M_MAIN && `T_KEEP(tag[9]) && tracking) begin
            slot_v <= 1;
            slot <= {big_i ^ sc[3], big_r ^ sc[2], (zi9 > 0) ^ sc[1], (zr9 > 0) ^ sc[0]};
            n_slot <= n_slot + 1'd1;
            if (big_r && !big_i) n_special <= n_special + 1'd1;
        end
    end

    // ---- stages 11-13: the LMS step; stage 14 writes the tap
    wire signed [55:0] lr, li;
    hdz_recip #(.VW(50), .MW(48), .OW(56)) rlr (.clk(clk), .v(nr10), .m(m10), .out(lr));
    hdz_recip #(.VW(50), .MW(48), .OW(56)) rli (.clk(clk), .v(ni10), .m(m10), .out(li));
    always @(posedge clk)
        if (`T_MODE(tag[13]) == M_MAIN && `T_UPD(tag[13]) && tracking) begin
            wr_m[`T_ADDR(tag[13])] <= sat24(w_r[13] + (lr >>> 18));
            wi_m[`T_ADDR(tag[13])] <= sat24(w_i[13] + (li >>> 18));
        end

    // ---- the sequencer and issue
    wire signed [71:0] coh_a = n_re >>> 12, coh_b = n_im >>> 12;
    wire [71:0] coh_l = (coh_a * coh_a + coh_b * coh_b) * 64, coh_r = 23 * (n_ex >> 12) * (n_ep >> 12);
    wire [31:0] tf = t - frame_b;
    reg signed [63:0] cm [0:3];
    reg signed [63:0] bval [0:3];
    reg [1:0] best = 0;
    wire [31:0] new_t_o0 = t - o0_b;
    wire [15:0] phi_n = phi + c_ang[0];
    always @(posedge clk) begin
        sym_v <= 0;
        c_start <= 0;
        for (kt = DL - 1; kt > 0; kt = kt - 1) begin
            tag[kt] <= tag[kt - 1];
            ak_d[kt] <= ak_d[kt - 1];
        end
        tag[0] <= 0;
        lidx[1] <= lidx[0];
        case (st)
            S_IDLE: if (sb_done) begin
                rd_bank <= sb_bank;
                coh <= sb_coherent;
                n_re <= num_re;
                n_im <= num_im;
                n_ex <= ex;
                n_ep <= ep;
                st <= S_DEC;
            end
            S_DEC: begin
                hi <= coh && coh_l > coh_r;
                sym_t <= t;
                if (coh && coh_l > coh_r) begin
                    clear_z <= run == 0;
                    if (run == 0) phi <= 0;
                    c_x[0] <= n_re;
                    c_y[0] <= n_im;
                    c_start[0] <= 1;
                    st <= S_PHI;
                end else begin
                    // a resync drops the run; a long enough run makes H
                    new_h <= coh && run >= RUN_MIN;
                    if (coh && run >= RUN_MIN) begin
                        frame_b <= t;
                        have_h <= 1;
                        sh <= bitlen(zmax == 0 ? 1 : zmax) > 15 ? bitlen(zmax == 0 ? 1 : zmax) - 15 : 0;
                    end
                    sym_frame <= coh && run >= RUN_MIN;
                    run <= 0;
                    tracking <= o0_ok;
                    off <= (o0 - {new_t_o0[1:0], 3'd0}) & 5'd31;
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
            S_PHI: st <= S_PHIW;
            S_PHIW: if (c_done[0]) begin
                phi <= phi_n;
                lidx[0] <= -phi_n[15:6];
                st <= S_PHIL;
            end
            S_PHIL: begin
                // lutq holds the turn once lidx has been read
                st <= S_ISSUE;
                mode <= M_ACC;
                kk <= 444;
                run <= run == 8'hff ? run : run + 1'd1;
            end
            S_ISSUE: begin
                if (mode == M_ACC && kk == 444) begin
                    lc_phi <= lutq[11:0];
                    ls_phi <= lutq[23:12];
                end
                rd_addr <= kk[9:0] + 10'd512;
                tag[0] <= {mode, act || mode == M_PRE, is_pilot, mode == M_PRE ? cont_neg(pq) : cont_neg(pq) && is_pilot,
                           upd, keep, bsel, kk[4:3], 2'b0, mode == M_PRE ? pq : 5'd0, kk};
                ak_d[0] <= a_k;
                lidx[0] <= -th6[9:0];
                if (mode == M_PRE) begin
                    if (pq == 23) begin st <= S_DRAIN; drain <= 0; end
                    else begin pq <= pq + 1'd1; kk <= cont_pos(pq + 1'd1); end
                end else begin
                    if (mode == M_MAIN) begin
                        if (is_pilot && pq != 0) pq <= pq - 1'd1;
                        lin <= lin - slope;
                        if (kk - 1 == cont_pos(seg) && seg != 0) begin
                            seg <= seg - 1'd1;
                            acc_r <= a_res[seg - 1'd1];
                            acc_a <= a_amp[seg - 1'd1];
                        end else begin
                            acc_r <= acc_r - d_res[seg];
                            acc_a <= acc_a - d_amp[seg];
                        end
                    end
                    if (kk == -444) begin st <= S_DRAIN; drain <= 0; end
                    else kk <= kk - 1'd1;
                end
            end
            S_DRAIN: begin
                drain <= drain + 1'd1;
                if (drain == DL) begin
                    case (mode)
                        M_ACC: st <= S_EMIT;
                        M_PRE: begin st <= S_COR; c_round <= 0; end
                        default: st <= S_POST;
                    endcase
                end
            end
            S_COR: begin
                for (kt = 0; kt < 4; kt = kt + 1) begin
                    c_x[kt] <= pe_r[4 * c_round + kt];
                    c_y[kt] <= pe_i[4 * c_round + kt];
                end
                c_start <= 4'hf;
                c_seen <= 0;
                st <= S_CORW;
            end
            S_CORW: begin
                for (kt = 0; kt < 4; kt = kt + 1) if (c_done[kt]) begin
                    p_ang[4 * c_round + kt] <= c_ang[kt];
                    p_amp[4 * c_round + kt] <= {16'd0, c_mag[kt]};
                end
                if ((c_seen | c_done) == 4'hf) begin
                    if (c_round == 5) begin st <= S_FIT; fit_step <= 0; fq <= 0; end
                    else begin c_round <= c_round + 1'd1; st <= S_COR; end
                end
                c_seen <= c_seen | c_done;
            end
            S_FIT: case (fit_step)
                0: begin
                    // unwrap and sum, one pilot a clock
                    ph[fq] <= fq == 0 ? $signed(p_ang[0]) : ph[fq - 1] + dph;
                    fit_step <= 1;
                end
                1: begin
                    sum_xph <= (fq == 0 ? 64'sd0 : sum_xph) + cont_pos(fq) * ph[fq];
                    sum_ph <= (fq == 0 ? 64'sd0 : sum_ph) + ph[fq];
                    if (fq == 23) fit_step <= 2;
                    else begin fq <= fq + 1'd1; fit_step <= 0; end
                end
                2: begin
                    slope <= (sum_xph * SLOPE_K) >>> 20;
                    inter <= (sum_ph * MEAN_K) >>> 16;
                    fq <= 0;
                    fit_step <= 3;
                end
                3: begin
                    res[fq] <= ph[fq] - (inter + ((slope * cont_pos(fq)) >>> 16));
                    if (fq == 23) begin fq <= 0; fit_step <= 4; end
                    else fq <= fq + 1'd1;
                end
                4: begin
                    d_res[fq] <= (res[fq + 1] - res[fq]) * gap_k(fq);
                    a_res[fq] <= (res[fq + 1] - res[fq]) * gap_k(fq) * gap(fq);
                    d_amp[fq] <= (p_amp[fq + 1] - p_amp[fq]) * gap_k(fq);
                    a_amp[fq] <= (p_amp[fq + 1] - p_amp[fq]) * gap_k(fq) * gap(fq);
                    if (fq == 22) fit_step <= 5;
                    else fq <= fq + 1'd1;
                end
                5: begin
                    lin <= slope * 444;
                    seg <= 22;
                    acc_r <= a_res[22];
                    acc_a <= a_amp[22];
                    pq <= 23;
                    kk <= 444;
                    mode <= M_MAIN;
                    walk_neg <= 0;
                    st <= S_ISSUE;
                end
            endcase
            S_POST: case (fit_step)
                5: begin
                    for (kt = 0; kt < 4; kt = kt + 1) cm[kt] <= (bsum[kt] * $signed({1'b0, boost_k(kt)})) >>> 16;
                    fit_step <= 6;
                end
                6: begin
                    for (kt = 0; kt < 4; kt = kt + 1)
                        bval[kt] <= cm[kt] - ((((cm[0] + cm[1] + cm[2] + cm[3]) - cm[kt]) * 21845) >>> 16);
                    fit_step <= 7;
                end
                7: begin
                    if (boost_on) for (kt = 0; kt < 4; kt = kt + 1) score[kt] <= score[kt] + bval[(kt - j) & 3];
                    fit_step <= 0;
                    st <= S_EMIT;
                    if (boost_on && j == ND - 1) begin
                        // argmax of the updated scores, first on ties
                        best = 0;
                        for (kt = 1; kt < 4; kt = kt + 1)
                            if (score[kt] + bval[(kt - j) & 3] > score[best] + bval[(best - j) & 3]) best = kt;
                        o0 <= 5'd4 + {best, 3'd0};
                        o0_ok <= 1;
                        o0_b <= frame_b;
                    end
                end
            endcase
            S_EMIT: begin
                sym_v <= 1;
                sym_hi <= hi;
                sym_data <= !hi && have_h && tracking;
                if (hi) sym_frame <= 0;
                sym_special <= !hi && have_h && tracking && n_special * 100 > 55 * n_slot;
                sym_off <= off;
                t <= t + 1'd1;
                st <= S_IDLE;
            end
        endcase
    end
endmodule
