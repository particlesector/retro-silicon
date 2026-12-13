# SPDX-License-Identifier: Apache-2.0
rs_component(sms RTL rtl/sms.sv DEPENDS cpu_z80)
rs_component(sms_cart RTL rtl/sms_cart.sv)
rs_component(sms_sys RTL rtl/sms_sys.sv DEPENDS sms sms_cart por clock_enable test_shell)
rs_build_id(sms_id sms_sys)
set_property(GLOBAL PROPERTY RS_SMS_BUILD_ID ${sms_id})
add_subdirectory(sim)
