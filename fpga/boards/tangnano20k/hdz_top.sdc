# stage B runs at 67.5 MHz; every other clock takes the build's 40 MHz
create_clock -period 14.8 [get_nets {top.clk_sb}]
