# SPDX-License-Identifier: Apache-2.0
# Bitstreams for the Tang Console 138K, built with Gowin EDA (build.sh) when
# RS_GOWIN_EDA names its IDE directory.
# Board tops: a system plus this board's pins. Linted with or without the tools.
rs_component(console_echo_top RTL rtl/echo_top.sv DEPENDS uart_echo TOPS echo_top)
rs_component(console_shell_ram_top RTL rtl/shell_ram_top.sv DEPENDS shell_ram TOPS shell_ram_top)
rs_component(console_shell_sdram_top RTL rtl/shell_sdram_top.sv DEPENDS shell_sdram TOPS shell_sdram_top)
rs_component(console_nes_top RTL rtl/nes_top.sv DEPENDS nes_sdram tmds_phy TOPS nes_top
             LINT ${PROJECT_SOURCE_DIR}/boards/gowin/lint/gowin_prims.sv)
rs_component(console_a2600_top RTL rtl/a2600_top.sv DEPENDS a2600_sys tmds_phy TOPS a2600_top
             LINT ${PROJECT_SOURCE_DIR}/boards/gowin/lint/gowin_prims.sv)
rs_component(console_gb_top RTL rtl/gb_top.sv DEPENDS gb_sdram tmds_phy TOPS gb_top
             LINT ${PROJECT_SOURCE_DIR}/boards/gowin/lint/gowin_prims.sv)
rs_component(console_sms_top RTL rtl/sms_top.sv DEPENDS sms_sdram tmds_phy TOPS sms_top
             LINT ${PROJECT_SOURCE_DIR}/boards/gowin/lint/gowin_prims.sv)

if(NOT RS_BITSTREAMS OR NOT DEFINED ENV{RS_GOWIN_EDA})
    return()
endif()

set(build ${CMAKE_CURRENT_SOURCE_DIR}/build.sh)

# All at 50 MHz / 33 = 1.515 Mbaud, which the host's 1.5 Mbaud reads fine (1%).
rs_board_bitstream(console_uart_echo BUILD ${build} VENDOR gowin-eda COMPONENT console_echo_top TOP echo_top CST pins.cst)
get_property(shell_ram_id GLOBAL PROPERTY RS_SHELL_RAM_BUILD_ID)
rs_board_bitstream(console_shell_ram BUILD ${build} VENDOR gowin-eda COMPONENT console_shell_ram_top TOP shell_ram_top CST pins.cst
                   PARAMS BUILD_ID=${shell_ram_id})
# The SDRAM module's two chips, on the 50 MHz oscillator (rtl/shell_sdram_top.sv).
get_property(shell_sdram_id GLOBAL PROPERTY RS_SHELL_SDRAM_BUILD_ID)
rs_board_bitstream(console_shell_sdram BUILD ${build} VENDOR gowin-eda COMPONENT console_shell_sdram_top TOP shell_sdram_top
                   CST sdram.cst PARAMS BUILD_ID=${shell_sdram_id})
get_property(nes_sdram_id GLOBAL PROPERTY RS_NES_BUILD_ID)
# The NES's clocks come from the PLL (rtl/nes_top.sv): 37.1875 MHz for the
# system, 74.375 for the pixels, 371.875 for the serializers, constrained in
# nes.sdc as generated clocks of the 50 MHz input, so Gowin times the paths
# between them with the clock tree's delays (as unrelated clocks on their nets,
# a placement that met timing failed sprite-0 and NMI timing tests on the
# chip). Gowin's timing-driven placement and routing take the system from 33
# to 41 MHz.
rs_board_bitstream(console_nes BUILD ${build} VENDOR gowin-eda COMPONENT console_nes_top TOP nes_top CST nes.cst
                   PARAMS BUILD_ID=${nes_sdram_id}
                   SDC nes.sdc
                   OPTIONS timing_driven=1 place_option=2 route_option=2)
# The Atari 2600 (rtl/a2600_top.sv): its cartridge's ROM in block RAM, on the NES's clocks (nes.sdc).
get_property(a2600_id GLOBAL PROPERTY RS_A2600_BUILD_ID)
rs_board_bitstream(console_a2600 BUILD ${build} VENDOR gowin-eda COMPONENT console_a2600_top TOP a2600_top CST a2600.cst
                   PARAMS BUILD_ID=${a2600_id}
                   SDC nes.sdc
                   OPTIONS timing_driven=1 place_option=2 route_option=2)
# The Game Boy (rtl/gb_top.sv): its cartridge's ROM in the SDRAM module (gb_sdram), on the NES's
# clocks (nes.sdc) and pins.
get_property(gb_id GLOBAL PROPERTY RS_GB_BUILD_ID)
rs_board_bitstream(console_gb BUILD ${build} VENDOR gowin-eda COMPONENT console_gb_top TOP gb_top CST nes.cst
                   PARAMS BUILD_ID=${gb_id}
                   SDC nes.sdc
                   OPTIONS timing_driven=1 place_option=2 route_option=2)
# The Master System (rtl/sms_top.sv): its cartridge's ROM in the SDRAM module (sms_sdram), on the
# NES's clocks (nes.sdc) and pins. Placement algorithm 3: with algorithm 2 its routing ran for
# over an hour without finishing, and 3 places the system clock at 47.5 MHz, 28% over it.
get_property(sms_id GLOBAL PROPERTY RS_SMS_BUILD_ID)
rs_board_bitstream(console_sms BUILD ${build} VENDOR gowin-eda COMPONENT console_sms_top TOP sms_top CST nes.cst
                   PARAMS BUILD_ID=${sms_id}
                   SDC nes.sdc
                   OPTIONS timing_driven=1 place_option=3 route_option=2)
