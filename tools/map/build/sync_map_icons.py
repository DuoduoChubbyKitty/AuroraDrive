#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
sync_map_icons.py — 把上游 MaaNTE-Map 的分类图标抄进 models/map_icons/

为什么要有这个脚本（而不是手工 cp）：
  上游 57 个分类的图标在 `public/icons/` 下（png），我们 App 读
  `models/map_icons/<basename>.webp`（MapWiring.swift:170-171 与
  CategoryPanel.swift:187 的既定契约）。上游一更新就要重抄，手工抄必然漏。

抄写规则（**不猜、可复核**）：
  1. 只抄「当前 57 个分类实际引用到的」图标（读 map_categories.json 的 icon 字段）。
     不整目录 cp —— 上游 public/icons 里有未被引用的历史文件，抄进来只是垃圾。
  2. 输出 **webp**：App 侧固定拼 `.webp`（MapWiring.swift:171）。
     用 sips 转码（macOS 自带，无第三方依赖）。
  3. 已存在且哈希一致 → 跳过（幂等，可反复跑）。
  4. 缺图标 → 打印清单并**返回非 0**，不静默。

用法：
    python3 tools/map/build/sync_map_icons.py            # 同步
    python3 tools/map/build/sync_map_icons.py --check     # 只检查缺哪些，不写
"""

import argparse
import hashlib
import json
import os
import subprocess
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(_HERE, "..", "..", ".."))

UPSTREAM_ICON_DIRS = [
    os.path.join(ROOT, ".upstream-fetch", "MaaNTE-Map-latest", "public", "icons"),
    os.path.join(ROOT, "tools", "mapweb", "MaaNTE-Map", "public", "icons"),
]
OUT_DIR = os.path.join(ROOT, "models", "map_icons")
ICON_MAP = os.path.join(ROOT, "models", "map_icon_map.json")


def file_signature(path):
    """跨格式的「内容指纹」：尺寸 + 前 64KB 哈希。
    ⚠️ 不能直接对所有文件做 sha256：本地是 webp、上游是 png，
    同一张图两种编码哈希必然不同，会永远判「不一致」。故用尺寸+抽样哈希，
    只用于「同编码格式」的比较（webp vs webp）。"""
    st = os.stat(path)
    h = hashlib.sha256()
    with open(path, "rb") as f:
        h.update(f.read(65536))
    return (st.st_size, h.hexdigest())


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def find_upstream_icon(basename):
    """在上游图标目录里找 <basename>.png（也接受 webp/jpg）。返回路径或 None。"""
    for d in UPSTREAM_ICON_DIRS:
        if not os.path.isdir(d):
            continue
        for root, _dirs, files in os.walk(d):
            for ext in (".png", ".webp", ".jpg"):
                cand = basename + ext
                if cand in files:
                    return os.path.join(root, cand)
    return None


def find_cwebp():
    """找 cwebp。⚠️ 实测 macOS 的 sips **能读 webp 但写不了**
    （报 "Can't write format: org.webmproject.webp"），故改用 cwebp。
    本机实测在 /opt/homebrew/bin/cwebp（Homebrew 的 webp 包）。"""
    for c in ("/opt/homebrew/bin/cwebp", "/usr/local/bin/cwebp", "cwebp"):
        if os.path.isabs(c):
            if os.path.exists(c):
                return c
        else:
            from shutil import which
            if which(c):
                return c
    return None


def to_webp(src, dst):
    """转成 webp。失败时如实抛出，不静默。"""
    cwebp = find_cwebp()
    if not cwebp:
        raise RuntimeError("找不到 cwebp（sips 写不了 webp）。装法: brew install webp")
    proc = subprocess.run(
        [cwebp, "-quiet", "-q", "90", src, "-o", dst],
        capture_output=True, text=True)
    if proc.returncode != 0 or not os.path.exists(dst):
        raise RuntimeError(f"cwebp 转码失败 {os.path.basename(src)}: "
                           f"{proc.stderr.strip() or proc.stdout.strip()}")
    return dst


def main():
    ap = argparse.ArgumentParser(description="同步上游分类图标到 models/map_icons/")
    ap.add_argument("--check", action="store_true", help="只报告缺口，不写文件")
    args = ap.parse_args()

    if not os.path.exists(ICON_MAP):
        print(f"✗ 缺 {ICON_MAP}，先跑 build_locations.py")
        return 2
    with open(ICON_MAP, "r", encoding="utf-8") as f:
        mapping = json.load(f)

    icon_map = mapping.get("map") or {}
    if not icon_map:
        print("✗ map_icon_map.json 里没有 map 字段")
        return 2

    os.makedirs(OUT_DIR, exist_ok=True)
    wanted = {cid: fn for cid, fn in icon_map.items() if fn}
    missing, written, skipped, legacy, pending = [], 0, 0, 0, []

    print(f"═══ 图标同步（{len(wanted)} 个分类需要图标）═══")
    for cid, filename in sorted(wanted.items()):
        dst = os.path.join(OUT_DIR, filename)
        base = filename.rsplit(".", 1)[0]
        src = find_upstream_icon(base)
        if not src:
            # 上游没有这个图标：本地若已有（旧体系占位）就保留并记为 legacy，否则记缺口
            if os.path.exists(dst):
                legacy += 1
                continue
            missing.append((cid, filename))
            continue
        # ⚠️ 不能只看「文件存在」就跳过（2026-11-25 踩坑）：
        #   旧的 Lost_wallet.webp 只有 922 字节的占位小图，与上游 57KB 原图不是一回事；
        #   macOS 大小写不敏感更让 lost_wallet.webp 直接解析到它。
        # 判「是否需要重抄」的正确做法：**先转码到临时文件，再与本地逐字节比**。
        #   （不能拿本地 webp 与上游 png 比哈希 —— 不同编码格式哈希必然不同。）
        if os.path.exists(dst):
            if src.lower().endswith(".webp"):
                if file_signature(dst) == file_signature(src):
                    skipped += 1
                    continue
            else:
                tmp_probe = dst + ".probe"
                try:
                    to_webp(src, tmp_probe)
                    same = file_signature(dst) == file_signature(tmp_probe)
                finally:
                    if os.path.exists(tmp_probe):
                        os.remove(tmp_probe)
                if same:
                    skipped += 1
                    continue

        if args.check:
            pending.append((cid, filename))
            continue
        if src.lower().endswith(".webp"):
            with open(src, "rb") as fi, open(dst, "wb") as fo:
                fo.write(fi.read())
        else:
            to_webp(src, dst)
        written += 1

    if missing:
        print(f"  ❌ 上游找不到图标 {len(missing)} 个：")
        for cid, fn in missing:
            print(f"       {cid} → {fn}")
    if args.check:
        print(f"  ℹ️ 已同步 {skipped} 个，待写 {len(pending)} 个，"
              f"保留旧图 {legacy} 个，缺 {len(missing)} 个（--check 未写盘）")
        return 1 if (missing or pending) else 0

    have = len([f for f in os.listdir(OUT_DIR) if f.lower().endswith(".webp")])
    print(f"  ✅ 本次写入 {written} 个，已同步 {skipped} 个，保留旧图 {legacy} 个；"
          f"目录现有 webp {have} 个")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main())