# SPDX-License-Identifier: Apache-2.0
rs_component(sms_cart_top RTL sms_cart_top.sv DEPENDS sms sms_cart)
rs_sim_test(sms_roms_test SOURCES sms_roms_test.cpp)
rs_verilate(sms_roms_test COMPONENT sms_cart_top PREFIX Vsms_cart_top)
target_link_libraries(sms_roms_test PRIVATE rs_harness)  # rig/sms.hpp: mapper_for
target_compile_definitions(sms_roms_test PRIVATE RS_TESTROMS="${RS_TESTROMS}"
    RS_SMS_MANIFEST="${PROJECT_SOURCE_DIR}/testroms/manifest-sms.toml"
    RS_SMS_GOLDEN="${PROJECT_SOURCE_DIR}/harness/golden/sms_frames_crc32.txt"
    RS_SMS_PSG_GOLDEN="${PROJECT_SOURCE_DIR}/harness/golden/sms_psg_crc32.txt"
    RS_SMS_AUDIO_GOLDEN="${PROJECT_SOURCE_DIR}/harness/golden/sms_audio_crc32.txt")
rs_sim_test(sms_test SOURCES sms_test.cpp)
rs_verilate(sms_test COMPONENT sms_cart_top PREFIX Vsms_cart_top)
