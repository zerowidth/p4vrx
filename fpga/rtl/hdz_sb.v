// Stage B on its own clock: the front end's bins (clk40) cross into clk, through hdz_sb_in and hdz_sb_pass, and the
// slots come back to clk40 as 14-bit bus words, a word whenever `take` asks (docs/hdzero-fpga.md):
//   01 s2 s1 s0  three slots, the first in the low bits
//   10 t         the symbol's count, 12 bits; after its slots
//   11 h d f s off n   training, data, frame start, special, the pilot offset (5 bits), slots in the last slot word
//                (0: none, 3: full)
//   00           idle
module hdz_sb (
    input  wire               clk40,
    input  wire               in_v,
    input  wire        [9:0]  in_pos,
    input  wire signed [11:0] in_re,
    input  wire signed [11:0] in_im,
    input  wire        [9:0]  in_off,
    input  wire               in_resync,
    input  wire signed [3:0]  kshift,         // any clock, changed rarely: the whole-bin carrier offset
    input  wire               take,           // clk40: the bus takes a word
    output wire        [13:0] word,           // clk40: the word it takes
    input  wire               clk,
    output reg                overrun = 0,    // clk: a symbol came in while the last was still being worked
    output reg         [15:0] symbols = 0,    // clk: symbols worked
    // the run phase's CORDIC, in clk40 (hdz_cordic_svc.v in the front end)
    output wire               cr_req,
    output wire signed [15:0] cr_x,
    output wire signed [15:0] cr_y,
    input  wire               cr_ack,
    input  wire        [15:0] cr_ang
);
    reg signed [3:0] ks1 = -4'sd1, ks2 = -4'sd1;
    always @(posedge clk) {ks2, ks1} <= {ks1, kshift};
    // ---- bins into clk, one at most every two clocks
    wire in_empty;
    wire [44:0] in_head;
    reg in_rd = 0;
    async_fifo #(.WIDTH(45), .ABITS(4)) fin (
        .wr_clk(clk40), .wr(in_v), .wr_data({in_pos, in_re, in_im, in_off, in_resync}), .full(),
        .rd_clk(clk), .rd(in_rd), .rd_data(in_head), .empty(in_empty));
    reg b_v = 0;
    reg [44:0] b_d = 0;
    always @(posedge clk) begin
        in_rd <= 0;
        b_v <= 0;
        if (!in_empty && !in_rd && !b_v) begin
            in_rd <= 1;
            b_v <= 1;
            b_d <= in_head;
        end
    end

    wire rd_bank, done, done_bank, done_coh, busy;
    wire [9:0] rd_addr, lut_addr;
    wire [23:0] lut_q;
    wire signed [12:0] rd_re, rd_im;
    wire signed [39:0] nre, nim;
    wire [39:0] ex, ep;
    hdz_sb_in sbi (
        .clk(clk), .in_v(b_v), .in_pos(b_d[44:35]), .in_re(b_d[34:23]), .in_im(b_d[22:11]), .in_off({2'b0, b_d[10:1]}),
        .in_resync(b_d[0]), .kshift(ks2), .rd_bank(rd_bank), .rd_addr(rd_addr), .rd_re(rd_re), .rd_im(rd_im),
        .lut_addr(lut_addr), .lut_q(lut_q), .done(done), .done_bank(done_bank), .done_coherent(done_coh),
        .num_re(nre), .num_im(nim), .ex(ex), .ep(ep));
    wire slot_v, sym_v, sym_hi, sym_data, sym_frame, sym_special;
    wire [3:0] slot;
    wire [31:0] sym_t;
    wire [4:0] sym_off;
    hdz_sb_pass sbp (
        .clk(clk), .sb_done(done), .sb_bank(done_bank), .sb_coherent(done_coh), .num_re(nre), .num_im(nim), .ex(ex),
        .ep(ep), .rd_bank(rd_bank), .rd_addr(rd_addr), .rd_re(rd_re), .rd_im(rd_im), .lut_addr(lut_addr),
        .lut_q(lut_q), .slot_v(slot_v), .slot(slot), .sym_v(sym_v), .sym_t(sym_t), .sym_hi(sym_hi),
        .sym_data(sym_data), .sym_frame(sym_frame), .sym_special(sym_special), .sym_off(sym_off), .busy(busy),
        .cr_req(cr_req), .cr_x(cr_x), .cr_y(cr_y), .cr_ack(cr_ack), .cr_ang(cr_ang));
    always @(posedge clk) begin
        if (done && busy) overrun <= 1;
        if (sym_v) symbols <= symbols + 1'd1;
    end

    // ---- slots three to a word, then the symbol's two header words
    reg [11:0] pack = 0;
    reg [1:0] n_pack = 0;
    reg any = 0;
    reg [1:0] tail = 0;               // header words still to write: 2 then 1
    reg [11:0] h_t = 0;
    reg [11:0] h_b = 0;
    reg out_wr = 0;
    reg [13:0] out_d = 0;
    always @(posedge clk) begin
        out_wr <= 0;
        if (slot_v) begin
            any <= 1;
            if (n_pack == 2) begin
                out_wr <= 1;
                out_d <= {2'b01, slot, pack[11:4]};
                n_pack <= 0;
            end else begin
                pack <= {slot, pack[11:4]};
                n_pack <= n_pack + 1'd1;
            end
        end else if (sym_v) begin
            // the part-filled word, if any, then the headers
            if (n_pack != 0) begin
                out_wr <= 1;
                out_d <= {2'b01, n_pack == 1 ? {8'd0, pack[11:8]} : {4'd0, pack[11:4]}};
            end
            h_t <= sym_t[11:0];
            h_b <= {sym_hi, sym_data, sym_frame, sym_special, sym_off, n_pack == 0 ? (any ? 2'd3 : 2'd0) : n_pack, 1'b0};
            n_pack <= 0;
            any <= 0;
            tail <= 2;
        end else if (tail == 2) begin
            out_wr <= 1;
            out_d <= {2'b10, h_t};
            tail <= 1;
        end else if (tail == 1) begin
            out_wr <= 1;
            out_d <= {2'b11, h_b};
            tail <= 0;
        end
    end

    wire out_empty;
    wire [13:0] out_head;
    async_fifo #(.WIDTH(14), .ABITS(4)) fout (
        .wr_clk(clk), .wr(out_wr), .wr_data(out_d), .full(),
        .rd_clk(clk40), .rd(take), .rd_data(out_head), .empty(out_empty));
    assign word = out_empty ? 14'd0 : out_head;
endmodule
