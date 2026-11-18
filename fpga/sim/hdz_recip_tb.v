`timescale 1ns/1ps
module hdz_recip_tb;
    reg clk = 0;
    always #12.5 clk = ~clk;
    reg signed [25:0] v = 0;
    reg [39:0] m = 1;
    wire signed [55:0] o;
    hdz_recip #(.VW(26), .MW(40), .OW(56)) dut (.clk(clk), .v(v), .m(m), .out(o));
    integer fin, fout, n, k, cnt;
    reg signed [63:0] a, b;
    initial begin
        fin = $fopen("recip_in.txt", "r");
        fout = $fopen("recip_out.txt", "w");
        n = $fscanf(fin, "%d\n", cnt);
        for (k = 0; k < cnt + 2; k = k + 1) begin
            if (k < cnt) begin n = $fscanf(fin, "%d %d\n", a, b); v = a; m = b; end
            @(posedge clk);
            #1 if (k >= 2) $fwrite(fout, "%0d\n", o);
        end
        $fclose(fout);
        $finish;
    end
endmodule
