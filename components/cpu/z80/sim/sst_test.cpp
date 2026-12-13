// SPDX-License-Identifier: Apache-2.0
// SingleStepTests' Z80 cases (github.com/SingleStepTests/z80, fetched into
// $RS_TESTROMS/z80 by testroms/fetch.py): 1,000 for each of 1,604 opcodes,
// prefixed ones included. Each gives the registers (WZ, Q and P among them)
// and memory before one instruction and after it, and the bus in every
// T-state in between, from the opcode's fetch on. The registers go in through
// the save-state port; then each T-state's pins must be the ones listed (the
// address in every T-state, the strobes, and a write's data), the instruction
// must end after the last one, and the registers, memory and port writes
// must match. A port read returns the case's port value.
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include "json.hpp"
#include "z80_bench.hpp"

namespace {

std::string hex(int64_t v, int w) {
    char b[24];
    std::snprintf(b, sizeof b, "%0*llX", w, static_cast<long long>(v));
    return b;
}

Z80Regs read_regs(const json::Value& s) {
    auto u8 = [&](const char* k) { return static_cast<uint8_t>(s[k].i()); };
    auto u16 = [&](const char* k) { return static_cast<uint16_t>(s[k].i()); };
    Z80Regs r{};
    r.a = u8("a"); r.f = u8("f"); r.b = u8("b"); r.c = u8("c");
    r.d = u8("d"); r.e = u8("e"); r.h = u8("h"); r.l = u8("l");
    r.af_ = u16("af_"); r.bc_ = u16("bc_"); r.de_ = u16("de_"); r.hl_ = u16("hl_");
    r.ix = u16("ix"); r.iy = u16("iy"); r.sp = u16("sp"); r.pc = u16("pc"); r.wz = u16("wz");
    r.i = u8("i"); r.r = u8("r"); r.im = u8("im"); r.q = u8("q");
    r.iff1 = s["iff1"].i() != 0; r.iff2 = s["iff2"].i() != 0; r.p = s["p"].i() != 0; r.ei = s["ei"].i() != 0;
    return r;
}

std::string pins(const TState& t) {
    std::string s = "$" + hex(t.addr, 4) + " ";
    s += t.rd ? 'r' : '-';
    s += t.wr ? 'w' : '-';
    s += t.mreq ? 'm' : '-';
    s += t.iorq ? 'i' : '-';
    if (t.wr) s += " $" + hex(t.data, 2);
    return s;
}

// Runs one case on b (its memory zeroed); returns "" if it passes, else what differed.
std::string run_case(Z80Bench& b, const json::Value& t) {
    const auto& in = t["initial"];
    const auto& out = t["final"];
    for (const auto& kv : in["ram"].arr) b.ram[kv[0].i()] = static_cast<uint8_t>(kv[1].i());
    std::vector<std::pair<uint16_t, uint8_t>> ports_in, ports_out;
    if (t.has("ports"))
        for (const auto& pv : t["ports"].arr) {
            auto e = std::make_pair(static_cast<uint16_t>(pv[0].i()), static_cast<uint8_t>(pv[1].i()));
            (pv[2].str == "r" ? ports_in : ports_out).push_back(e);
        }
    size_t next_in = 0;
    b.port_in = [&](uint16_t) { return next_in < ports_in.size() ? ports_in[next_in++].second : uint8_t{0xFF}; };
    b.port_out.clear();
    Z80Regs want_in = read_regs(in);
    b.set_regs(want_in);

    std::ostringstream err;
    const auto& cycles = t["cycles"].arr;
    for (size_t i = 0; i < cycles.size(); i++) {
        const auto& c = cycles[i];
        if (i > 0 && b.boundary()) {
            err << "ended after " << i << " T-states, not " << cycles.size();
            return err.str();
        }
        TState got = b.tick();
        const std::string& f = c[2].str;
        TState want{static_cast<uint16_t>(c[0].i()), f[0] == 'r', f[1] == 'w', f[2] == 'm', f[3] == 'i',
                    static_cast<uint8_t>(c[1].kind == json::Value::Null ? 0 : c[1].i()), false, false};
        bool ok = got.addr == want.addr && got.rd == want.rd && got.wr == want.wr && got.mreq == want.mreq &&
                  got.iorq == want.iorq && (!want.wr || got.data == want.data);
        if (!ok) {
            err << "T-state " << i << ": " << pins(got) << ", expected " << pins(want);
            return err.str();
        }
    }
    if (!b.boundary()) {
        err << "still running after " << cycles.size() << " T-states";
        return err.str();
    }
    Z80Regs got = b.regs();
    Z80Regs want = read_regs(out);
    auto cmp = [&](const char* name, int64_t g, int64_t w, int digits) {
        if (g != w) err << " " << name << " $" << hex(g, digits) << " (expected $" << hex(w, digits) << ")";
    };
    cmp("A", got.a, want.a, 2);
    cmp("F", got.f, want.f, 2);
    cmp("B", got.b, want.b, 2);
    cmp("C", got.c, want.c, 2);
    cmp("D", got.d, want.d, 2);
    cmp("E", got.e, want.e, 2);
    cmp("H", got.h, want.h, 2);
    cmp("L", got.l, want.l, 2);
    cmp("AF'", got.af_, want.af_, 4);
    cmp("BC'", got.bc_, want.bc_, 4);
    cmp("DE'", got.de_, want.de_, 4);
    cmp("HL'", got.hl_, want.hl_, 4);
    cmp("IX", got.ix, want.ix, 4);
    cmp("IY", got.iy, want.iy, 4);
    cmp("SP", got.sp, want.sp, 4);
    cmp("PC", got.pc, want.pc, 4);
    cmp("WZ", got.wz, want.wz, 4);
    cmp("I", got.i, want.i, 2);
    cmp("R", got.r, want.r, 2);
    cmp("IM", got.im, want.im, 1);
    cmp("Q", got.q, want.q, 2);
    cmp("IFF1", got.iff1, want.iff1, 1);
    cmp("IFF2", got.iff2, want.iff2, 1);
    cmp("P", got.p, want.p, 1);
    cmp("EI", got.ei, want.ei, 1);
    for (const auto& kv : out["ram"].arr)
        if (b.ram[kv[0].i()] != kv[1].i())
            err << " [$" << hex(kv[0].i(), 4) << "] $" << hex(b.ram[kv[0].i()], 2) << " (expected $"
                << hex(kv[1].i(), 2) << ")";
    if (b.port_out != ports_out) err << " port writes differ";
    // Leave memory zeroed for the next case.
    for (const auto& kv : in["ram"].arr) b.ram[kv[0].i()] = 0;
    for (const auto& kv : out["ram"].arr) b.ram[kv[0].i()] = 0;
    return err.str();
}

struct FileResult {
    std::string name;
    size_t cases = 0, failed = 0;
    std::string first;
};

} // namespace

TEST_CASE("Z80 passes SingleStepTests' 1,604,000 cases") {
    std::filesystem::path dir = std::filesystem::path(RS_TESTROMS) / "z80" / "v1";
    if (!std::filesystem::exists(dir)) SKIP(dir.string() << " not found: run testroms/fetch.py");
    std::vector<std::filesystem::path> files;
    for (const auto& e : std::filesystem::directory_iterator(dir))
        if (e.path().extension() == ".json") files.push_back(e.path());
    std::sort(files.begin(), files.end());
    // Z80_SST_ONLY: a comma-separated list of file names without .json ("ed b0,dd 34"), while debugging.
    if (const char* only = std::getenv("Z80_SST_ONLY")) {
        std::string list = std::string(",") + only + ",";
        std::erase_if(files, [&](const auto& f) { return list.find("," + f.stem().string() + ",") == std::string::npos; });
    } else {
        REQUIRE(files.size() == 1604);
    }

    std::vector<FileResult> results(files.size());
    std::atomic<size_t> next{0};
    auto worker = [&] {
        Z80Bench b;
        for (size_t k; (k = next++) < files.size();) {
            std::ifstream in(files[k]);
            std::stringstream ss;
            ss << in.rdbuf();
            json::Value tests = json::parse(ss.str());
            FileResult& r = results[k];
            r.name = files[k].filename().string();
            for (const auto& t : tests.arr) {
                r.cases++;
                std::string e = run_case(b, t);
                if (!e.empty() && r.failed++ == 0) r.first = t["name"].str + ": " + e;
                if (!e.empty()) b.ram.fill(0);
            }
        }
    };
    unsigned n = std::clamp(std::thread::hardware_concurrency(), 1u, 8u);
    std::vector<std::thread> pool;
    for (unsigned i = 0; i < n; i++) pool.emplace_back(worker);
    for (auto& th : pool) th.join();

    size_t cases = 0, failed = 0, failed_ops = 0;
    std::string report;
    for (const auto& r : results) {
        cases += r.cases;
        if (r.failed) {
            failed += r.failed;
            if (failed_ops++ < 60)
                report += "\n  " + r.name + ": " + std::to_string(r.failed) + " of " + std::to_string(r.cases) +
                          " fail; first " + r.first;
        }
    }
    INFO(cases << " cases, " << failed << " failing in " << failed_ops << " opcodes" << report);
    if (!std::getenv("Z80_SST_ONLY")) CHECK(cases == 1604000);
    CHECK(failed == 0);
}
