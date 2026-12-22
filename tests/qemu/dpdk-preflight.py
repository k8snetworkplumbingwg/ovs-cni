#!/usr/bin/env python3
"""EVEX census for the DPDK consumer binary.

Counts AVX-512 (EVEX-prefixed) instructions across every executable
section with capstone (a byte-grep over `objdump -d` is not good enough:
wrapped encodings put arbitrary bytes at line starts).

A machine=default DPDK build still contains some EVEX: DPDK compiles a
handful of files with explicit AVX-512 flags for runtime-CPUID-dispatched
fast paths, which never execute on a CPU without AVX-512. The portability
GATE is therefore behavioral (the workflow runs the binary under
qemu-x86_64 -cpu haswell); this census is the diagnostic that explains a
gate failure. Exit status is always 0 unless --gate is passed, which fails
when any EVEX is found at all (only useful for builds that should carry
none). Usage: dpdk-preflight.py [--gate] <binary>
"""
import sys

from elftools.elf.elffile import ELFFile
import capstone

EVEX_PREFIX = 0x62
SHF_EXECINSTR = 0x4


def main() -> int:
    args = [a for a in sys.argv[1:] if a != "--gate"]
    gate = len(args) != len(sys.argv) - 1
    if len(args) != 1:
        print(f"usage: {sys.argv[0]} [--gate] <binary>", file=sys.stderr)
        return 2
    path = args[0]
    found = []
    with open(path, "rb") as f:
        elf = ELFFile(f)
        md = capstone.Cs(capstone.CS_ARCH_X86, capstone.CS_MODE_64)
        # Skip undecodable bytes instead of stopping the sweep.
        md.skipdata = True
        for section in elf.iter_sections():
            flags = section["sh_flags"]
            size = section["sh_size"]
            if not size or (flags & SHF_EXECINSTR) == 0:
                continue
            data = section.data()
            for insn in md.disasm(data, section["sh_addr"]):
                if insn.bytes and insn.bytes[0] == EVEX_PREFIX:
                    found.append((section.name, insn.address, insn.mnemonic))
    for name, addr, mnem in found[:20]:
        print(f"AVX-512 instruction in {name} at {addr:#x}: {mnem}")
    print(f"evex_instructions={len(found)}")
    if found:
        print(
            "AVX-512 instructions present; DPDK's machine=default build "
            "keeps them inside runtime-CPUID-dispatched paths, so this is "
            "informational unless the qemu-user gate fails",
            file=sys.stderr,
        )
        if gate:
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
