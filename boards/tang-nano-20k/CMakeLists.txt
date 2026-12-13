# SPDX-License-Identifier: Apache-2.0
# Bitstreams for the Tang Nano 20K, built when OSS CAD Suite is on PATH.
# Board tops: a system plus this board's pins. Linted with or without the tools.
rs_component(shell_sdram_top RTL rtl/shell_sdram_top.sv DEPENDS shell_sdram)
rs_component(tmds_phy RTL ../gowin/rtl/tmds_phy.sv
             LINT ${PROJECT_SOURCE_DIR}/boards/gowin/lint/gowin_prims.sv)
rs_component(nes_top RTL rtl/nes_top.sv DEPENDS nes_sdram tmds_phy
             LINT ${PROJECT_SOURCE_DIR}/boards/gowin/lint/gowin_prims.sv)
rs_component(a2600_top RTL rtl/a2600_top.sv DEPENDS a2600_sdram tmds_phy
             LINT ${PROJECT_SOURCE_DIR}/boards/gowin/lint/gowin_prims.sv)
rs_component(gb_top RTL rtl/gb_top.sv DEPENDS gb_sdram tmds_phy
             LINT ${PROJECT_SOURCE_DIR}/boards/gowin/lint/gowin_prims.sv)
rs_component(sms_top RTL rtl/sms_top.sv DEPENDS sms_sdram tmds_phy
             LINT ${PROJECT_SOURCE_DIR}/boards/gowin/lint/gowin_prims.sv)

if(NOT RS_BITSTREAMS)
    return()
endif()

set(build ${CMAKE_CURRENT_SOURCE_DIR}/build.sh)

# Both at 1.5 Mbaud (27 MHz / 18), the rate SimLink models, on the same pins.
rs_board_bitstream(uart_echo BUILD ${build} COMPONENT uart_echo CST uart_echo.cst PARAMS CLKS_PER_BIT=18)
get_property(shell_ram_id GLOBAL PROPERTY RS_SHELL_RAM_BUILD_ID)
rs_board_bitstream(shell_ram BUILD ${build} COMPONENT shell_ram CST uart_echo.cst PARAMS CLKS_PER_BIT=18 BUILD_ID=${shell_ram_id})
get_property(shell_sdram_id GLOBAL PROPERTY RS_SHELL_SDRAM_BUILD_ID)
rs_board_bitstream(shell_sdram BUILD ${build} COMPONENT shell_sdram_top CST uart_echo.cst PARAMS CLKS_PER_BIT=18 BUILD_ID=${shell_sdram_id})
get_property(nes_id GLOBAL PROPERTY RS_NES_BUILD_ID)
# The NES makes its own clocks (rtl/nes_top.sv): 46.40625 MHz for the system,
# 74.25 MHz for the HDMI pixels and 371.25 MHz for their serializers.
# nextpnr doesn't check hold for Gowin parts, and some placements that meet
# timing fail on the chip: with HDMI audio, seeds 2 and 3 gave wrong HDMI
# frames, while 1, 4 and 5 matched the sim (and with the APU alone, seed 1
# lost palette bits). With the controllers, seed 5 missed timing by 0.4 MHz
# (a long path in the APU's sweep); seed 8 passed every board test until the
# reset button (Oct 31), when it gave a wrong HDMI frame and a late line; seed 1
# passes every board test again.
# Re-check on the board whenever the RTL changes.
rs_board_bitstream(nes BUILD ${build} COMPONENT nes_top CST nes.cst PARAMS BUILD_ID=${nes_id}
                   CLOCKS sclk=46.40625 pclk=74.25 fclk=371.25 SEED 1)
# The lean build, to play on (systems/nes's DEBUG=0): the shell loads ROMs and
# takes the live controller registers, writes only; no stops, CRCs, trace or
# video probe. Same clocks.
rs_board_bitstream(nes_lean BUILD ${build} COMPONENT nes_top CST nes.cst PARAMS BUILD_ID=${nes_id} DEBUG=0
                   CLOCKS sclk=46.40625 pclk=74.25 fclk=371.25 SEED 1)
# The Atari 2600 under the test shell, its cartridge's ROM in the SDRAM (systems/atari-2600's
# a2600_sdram), with HDMI (rtl/a2600_top.sv):
# the NES's clocks, colour clocks at 7/89 of the system's (2% fast of NTSC's, to keep pace with
# the display).
get_property(a2600_id GLOBAL PROPERTY RS_A2600_BUILD_ID)
rs_board_bitstream(a2600 BUILD ${build} COMPONENT a2600_top CST nes.cst PARAMS BUILD_ID=${a2600_id}
                   CLOCKS sclk=46.40625 pclk=74.25 fclk=371.25 SEED 1)
# The Game Boy under the test shell, with HDMI (rtl/gb_top.sv): the NES's clocks, T-cycles at 7/76
# of the system's (1.9% fast of the console's, to keep pace with the display). Seed 3: nextpnr
# checks no hold on Gowin parts, so some placements fail on the board though they pass in the sim.
# At 4839551 seeds 1 and 4 read Mooneye's MBC1 ROM tests' banks wrong, now and then; at 900d47b
# seed 2 ran 24 games' play checks wrong (the same wrong frames each time), while 1 and 3 to 7
# passed both.
get_property(gb_id GLOBAL PROPERTY RS_GB_BUILD_ID)
rs_board_bitstream(gb BUILD ${build} COMPONENT gb_top CST nes.cst PARAMS BUILD_ID=${gb_id}
                   CLOCKS sclk=46.40625 pclk=74.25 fclk=371.25 SEED 3)
# The Master System under the test shell, with HDMI (rtl/sms_top.sv): the NES's clocks, master ticks
# at 4/17 of the system's (1.7% fast of the console's, to keep pace with the display).
get_property(sms_id GLOBAL PROPERTY RS_SMS_BUILD_ID)
rs_board_bitstream(sms BUILD ${build} COMPONENT sms_top CST nes.cst PARAMS BUILD_ID=${sms_id}
                   CLOCKS sclk=46.40625 pclk=74.25 fclk=371.25 SEED 1)
