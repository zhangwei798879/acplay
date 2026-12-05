#!/usr/bin/env python3
"""生成 App/Shared/Resources/Localizable.xcstrings 和 InfoPlist.xcstrings。

用法（在仓库根目录）：先编译一次 App（生成 .stringsdata），再运行
    python3 -I Tools/i18n/build_catalog.py
会检查：代码里出现但没翻译的键、翻译里占位符与原文不一致的键。有问题时退出码为 1。
"""
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from translations import T, INFO_PLIST  # noqa: E402

LANGS = ["en", "es-MX", "fr"]
PLACEHOLDER = re.compile(r"%(?:\d+\$)?[-+ #0]*\d*(?:\.\d+)?(?:ll|l|h)?[@dDuUxXoOfeEgGcCsSaAp%]")


def placeholders(s):
    # 去掉序号后比较类型和数量（允许 %1$@ 这类调整顺序）
    return sorted(re.sub(r"\d+\$", "", p) for p in PLACEHOLDER.findall(s))


def code_keys():
    keys = set()
    pattern = os.path.join(ROOT, "build/DerivedData/Build/Intermediates.noindex/AnyPlay.build/*/AnyPlay-*.build/Objects-normal/*/*.stringsdata")
    for f in glob.glob(pattern):
        for entries in json.load(open(f)).get("tables", {}).values():
            keys.update(e["key"] for e in entries)
    return keys


def unit(value):
    return {"stringUnit": {"state": "translated", "value": value}}


def main():
    problems = []
    keys = code_keys()
    if not keys:
        problems.append("没找到 .stringsdata：先编译一次 App")
    for k in sorted(keys - T.keys()):
        problems.append(f"缺翻译：{k}")
    for k, vals in T.items():
        for lang, v in zip(LANGS, vals):
            if placeholders(k) != placeholders(v):
                problems.append(f"占位符不一致 [{lang}]：{k} → {v}")

    strings = {}
    for k in sorted(T):
        if keys and k not in keys:
            continue  # 代码里已删除的文字不进目录
        loc = {lang: unit(v) for lang, v in zip(LANGS, T[k])}
        loc["zh-Hans"] = unit(k)
        strings[k] = {"extractionState": "manual", "localizations": loc}
    catalog = {"sourceLanguage": "en", "strings": strings, "version": "1.0"}
    out = os.path.join(ROOT, "App/Shared/Resources/Localizable.xcstrings")
    with open(out, "w") as f:
        json.dump(catalog, f, ensure_ascii=False, indent=2, sort_keys=True)

    info = {"sourceLanguage": "en", "version": "1.0", "strings": {
        k: {"extractionState": "manual", "localizations": {lang: unit(v) for lang, v in vals.items()}}
        for k, vals in INFO_PLIST.items()}}
    with open(os.path.join(ROOT, "App/Shared/Resources/InfoPlist.xcstrings"), "w") as f:
        json.dump(info, f, ensure_ascii=False, indent=2, sort_keys=True)

    print(f"{len(strings)} 条文字，{len(LANGS) + 1} 种语言")
    for p in problems:
        print(p)
    sys.exit(1 if problems else 0)


main()
