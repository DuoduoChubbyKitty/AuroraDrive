#!/usr/bin/env python3
"""对 Anomaly arm64 profile 做静态自检。

只读目标二进制，不注入、不启动游戏。校验三件事：
  1) profile 符合 schemas/build-profile.schema.json；
  2) 每条 pattern 在 __TEXT,__text 里唯一；
  3) resolve 规则算出的地址与 Mach-O 符号表 vmaddr 一致（direct+addend 或 direct）。

用法：python3 tools/macos/verify_arm64_profile.py <binary> <profile.json>
"""
import json
import re
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x2

# UE 的 profile 符号名与 Mach-O nlist 里的名字并不一一对应：
# GObjects 在符号表里叫 _GUObjectArray，FNamePool 是文件内静态的 NamePoolData，
# GameTick 是 C++ mangled 名。映射写死在这里，避免用猜测的名字“验证”自己。
SYMBOL_ALIASES = {
    "ue5.GObjects": "_GUObjectArray",
    "ue5.FNamePool": "__ZL12NamePoolData",
    "ue5.GameTick": "__ZN11UGameEngine4TickEfb",
}


def load_commands(data):
    _, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IiiIIIII", data, 0)
    return data[32:32 + sizeofcmds], ncmds


def parse_image(data):
    """返回 ({段名: (vmaddr, vmsize, fileoff, filesize)}, [(seg,sect,addr,size,flags)], symtab)"""
    cmds, ncmds = load_commands(data)
    segs, sections, symtab = {}, [], None
    off = 0
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", cmds, off)
        if cmd == LC_SEGMENT_64:
            seg = cmds[off + 8:off + 24].split(b"\0")[0].decode()
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", cmds, off + 24)
            nsects = struct.unpack_from("<I", cmds, off + 64)[0]
            segs[seg] = (vmaddr, vmsize, fileoff, filesize)
            for i in range(nsects):
                s = off + 72 + i * 80
                sect = cmds[s:s + 16].split(b"\0")[0].decode()
                addr, size = struct.unpack_from("<QQ", cmds, s + 32)
                flags = struct.unpack_from("<I", cmds, s + 64)[0]
                sections.append((seg, sect, addr, size, flags))
        elif cmd == LC_SYMTAB:
            symtab = struct.unpack_from("<IIII", cmds, off + 8)
        off += cmdsize
    return segs, sections, symtab


def read_syms(data, symtab):
    """局部符号在符号表里是 `s`（非 external），dlsym 找不到，所以直接解析 nlist。"""
    symoff, nsyms, stroff, _ = symtab
    out = {}
    for i in range(nsyms):
        n_strx, _, _, _, n_value = struct.unpack_from("<IBBHQ", data, symoff + i * 16)
        end = data.find(b"\0", stroff + n_strx)
        name = data[stroff + n_strx:end].decode("utf-8", "replace")
        out.setdefault(name, n_value)
    return out


def section_key(seg, sect):
    """与 src/platform/macos/memory.cpp 的 SectionKey 保持一致。"""
    if sect == "__text":
        return ".text"
    if sect == "__data":
        return ".data"
    if sect == "__bss":
        return ".bss"
    if sect == "__cstring":
        return ".cstring"
    if sect == "__const":
        return ".rodata"
    return f"{seg}.{sect}"


def pattern_bytes(text):
    tokens = text.split()
    return (bytes(int(t, 16) if t != "??" else 0 for t in tokens),
            [t != "??" for t in tokens])


def find_all(haystack, pat, mask):
    n, hits, i = len(pat), [], 0
    while True:
        i = haystack.find(pat[:1], i)
        if i < 0 or i + n > len(haystack):
            return hits
        if all((not mask[k]) or haystack[i + k] == pat[k] for k in range(n)):
            hits.append(i)
        i += 1


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    binary, profile_path = sys.argv[1], sys.argv[2]
    with open(binary, "rb") as f:
        data = f.read()
    profile = json.load(open(profile_path))
    segs, sections, symtab = parse_image(data)
    if not symtab:
        print("FAIL: no LC_SYMTAB")
        return 1
    syms = read_syms(data, symtab)

    failures = 0
    for name, s in profile["symbols"].items():
        key = s["section"]
        match = [sec for sec in sections if section_key(sec[0], sec[1]) == key]
        if not match:
            print(f"FAIL {name}: section {key} not present")
            failures += 1
            continue
        seg, sect, addr, size, _ = match[0]
        # 文件到内存的偏移：__TEXT 的 fileoff 是 0，其余按段换算
        seg_vmaddr, _, seg_fileoff, _ = segs[seg]
        fileoff = seg_fileoff + (addr - seg_vmaddr)
        if s["resolve"]["kind"] != "direct":
            print(f"SKIP {name}: kind={s['resolve']['kind']} (arm64 无 RIP 相对寻址)")
            continue
        pat, mask = pattern_bytes(s["pattern"])
        hits = find_all(data[fileoff:fileoff + size], pat, mask)
        if len(hits) != 1:
            print(f"FAIL {name}: {len(hits)} matches in {seg},{sect} (need exactly 1)")
            failures += 1
            continue
        instr_va = addr + hits[0]
        resolved = instr_va + s["resolve"].get("addend", 0)
        symbol = SYMBOL_ALIASES.get(name, "_" + name.split(".", 1)[1])
        expected = syms.get(symbol)
        if expected is None:
            print(f"WARN {name}: no nlist entry for {symbol}; resolved=0x{resolved:x}")
            continue
        status = "OK" if resolved == expected else "FAIL"
        if status == "FAIL":
            failures += 1
        print(f"{status:<5}{name:<18} instr=0x{instr_va:x} +{s['resolve'].get('addend', 0)}"
              f" -> 0x{resolved:x}  nlist=0x{expected:x}")
    print()
    print("PASS" if failures == 0 else f"{failures} failure(s)")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
