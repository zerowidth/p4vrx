`timescale 1ns/1ps
module hdz_cordic_tb;
    reg clk = 0;
    always #12.5 clk = ~clk;
    reg start = 0;
    reg signed [39:0] x = 0, y = 0;
    wire done;
    wire [15:0] ang;
    wire [47:0] mag;
    hdz_cordic dut (.clk(clk), .start(start), .x_in(x), .y_in(y), .done(done), .angle(ang), .mag(mag));
    integer fin, fout, n, k, cnt;
    reg signed [63:0] a, b;
    initial begin
        fin = $fopen("cordic_in.txt", "r");
        fout = $fopen("cordic_out.txt", "w");
        n = $fscanf(fin, "%d\n", cnt);
        for (k = 0; k < cnt; k = k + 1) begin
            n = $fscanf(fin, "%d %d\n", a, b);
            @(negedge clk) begin x = a; y = b; start = 1; end
            @(negedge clk) start = 0;
            while (!done) @(negedge clk);
            $fwrite(fout, "%0d %0d\n", ang, mag);
        end
        $fclose(fout);
        $finish;
    end
endmodule
