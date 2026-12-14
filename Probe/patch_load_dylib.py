#!/usr/bin/env python3
"""
给 Mach-O 追加/移除一条 LC_LOAD_DYLIB，用于把探测 dylib 注入游戏本体。

为什么需要这个工具：
  DYLD_INSERT_LIBRARIES 只作用于外壳进程；异环本体由 LaunchServices 另起，
  环境被完全重置（实测 marker 与 DYLD_* 都丢失）。所以唯一可靠的注入点是
  在本体的 load command 表里加一条 LC_LOAD_DYLIB —— dyld 加载主程序时就会
  把我们的 dylib 装进同一个进程。

关键约束：
  · 必须在 load command 区末尾的空洞里插入；该空洞由 __TEXT 首个 section
    的文件偏移决定。本机异环实测有 84856 字节可用，需 80 字节。
  · 插入后 ncmds+1、sizeofcmds+cmdsize，且必须重新签名，否则内核拒绝执行。
  · 必须幂等：已存在同路径时不再重复插入。
  · 必须可撤销：--remove 把这条命令删掉并还原头部。

用法：
  patch_load_dylib.py <macho> add <dylib_path>
  patch_load_dylib.py <macho> remove <dylib_path>
  patch_load_dylib.py <macho> list
"""

import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
LC_LOAD_DYLIB = 0xC
LC_SEGMENT_64 = 0x19
HEADER_SIZE = 32
DYLIB_CMD_SIZE = 24  # dylib_command 固定部分


def read_header(data):
    magic, cputype, cpusubtype, ftype, ncmds, sizeofcmds, flags, _ = struct.unpack_from(
        "<IiiIIIII", data, 0
    )
    if magic != MH_MAGIC_64:
        raise SystemExit(f"不是 64 位 Mach-O（magic={magic:#x}）")
    return ncmds, sizeofcmds


def walk_load_commands(data, ncmds):
    """逐条产出 (offset, cmd, cmdsize)。越界即报错，避免半解析。"""
    off = HEADER_SIZE
    for _ in range(ncmds):
        if off + 8 > len(data):
            raise SystemExit(f"load command 越界于 {off}")
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmdsize < 8:
            raise SystemExit(f"cmdsize 非法 {cmdsize} 于 {off}")
        yield off, cmd, cmdsize
        off += cmdsize


def first_section_offset(data, ncmds):
    """返回最靠前的段数据文件偏移，决定 load command 区后面还剩多少空洞。"""
    min_off = None
    for off, cmd, cmdsize in walk_load_commands(data, ncmds):
        if cmd != LC_SEGMENT_64:
            continue
        # segment_command_64: cmd(4) cmdsize(4) segname(16) vmaddr(8) vmsize(8)
        #                     fileoff(8) filesize(8) maxprot(4) initprot(4)
        #                     nsects(4) flags(4) = 72 字节
        fileoff = struct.unpack_from("<Q", data, off + 40)[0]
        nsects = struct.unpack_from("<I", data, off + 64)[0]
        if fileoff > 0 and (min_off is None or fileoff < min_off):
            min_off = fileoff
        # section_64: sectname(16) segname(16) addr(8) size(8) offset(4) ...
        for s in range(nsects):
            sec = off + 72 + s * 80
            sec_off = struct.unpack_from("<I", data, sec + 48)[0]
            if sec_off > 0 and (min_off is None or sec_off < min_off):
                min_off = sec_off
    return min_off


def existing_dylib_offsets(data, ncmds):
    """返回所有 LC_LOAD_DYLIB 的 (offset, cmdsize, path)。"""
    found = []
    for off, cmd, cmdsize in walk_load_commands(data, ncmds):
        if cmd != LC_LOAD_DYLIB:
            continue
        name_off = struct.unpack_from("<I", data, off + 8)[0]
        tail = data[off + name_off : off + cmdsize]
        path = tail.split(b"\0", 1)[0].decode(errors="replace")
        found.append((off, cmdsize, path))
    return found


def build_command(path):
    encoded = path.encode() + b"\0"
    total = (DYLIB_CMD_SIZE + len(encoded) + 7) & ~7  # 8 字节对齐
    buf = bytearray(total)
    struct.pack_into("<II", buf, 0, LC_LOAD_DYLIB, total)
    # dylib_command: name.offset(4) timestamp(4) current_version(4) compat_version(4)
    struct.pack_into("<IIII", buf, 8, DYLIB_CMD_SIZE, 2, 0x10000, 0x10000)
    buf[DYLIB_CMD_SIZE : DYLIB_CMD_SIZE + len(encoded)] = encoded
    return bytes(buf)


def patch_header_ints(data, ncmds, sizeofcmds):
    out = bytearray(data)
    struct.pack_into("<II", out, 16, ncmds, sizeofcmds)
    return out


def cmd_add(data, dylib_path):
    ncmds, sizeofcmds = read_header(data)

    for _, _, path in existing_dylib_offsets(data, ncmds):
        if path == dylib_path:
            print(f"已存在同路径条目，跳过：{path}")
            return None

    room_start = HEADER_SIZE + sizeofcmds
    floor = first_section_offset(data, ncmds)
    if floor is None:
        raise SystemExit("找不到任何段数据偏移，无法确定空洞")
    room = floor - room_start

    new_cmd = build_command(dylib_path)
    if len(new_cmd) > room:
        raise SystemExit(f"空间不足：需要 {len(new_cmd)}，空洞仅 {room}")

    # 新命令紧随现有命令之后；旧位置内容一定是空洞里的零字节
    out = patch_header_ints(data, ncmds + 1, sizeofcmds + len(new_cmd))
    out[room_start : room_start + len(new_cmd)] = new_cmd
    print(f"插入成功：ncmds {ncmds}->{ncmds + 1}, sizeofcmds {sizeofcmds}->{sizeofcmds + len(new_cmd)}")
    print(f"  命令长度 {len(new_cmd)} 字节，空洞剩余 {room - len(new_cmd)} 字节")
    return bytes(out)


def cmd_remove(data, dylib_path):
    ncmds, sizeofcmds = read_header(data)
    target = None
    for off, cmdsize, path in existing_dylib_offsets(data, ncmds):
        if path == dylib_path:
            target = (off, cmdsize)
            break
    if target is None:
        print(f"未找到条目，无需移除：{dylib_path}")
        return None

    off, cmdsize = target
    out = bytearray(data)
    end = HEADER_SIZE + sizeofcmds
    # 用后续命令整体前移覆盖掉目标，尾部补零
    out[off:end - cmdsize] = out[off + cmdsize : end]
    out[end - cmdsize : end] = b"\0" * cmdsize
    result = patch_header_ints(bytes(out), ncmds - 1, sizeofcmds - cmdsize)
    print(f"移除成功：ncmds {ncmds}->{ncmds - 1}, 释放 {cmdsize} 字节")
    return bytes(result)


def cmd_list(data):
    ncmds, _ = read_header(data)
    entries = existing_dylib_offsets(data, ncmds)
    print(f"ncmds={ncmds}，LC_LOAD_DYLIB 共 {len(entries)} 条")
    for _, _, path in entries:
        print(f"  {path}")


def main(argv):
    if len(argv) < 3:
        raise SystemExit(__doc__)
    macho, action = argv[1], argv[2]

    with open(macho, "rb") as f:
        data = f.read()

    if action == "list":
        cmd_list(data)
        return
    if len(argv) < 4:
        raise SystemExit("add/remove 需要 dylib 路径参数")
    dylib_path = argv[3]

    result = cmd_add(data, dylib_path) if action == "add" else cmd_remove(data, dylib_path)
    if result is None:
        return
    with open(macho, "wb") as f:
        f.write(result)
    print(f"已写回：{macho}")


if __name__ == "__main__":
    main(sys.argv)