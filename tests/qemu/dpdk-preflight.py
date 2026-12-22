#!/usr/bin/env python3
"""Portability preflight for the DPDK consumer binary.

Fails when the binary contains AVX-512 (EVEX-prefixed) instructions: the
GitHub-hosted fleet mixes Xeon generations and AMD pools without AVX-512,
and a binary built with a native march crashes there during pre-main
constructors before it can print anything. A byte-grep over `objdump -d`
is not good enough (wrapped encodings put arbitrary bytes at line starts),
so this sweeps every executable section with capstone and only counts real
instruction boundaries. Usage: dpdk-preflight.py <binary>
"""
import sys

from elftools.elf.elffile import ELFFile
import capstone

EVEX_PREFIX = 0x62
SHF_EXECINSTR = 0x4


def main() -> int:
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} <binary>", file=sys.stderr)
        return 2
    path = sys.argv[1]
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
            "binary contains AVX-512 code; rebuild with a baseline "
            "cpu_instruction_set (the suite SIGILLs on non-AVX-512 runners)",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
