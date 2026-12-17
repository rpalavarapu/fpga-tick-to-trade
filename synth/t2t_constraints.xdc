#-------------------------------------------------------------------------------
# File        : t2t_constraints.xdc
# Description : Timing constraints for AMD/Xilinx UltraScale+ (312.5 MHz / 3.2 ns)
#               matching 10G/25G Ethernet MAC user clock domain.
#-------------------------------------------------------------------------------

# Primary 312.5 MHz datapath clock (3.200 ns period)
create_clock -name sys_clk -period 3.200 [get_ports clk]

# Clock uncertainty (jitter + margin)
set_clock_uncertainty -setup 0.100 [get_clocks sys_clk]
set_clock_uncertainty -hold  0.050 [get_clocks sys_clk]

# Asynchronous active-low reset
set_false_path -from [get_ports rst_n]

# Streaming I/O constraints (OOC / MAC-adjacent budgets)
set_input_delay  -clock sys_clk -max 0.800 [get_ports {s_udp_* s_itch_* fill_* s_axil_*}]
set_input_delay  -clock sys_clk -min 0.200 [get_ports {s_udp_* s_itch_* fill_* s_axil_*}]
set_output_delay -clock sys_clk -max 0.800 [get_ports {m_ouch_* s_udp_ready s_itch_ready s_axil_* obs_* net_position_o hw_*}]
set_output_delay -clock sys_clk -min 0.150 [get_ports {m_ouch_* s_udp_ready s_itch_ready s_axil_* obs_* net_position_o hw_*}]
