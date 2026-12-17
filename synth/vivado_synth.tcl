#-------------------------------------------------------------------------------
# File        : vivado_synth.tcl
# Description : Non-project Vivado batch synthesis & OOC timing/utilization
#               flow targeting AMD/Xilinx Alveo U200 / VU9P (xcvu9p-flga2104-2L-e).
# Usage       : vivado -mode batch -source synth/vivado_synth.tcl
#-------------------------------------------------------------------------------

set part_name "xcvu9p-flga2104-2L-e"
set top_mod   "t2t_soc_top"
set out_dir   "build/synth"

file mkdir $out_dir

# Read SystemVerilog packages and RTL
read_verilog -sv [list \
    rtl/pkg/itch_pkg.sv \
    rtl/pkg/ouch_pkg.sv \
    rtl/itch_parser.sv \
    rtl/order_book.sv \
    rtl/mm_strategy.sv \
    rtl/risk_gate.sv \
    rtl/t2t_top.sv \
    rtl/moldudp64_rx.sv \
    rtl/t2t_csr.sv \
    rtl/t2t_soc_top.sv \
]

# Read XDC timing constraints
read_xdc synth/t2t_constraints.xdc

# Out-of-context synthesis for clean module-level Fmax and resource estimation
synth_design \
    -top $top_mod \
    -part $part_name \
    -mode out_of_context \
    -directive PerformanceOptimized

opt_design -directive Explore
place_design -directive Explore
phys_opt_design -directive AggressiveExplore
route_design -directive Explore

# Generate reports
report_utilization -hierarchical -file "$out_dir/utilization.rpt"
report_timing_summary -delay_type min_max -report_unconstrained -check_timing_verbose -max_paths 10 -file "$out_dir/timing_summary.rpt"
report_drc -file "$out_dir/drc.rpt"

puts "Vivado OOC synthesis & PnR reports written to $out_dir/"
