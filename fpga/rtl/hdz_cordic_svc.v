// One vectoring CORDIC (models/hdz_stageb.py's cordic(), hdz_front.py's cordic_angle(): the input shifted under 2^15,
// then 14 iterations, two clocks each) for two users: the front end's CFO angle, here, and stage B's run phase from
// another clock, by a toggled request and acknowledgement. Each user's operands stay put until its answer.
module hdz_cordic_svc (
    input  wire               clk,
    // this clock's user: start, then done with the angle
    input  wire               l_start,
    input  wire signed [39:0] l_x,
    input  wire signed [39:0] l_y,
    output reg                l_done = 0,
    output reg         [15:0] l_ang = 0,
    // the other clock's: toggle r_req with r_x, r_y under 2^15; r_ack toggles with r_ang
    input  wire               r_req,
    input  wire signed [15:0] r_x,
    input  wire signed [15:0] r_y,
    output reg                r_ack = 0,
    output reg         [15:0] r_ang = 0
);
    localparam [16 * 14 - 1:0] ATAN = {16'd1, 16'd3, 16'd5, 16'd10, 16'd20, 16'd41, 16'd81, 16'd163, 16'd326,
                                      16'd651, 16'd1297, 16'd2555, 16'd4836, 16'd8192};
    // |v| >= 2^15: v's bits from 15 up don't all match, or v is -2^15
    function big15(input signed [39:0] v);
        big15 = !(&v[39:15] || ~|v[39:15]) || (&v[39:15] && v[14:0] == 0);
    endfunction
    reg [1:0] r_s = 0;
    reg r_seen = 0;           // the request last taken
    reg l_pend = 0, job = 0;
    reg [1:0] st = 0;
    reg [3:0] it = 0;
    reg signed [39:0] nx = 0, ny = 0;
    reg signed [17:0] cx = 0, cy = 0;
    reg [15:0] cz = 0;
    // one shifter for both: y >>> it on the first clock of an iteration, held, x >>> it on the second
    reg half = 0;
    reg signed [17:0] ys = 0;
    wire signed [17:0] sh = (half ? cx : cy) >>> it;
    always @(posedge clk) begin
        r_s <= {r_s[0], r_req};
        l_done <= 0;
        if (l_start) l_pend <= 1;
        case (st)
            0: if (l_pend || l_start) begin
                nx <= l_x;
                ny <= l_y;
                job <= 0;
                l_pend <= 0;
                st <= 1;
            end else if (r_s[1] != r_seen) begin
                r_seen <= r_s[1];
                nx <= r_x;
                ny <= r_y;
                job <= 1;
                st <= 1;
            end
            1: if (big15(nx) || big15(ny)) begin
                nx <= nx >>> 1;
                ny <= ny >>> 1;
            end else begin
                if (nx < 0) begin cx <= -nx[17:0]; cy <= -ny[17:0]; cz <= 16'h8000; end
                else begin cx <= nx[17:0]; cy <= ny[17:0]; cz <= 0; end
                it <= 0;
                half <= 0;
                st <= 2;
            end
            2: if (!half) begin
                ys <= sh;
                half <= 1;
            end else begin
                half <= 0;
                if (cy >= 0) begin
                    cx <= cx + ys;
                    cy <= cy - sh;
                    cz <= cz + ATAN[16 * it +: 16];
                end else begin
                    cx <= cx - ys;
                    cy <= cy + sh;
                    cz <= cz - ATAN[16 * it +: 16];
                end
                if (it == 13) st <= 3;
                it <= it + 1'd1;
            end
            3: begin
                if (job) begin r_ang <= cz; r_ack <= ~r_ack; end
                else begin l_ang <= cz; l_done <= 1; end
                st <= 0;
            end
        endcase
    end
endmodule
