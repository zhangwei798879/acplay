#!/usr/bin/env python3
"""生成 ACPlay 三个平台的 App 图标和强调色（Logo ②：C 环 + 播放键，11-11 用户选定）。

图形以本文件里的 SVG 为准，界面里的 LogoMark（App/Shared/UI/Theme.swift）照同一组坐标画。
依赖：rsvg-convert（brew install librsvg）。用法：python3 Tools/icons/make-icons.py
输出：App/iOS/Assets.xcassets、App/macOS/Assets.xcassets、App/tvOS/Assets.xcassets（覆盖重写），
      Android/app/src/main/res 下的启动图标和电视横幅，
      以及 Design/logo/ACPlay-icon.svg / .png 方便查看。
"""
import json
import os
import shutil
import subprocess
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))

DEFS = """
<defs>
  <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
    <stop offset="0" stop-color="#7A4BFF"/><stop offset=".55" stop-color="#3A5BFF"/><stop offset="1" stop-color="#18B6E8"/>
  </linearGradient>
  <linearGradient id="hi" x1="0" y1="0" x2="0" y2="1">
    <stop offset="0" stop-color="#fff" stop-opacity=".35"/><stop offset=".5" stop-color="#fff" stop-opacity="0"/>
  </linearGradient>
  <linearGradient id="ring" x1="0" y1="0" x2="1" y2="1">
    <stop offset="0" stop-color="#B9F3FF"/><stop offset="1" stop-color="#FFFFFF"/>
  </linearGradient>
  <filter id="shadow" x="-20%" y="-20%" width="140%" height="140%">
    <feDropShadow dx="0" dy="10" stdDeviation="14" flood-color="#000" flood-opacity=".35"/>
  </filter>
</defs>"""

# 1024 画布上的前景：开口圆环（缺口朝右）+ 播放三角 + 缺口处的圆点
MARK = """
<path d="M760 330 A300 300 0 1 0 760 694" fill="none" stroke="url(#ring)" stroke-width="84" stroke-linecap="round"/>
<path d="M440 370 L440 654 L676 512 Z" fill="#fff" stroke="#fff" stroke-width="44" stroke-linejoin="round"/>
<circle cx="800" cy="512" r="40" fill="#fff"/>"""

BACK = '<rect width="1024" height="1024" fill="url(#bg)"/><rect width="1024" height="1024" fill="url(#hi)"/>'


def svg(w, h, body):
    return f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}">{DEFS}{body}</svg>'


def render(svg_text, out, w, h):
    with tempfile.NamedTemporaryFile("w", suffix=".svg", delete=False) as f:
        f.write(svg_text)
        name = f.name
    os.makedirs(os.path.dirname(out), exist_ok=True)
    subprocess.run(["rsvg-convert", "-w", str(w), "-h", str(h), "-o", out, name], check=True)
    os.unlink(name)


def write_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")


INFO = {"author": "xcode", "version": 1}


def fresh(catalog):
    if os.path.exists(catalog):
        shutil.rmtree(catalog)
    write_json(os.path.join(catalog, "Contents.json"), {"info": INFO})
    # 强调色：按钮、开关、分段选择器统一用这个（与 Theme.accent 同值 #6B7BFF）
    write_json(os.path.join(catalog, "AccentColor.colorset", "Contents.json"), {"colors": [{"idiom": "universal", "color": {
        "color-space": "srgb", "components": {"red": "0x6B", "green": "0x7B", "blue": "0xFF", "alpha": "1.000"}}}],
        "info": INFO})


# 全尺寸方形图标（iOS 由系统裁圆角）
SQUARE = svg(1024, 1024, BACK + MARK)
# macOS 图标自带圆角和留白（824 主体 + 阴影）
MAC = svg(1024, 1024, f'<g filter="url(#shadow)"><g transform="translate(100 100) scale(0.8046875)">'
                      f'<clipPath id="c"><rect width="1024" height="1024" rx="228"/></clipPath>'
                      f'<g clip-path="url(#c)">{BACK}{MARK}</g></g></g>')


def ios():
    cat = os.path.join(ROOT, "App/iOS/Assets.xcassets")
    fresh(cat)
    s = os.path.join(cat, "AppIcon.appiconset")
    render(SQUARE, os.path.join(s, "icon-1024.png"), 1024, 1024)
    write_json(os.path.join(s, "Contents.json"), {"images": [
        {"filename": "icon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}], "info": INFO})


def macos():
    cat = os.path.join(ROOT, "App/macOS/Assets.xcassets")
    fresh(cat)
    s = os.path.join(cat, "AppIcon.appiconset")
    images = []
    for pt in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            px = pt * scale
            name = f"icon-{pt}@{scale}x.png"
            render(MAC, os.path.join(s, name), px, px)
            images.append({"filename": name, "idiom": "mac", "scale": f"{scale}x", "size": f"{pt}x{pt}"})
    write_json(os.path.join(s, "Contents.json"), {"images": images, "info": INFO})


def tv_layer_svgs(w, h):
    """tvOS 分层图标：背景是渐变，前景（圆环 + 三角）单独一层，遥控器轻扫时有视差"""
    back = svg(w, h, f'<rect width="{w}" height="{h}" fill="url(#bg)"/><rect width="{w}" height="{h}" fill="url(#hi)"/>')
    k = h * 0.78 / 1024            # 前景高度占 78%，留出系统放大时的安全边距
    tx, ty = (w - 1024 * k) / 2, (h - 1024 * k) / 2
    front = svg(w, h, f'<g transform="translate({tx} {ty}) scale({k})">{MARK}</g>')
    return back, front


def tvos():
    cat = os.path.join(ROOT, "App/tvOS/Assets.xcassets")
    fresh(cat)
    brand = os.path.join(cat, "App Icon & Top Shelf Image.brandassets")
    write_json(os.path.join(brand, "Contents.json"), {"assets": [
        {"filename": "App Icon - App Store.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"},
        {"filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"},
        {"filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"},
        {"filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"},
    ], "info": INFO})

    def stack(name, w, h, scales, idiom):
        d = os.path.join(brand, name)
        write_json(os.path.join(d, "Contents.json"), {"info": INFO, "layers": [
            {"filename": "Front.imagestacklayer"}, {"filename": "Back.imagestacklayer"}]})
        back, front = tv_layer_svgs(w, h)
        for layer, art in (("Front", front), ("Back", back)):
            ld = os.path.join(d, f"{layer}.imagestacklayer")
            write_json(os.path.join(ld, "Contents.json"), {"info": INFO})
            images = []
            for scale in scales:
                file = f"{layer.lower()}@{scale}x.png"
                render(art, os.path.join(ld, "Content.imageset", file), w * scale, h * scale)
                images.append({"filename": file, "idiom": idiom, "scale": f"{scale}x"})
            write_json(os.path.join(ld, "Content.imageset", "Contents.json"), {"images": images, "info": INFO})

    stack("App Icon.imagestack", 400, 240, (1, 2), "tv")
    stack("App Icon - App Store.imagestack", 1280, 768, (1,), "tv-marketing")

    def shelf(name, w, h):
        d = os.path.join(brand, name)
        art = shelf_svg(w, h)
        images = []
        for scale in (1, 2):
            file = f"shelf@{scale}x.png"
            render(art, os.path.join(d, file), w * scale, h * scale)
            images.append({"filename": file, "idiom": "tv", "scale": f"{scale}x"})
        write_json(os.path.join(d, "Contents.json"), {"images": images, "info": INFO})

    shelf("Top Shelf Image.imageset", 1920, 720)
    shelf("Top Shelf Image Wide.imageset", 2320, 720)


def android():
    """安卓：8.0 起用自适应图标（前景 + 背景两层，系统裁形状），更老的系统用圆角方块；
    电视盒子另要 320×180 的横幅（xhdpi），横幅里必须带文字"""
    res = os.path.join(ROOT, "Android/app/src/main/res")
    densities = {"mdpi": 1, "hdpi": 1.5, "xhdpi": 2, "xxhdpi": 3, "xxxhdpi": 4}
    # 自适应图标画布 108dp，系统只保证中间 72dp 可见：把 1024 的标志画布缩到 72dp 放在正中
    k = 72 / 1024
    fg = svg(108, 108, f'<g transform="translate(18 18) scale({k})">{MARK}</g>')
    bg = svg(108, 108, '<rect width="108" height="108" fill="url(#bg)"/><rect width="108" height="108" fill="url(#hi)"/>')
    legacy = svg(1024, 1024, f'<g transform="translate(48 48) scale(0.90625)"><clipPath id="c"><rect width="1024" height="1024" rx="228"/></clipPath>'
                             f'<g clip-path="url(#c)">{BACK}{MARK}</g></g>')
    for name, scale in densities.items():
        d = os.path.join(res, f"mipmap-{name}")
        render(fg, os.path.join(d, "ic_launcher_foreground.png"), round(108 * scale), round(108 * scale))
        render(bg, os.path.join(d, "ic_launcher_background.png"), round(108 * scale), round(108 * scale))
        render(legacy, os.path.join(d, "ic_launcher.png"), round(48 * scale), round(48 * scale))
    adaptive = os.path.join(res, "mipmap-anydpi-v26", "ic_launcher.xml")
    os.makedirs(os.path.dirname(adaptive), exist_ok=True)
    with open(adaptive, "w") as f:
        f.write('<?xml version="1.0" encoding="utf-8"?>\n'
                '<!-- 由 Tools/icons/make-icons.py 生成 -->\n'
                '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
                '    <background android:drawable="@mipmap/ic_launcher_background" />\n'
                '    <foreground android:drawable="@mipmap/ic_launcher_foreground" />\n'
                '</adaptive-icon>\n')
    render(shelf_svg(320, 180), os.path.join(res, "drawable-xhdpi", "banner.png"), 320, 180)


def shelf_svg(w, h):
    """标志 + "ACPlay" 字样居中的横幅；tvOS 顶部横幅和安卓电视横幅共用"""
    m = h * 0.42                    # 标志边长
    fs = h * 0.2                    # 字号
    text_w = fs * 0.6 * 6           # "ACPlay" 约 6 个字宽
    gap = h * 0.06
    x0 = (w - (m + gap + text_w)) / 2
    k = m / 1024
    mark = (f'<g transform="translate({x0} {(h - m) / 2}) scale({k})">'
            f'<rect width="1024" height="1024" rx="228" fill="#fff" fill-opacity=".14"/>{MARK}</g>')
    text = (f'<text x="{x0 + m + gap}" y="{h / 2 + fs * 0.36}" font-family="Helvetica Neue, Helvetica, Arial"'
            f' font-weight="700" font-size="{fs}" fill="#fff">ACPlay</text>')
    return svg(w, h, f'<rect width="{w}" height="{h}" fill="url(#bg)"/><rect width="{w}" height="{h}" fill="url(#hi)"/>{mark}{text}')


def preview():
    rounded = svg(1024, 1024, f'<clipPath id="c"><rect width="1024" height="1024" rx="228"/></clipPath>'
                              f'<g clip-path="url(#c)">{BACK}{MARK}</g>')
    path = os.path.join(ROOT, "Design/logo/ACPlay-icon.svg")
    with open(path, "w") as f:
        f.write(rounded)
    render(rounded, os.path.join(ROOT, "Design/logo/ACPlay-icon.png"), 1024, 1024)


if __name__ == "__main__":
    ios()
    macos()
    tvos()
    android()
    preview()
    print("done")
