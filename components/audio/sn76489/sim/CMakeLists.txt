# SPDX-License-Identifier: Apache-2.0
rs_sim_test(sn76489_test SOURCES sn76489_test.cpp)
rs_verilate(sn76489_test COMPONENT sn76489 PREFIX Vsn76489)
