# SPDX-License-Identifier: Apache-2.0
# Bitstreams for the PYNQ-Z2, built when openXC7 is on PATH.
# Board tops: a system plus this board's pins. Linted with or without the tools.
rs_component(pynq_echo_top RTL rtl/pynq_echo_top.sv DEPENDS uart_echo)
rs_component(pynq_shell_ram_top RTL rtl/pynq_shell_ram_top.sv DEPENDS shell_ram)
rs_component(ps7_hp0 RTL ../xilinx/rtl/ps7_hp0.sv
             LINT ${PROJECT_SOURCE_DIR}/boards/xilinx/lint/xilinx_prims.sv)
rs_component(pynq_shell_ddr_top RTL rtl/pynq_shell_ddr_top.sv DEPENDS shell_axi ps7_hp0
             LINT ${PROJECT_SOURCE_DIR}/boards/xilinx/lint/xilinx_prims.sv)
rs_component(tmds_phy_xc7 RTL ../xilinx/rtl/tmds_phy_xc7.sv
             LINT ${PROJECT_SOURCE_DIR}/boards/xilinx/lint/xilinx_prims.sv)
rs_component(pynq_nes_top RTL rtl/pynq_nes_top.sv DEPENDS nes_axi ps7_hp0 tmds_phy_xc7
             LINT ${PROJECT_SOURCE_DIR}/boards/xilinx/lint/xilinx_prims.sv)
rs_component(pynq_a2600_top RTL rtl/pynq_a2600_top.sv DEPENDS a2600_sys tmds_phy_xc7
             LINT ${PROJECT_SOURCE_DIR}/boards/xilinx/lint/xilinx_prims.sv)
rs_component(pynq_gb_top RTL rtl/pynq_gb_top.sv DEPENDS gb_axi ps7_hp0 tmds_phy_xc7
             LINT ${PROJECT_SOURCE_DIR}/boards/xilinx/lint/xilinx_prims.sv)
rs_component(pynq_sms_top RTL rtl/pynq_sms_top.sv DEPENDS sms_axi ps7_hp0 tmds_phy_xc7
             LINT ${PROJECT_SOURCE_DIR}/boards/xilinx/lint/xilinx_prims.sv)
add_subdirectory(../xilinx/sim xilinx_sim)

if(NOT RS_BITSTREAMS OR NOT RS_NEXTPNR_XILINX)
    return()
endif()

set(build ${CMAKE_CURRENT_SOURCE_DIR}/build.sh)

rs_board_bitstream(pynq_uart_echo BUILD ${build} VENDOR xilinx COMPONENT pynq_echo_top CST pins.xdc)
get_property(shell_ram_id GLOBAL PROPERTY RS_SHELL_RAM_BUILD_ID)
rs_board_bitstream(pynq_shell_ram BUILD ${build} VENDOR xilinx COMPONENT pynq_shell_ram_top CST pins.xdc
                   PARAMS BUILD_ID=${shell_ram_id})
get_property(shell_axi_id GLOBAL PROPERTY RS_SHELL_AXI_BUILD_ID)
# The DDR3 through HP0: the DDR must be set up over JTAG first (rig-run does).
rs_board_bitstream(pynq_shell_ddr BUILD ${build} VENDOR xilinx COMPONENT pynq_shell_ddr_top CST pins.xdc
                   PARAMS BUILD_ID=${shell_axi_id})
get_property(nes_axi_id GLOBAL PROPERTY RS_NES_AXI_BUILD_ID)
# The NES makes its own clocks (rtl/pynq_nes_top.sv): 37.125 MHz for the
# system, 74.25 MHz for the HDMI pixels and 371.25 MHz for their serializers.
# Its PRG ROM is in the DDR3: rig-run sets that up over JTAG first.
rs_board_bitstream(pynq_nes BUILD ${build} VENDOR xilinx COMPONENT pynq_nes_top CST nes.xdc
                   PARAMS BUILD_ID=${nes_axi_id})
get_property(a2600_id GLOBAL PROPERTY RS_A2600_BUILD_ID)
# The Atari 2600 on the NES's clocks and pins, its cartridge's ROM in block RAM: no DDR3 setup.
rs_board_bitstream(pynq_a2600 BUILD ${build} VENDOR xilinx COMPONENT pynq_a2600_top CST nes.xdc
                   PARAMS BUILD_ID=${a2600_id})
# The Game Boy on the same clocks and pins, its cartridge's ROM in the DDR3 (gb_axi): rig-run sets
# that up over JTAG first.
get_property(gb_axi_id GLOBAL PROPERTY RS_GB_AXI_BUILD_ID)
rs_board_bitstream(pynq_gb BUILD ${build} VENDOR xilinx COMPONENT pynq_gb_top CST nes.xdc
                   PARAMS BUILD_ID=${gb_axi_id})
# The Master System on the same clocks and pins, its cartridge's ROM in the DDR3 (sms_axi): rig-run
# sets that up over JTAG first.
get_property(sms_axi_id GLOBAL PROPERTY RS_SMS_AXI_BUILD_ID)
rs_board_bitstream(pynq_sms BUILD ${build} VENDOR xilinx COMPONENT pynq_sms_top CST nes.xdc
                   PARAMS BUILD_ID=${sms_axi_id})
