# SPDX-License-Identifier: Apache-2.0
rs_sim_test(cpu_z80_test SOURCES sst_test.cpp cpu_test.cpp)
rs_verilate(cpu_z80_test COMPONENT cpu_z80)
target_compile_definitions(cpu_z80_test PRIVATE RS_TESTROMS="${RS_TESTROMS}")
find_package(Threads REQUIRED)
target_link_libraries(cpu_z80_test PRIVATE Threads::Threads)
