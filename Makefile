VERILATOR ?= verilator
PYTHON    ?= python3
TOP_MOD   := t2t_soc_top
OBJ_DIR   := obj_dir
BUILD_DIR := build
VEC_DIR   := tb/vectors

RTL_PKGS  := rtl/pkg/itch_pkg.sv rtl/pkg/ouch_pkg.sv
RTL_SRCS  := $(RTL_PKGS) \
             rtl/itch_parser.sv \
             rtl/order_book.sv \
             rtl/mm_strategy.sv \
             rtl/risk_gate.sv \
             rtl/t2t_top.sv \
             rtl/moldudp64_rx.sv \
             rtl/t2t_csr.sv \
             rtl/t2t_soc_top.sv

TB_SRCS   := tb/sim_main.cpp
TB_INCS   := -I$(abspath tb/cpp_ref)

VFLAGS    := --cc --exe --build -j 0 -Wall --top-module $(TOP_MOD) \
             -Irtl/pkg -CFLAGS "-std=c++17 -O3 $(TB_INCS)"

.PHONY: all lint vectors sim wave bench clean

all: lint sim

lint:
	$(VERILATOR) --lint-only -Wall -Irtl/pkg $(RTL_PKGS) rtl/itch_parser.sv rtl/order_book.sv rtl/mm_strategy.sv rtl/risk_gate.sv rtl/t2t_top.sv --top-module t2t_top
	$(VERILATOR) --lint-only -Wall -Irtl/pkg $(RTL_SRCS) --top-module $(TOP_MOD)

vectors:
	$(PYTHON) tb/gen_ticks.py --out-dir $(VEC_DIR) --scenario all

$(OBJ_DIR)/V$(TOP_MOD): $(RTL_SRCS) $(TB_SRCS) tb/cpp_ref/golden_book.hpp
	$(VERILATOR) $(VFLAGS) $(RTL_SRCS) $(TB_SRCS) --Mdir $(OBJ_DIR)

sim: vectors $(OBJ_DIR)/V$(TOP_MOD)
	./$(OBJ_DIR)/V$(TOP_MOD) --mode sim --vectors-dir $(VEC_DIR)

bench: vectors $(OBJ_DIR)/V$(TOP_MOD)
	./$(OBJ_DIR)/V$(TOP_MOD) --mode bench --vectors-dir $(VEC_DIR)

wave: vectors
	@mkdir -p $(BUILD_DIR)
	$(VERILATOR) --cc --exe --build -j 0 -Wall --trace --top-module $(TOP_MOD) \
		-Irtl/pkg -CFLAGS "-std=c++17 -O2 $(TB_INCS)" \
		$(RTL_SRCS) $(TB_SRCS) --Mdir $(OBJ_DIR)_wave
	./$(OBJ_DIR)_wave/V$(TOP_MOD) --mode sim --vectors-dir $(VEC_DIR) --trace-file $(BUILD_DIR)/t2t_wave.vcd
	@echo "Waveform written to $(BUILD_DIR)/t2t_wave.vcd"

clean:
	rm -rf $(OBJ_DIR) $(OBJ_DIR)_wave $(BUILD_DIR) $(VEC_DIR)
