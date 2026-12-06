"""生成 macOS 应用图标 PNG（从 assets/brand/ 规范矢量源渲染，纯 Python 标准库）。

用法：
    python3 -X utf8 tools/make_app_icon.py [--variant f1|f3|mono|magpie] [--out PATH] [--size 1024]
    python3 -X utf8 tools/make_app_icon.py --all   # 同时刷新 assets/icons/icon.png (F1)、icon-dark.png (F3) 与扩展图标

说明：
- 默认渲染 Phase Lens · F1 Crystal Emerald HIG 图标至 `assets/icons/icon.png`（`--all` 同时生成深色
  F3 图标 `assets/icons/icon-dark.png`，1024×1024，含 macOS HIG 9.8% 透明安全边距，主体 824×824 连续圆角，
  并刷新 `extension/icons/icon-{16,48,128}.png` 满幅圆角图标），供 `tools/build_native_mac_app.sh` 通过 `sips`
  + `iconutil` 编译为 `.icns`（及可选 `Assets.car`）。
- 优先使用 `rsvg-convert` 渲染透明 PNG（可回退至 `inkscape`）；零第三方 Python 依赖。
"""

from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BRAND_DIR, ICONS_DIR = ROOT / "assets" / "brand", ROOT / "assets" / "icons"
EXT_ICONS_DIR = ROOT / "extension" / "icons"
DEFAULT_OUT, DEFAULT_DARK_OUT = ICONS_DIR / "icon.png", ICONS_DIR / "icon-dark.png"
SIZE = 1024

VARIANT_SVGS: dict[str, Path] = {
    "f1": BRAND_DIR / "trove-appicon-f1-default-hig.svg",
    "f3": BRAND_DIR / "trove-appicon-f3-dark-hig.svg",
    "mono": BRAND_DIR / "trove-appicon-mono-dark-hig.svg",
    "magpie": BRAND_DIR / "archive" / "curio-magpie-symbol.svg",
}

_SQUIRCLE_1024_HIG = (
    "M 383.39 100 H 640.61 C 722.21 100 763.01 100 806.94 113.89 "
    "C 854.91 131.35 892.65 169.09 910.11 217.06 C 924 260.99 924 301.79 924 383.39 "
    "V 640.61 C 924 722.21 924 763.01 910.11 806.94 C 892.65 854.91 854.91 892.65 806.94 910.11 "
    "C 763.01 924 722.21 924 640.61 924 H 383.39 C 301.79 924 260.99 924 217.06 910.11 "
    "C 169.09 892.65 131.35 854.91 113.89 806.94 C 100 763.01 100 722.21 100 640.61 "
    "V 383.39 C 100 301.79 100 260.99 113.89 217.06 C 131.35 169.09 169.09 131.35 217.06 113.89 "
    "C 260.99 100 301.79 100 383.39 100 Z"
)


def _wrap_symbol_in_hig_tile(symbol_svg: Path, tile_start: str, tile_end: str, fg: str) -> str:
    raw = symbol_svg.read_text(encoding="utf-8")
    inner = re.sub(r"</svg>\s*$", "", re.sub(r"^.*?<svg[^>]*>", "", raw, count=1, flags=re.S), flags=re.S)
    inner = re.sub(r'fill="(?!none)[^"]+"', f'fill="{fg}"', inner)
    return (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">\n'
        '  <defs><linearGradient id="bg" x1="120" y1="100" x2="904" y2="924" gradientUnits="userSpaceOnUse">\n'
        f'    <stop offset="0%" stop-color="{tile_start}"/><stop offset="100%" stop-color="{tile_end}"/>\n'
        '  </linearGradient></defs>\n'
        f'  <path d="{_SQUIRCLE_1024_HIG}" fill="url(#bg)"/>\n'
        f'  <g transform="translate(240 240) scale(2.125)">\n{inner}\n  </g>\n'
        "</svg>\n"
    )


def _render_svg_to_png(svg_path: Path, out_path: Path, size: int) -> str:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    for name, build_cmd in (
        ("rsvg-convert", lambda exe: [exe, "-w", str(size), "-h", str(size), str(svg_path), "-o", str(out_path)]),
        ("inkscape", lambda exe: [exe, str(svg_path), "--export-type=png", f"--export-width={size}", f"--export-height={size}", f"--export-filename={out_path}"]),
    ):
        exe = shutil.which(name)
        if exe:
            subprocess.run(build_cmd(exe), check=True)
            return name
    raise RuntimeError("未找到矢量光栅化工具 rsvg-convert 或 inkscape。\nmacOS 可执行：brew install librsvg")


def render_variant(variant: str, out_path: Path, size: int = SIZE) -> None:
    src = VARIANT_SVGS[variant]
    if not src.is_file():
        raise FileNotFoundError(f"找不到品牌矢量源文件：{src}")
    if variant == "magpie":
        with tempfile.TemporaryDirectory(prefix="trove_icon_") as tmp:
            tmp_svg = Path(tmp) / "magpie-hig.svg"
            tmp_svg.write_text(_wrap_symbol_in_hig_tile(src, "#EF6A45", "#D9492D", "#FAFBFD"), encoding="utf-8")
            backend = _render_svg_to_png(tmp_svg, out_path, size)
    else:
        backend = _render_svg_to_png(src, out_path, size)
    print(f"写出 {out_path}（{size}×{size}，variant={variant}，via {backend}）")


def render_extension_icons(variant: str = "f1") -> None:
    """将 HIG 矢量源裁去 9.8% 外边距（viewBox 100 100 824 824），输出浏览器扩展满幅图标。"""
    src = VARIANT_SVGS[variant]
    if not src.is_file():
        raise FileNotFoundError(f"找不到品牌矢量源文件：{src}")
    raw = src.read_text(encoding="utf-8")
    cropped = re.sub(r'viewBox="0 0 1024 1024"', 'viewBox="100 100 824 824"', raw, count=1)
    with tempfile.TemporaryDirectory(prefix="trove_ext_icon_") as tmp:
        tmp_svg = Path(tmp) / "ext-icon.svg"
        tmp_svg.write_text(cropped, encoding="utf-8")
        for sz in (16, 48, 128):
            out = EXT_ICONS_DIR / f"icon-{sz}.png"
            backend = _render_svg_to_png(tmp_svg, out, sz)
            print(f"写出 {out}（{sz}×{sz}，extension/{variant}，via {backend}）")


def main() -> int:
    ap = argparse.ArgumentParser(description="从 assets/brand/ 渲染 Trove macOS 应用图标 PNG")
    ap.add_argument("--variant", choices=tuple(VARIANT_SVGS), default="f1", help="图标变体：f1 / f3 / mono / magpie")
    ap.add_argument("--out", default=str(DEFAULT_OUT), help="输出 PNG 路径")
    ap.add_argument("--size", type=int, default=SIZE, help="输出边长像素（默认 1024）")
    ap.add_argument("--all", action="store_true", help="同时生成默认 icon.png (f1)、深色 icon-dark.png (f3) 与扩展图标")
    a = ap.parse_args()
    try:
        if a.all:
            render_variant("f1", DEFAULT_OUT, a.size)
            render_variant("f3", DEFAULT_DARK_OUT, a.size)
            render_extension_icons("f1")
        else:
            render_variant(a.variant, Path(a.out), a.size)
    except (FileNotFoundError, RuntimeError, subprocess.CalledProcessError) as exc:
        print(f"错误：{exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
