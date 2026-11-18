// Written by models/hdz_stageb.py tables(): stage B's constants.
localparam signed [63:0] SLOPE_K = 39402, MEAN_K = 2731;
localparam signed [15:0] GAIN_Q11 = 3373;
localparam signed [24:0] LV_A = 916, LV_2A = 1832, LV_T = 1374;
function signed [11:0] cont_pos(input [4:0] q);
    case (q)
        0: cont_pos = -444;
        1: cont_pos = -400;
        2: cont_pos = -360;
        3: cont_pos = -312;
        4: cont_pos = -280;
        5: cont_pos = -240;
        6: cont_pos = -224;
        7: cont_pos = -200;
        8: cont_pos = -168;
        9: cont_pos = -136;
        10: cont_pos = -96;
        11: cont_pos = -56;
        12: cont_pos = 56;
        13: cont_pos = 104;
        14: cont_pos = 128;
        15: cont_pos = 160;
        16: cont_pos = 184;
        17: cont_pos = 216;
        18: cont_pos = 264;
        19: cont_pos = 280;
        20: cont_pos = 312;
        21: cont_pos = 364;
        22: cont_pos = 404;
        23: cont_pos = 444;
        default: cont_pos = 0;
    endcase
endfunction
function signed [8:0] gap(input [4:0] q);
    case (q)
        0: gap = 44;
        1: gap = 40;
        2: gap = 48;
        3: gap = 32;
        4: gap = 40;
        5: gap = 16;
        6: gap = 24;
        7: gap = 32;
        8: gap = 32;
        9: gap = 40;
        10: gap = 40;
        11: gap = 112;
        12: gap = 48;
        13: gap = 24;
        14: gap = 32;
        15: gap = 24;
        16: gap = 32;
        17: gap = 48;
        18: gap = 16;
        19: gap = 32;
        20: gap = 52;
        21: gap = 40;
        22: gap = 40;
        default: gap = 0;
    endcase
endfunction
function signed [16:0] gap_k(input [4:0] q);
    case (q)
        0: gap_k = 1489;
        1: gap_k = 1638;
        2: gap_k = 1365;
        3: gap_k = 2048;
        4: gap_k = 1638;
        5: gap_k = 4096;
        6: gap_k = 2731;
        7: gap_k = 2048;
        8: gap_k = 2048;
        9: gap_k = 1638;
        10: gap_k = 1638;
        11: gap_k = 585;
        12: gap_k = 1365;
        13: gap_k = 2731;
        14: gap_k = 2048;
        15: gap_k = 2731;
        16: gap_k = 2048;
        17: gap_k = 1365;
        18: gap_k = 4096;
        19: gap_k = 2048;
        20: gap_k = 1260;
        21: gap_k = 1638;
        22: gap_k = 1638;
        default: gap_k = 0;
    endcase
endfunction
function cont_neg(input [4:0] q);
    case (q)
        0: cont_neg = 1'b1;
        2: cont_neg = 1'b1;
        3: cont_neg = 1'b1;
        4: cont_neg = 1'b1;
        10: cont_neg = 1'b1;
        11: cont_neg = 1'b1;
        12: cont_neg = 1'b1;
        17: cont_neg = 1'b1;
        20: cont_neg = 1'b1;
        21: cont_neg = 1'b1;
        22: cont_neg = 1'b1;
        default: cont_neg = 1'b0;
    endcase
endfunction
function [16:0] boost_k(input [1:0] c);
    case (c)
        0: boost_k = 3449;
        1: boost_k = 3641;
        2: boost_k = 3641;
        3: boost_k = 3641;
    endcase
endfunction
