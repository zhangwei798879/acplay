#!/bin/bash
# 生成 App 内"开源许可"页用的 App/Shared/Resources/Licenses.txt。
# 依赖 ChiakiCore/build-apple.sh 构建过（第三方源码在 build/ 下）。升级依赖后重新运行。
set -euo pipefail
cd "$(dirname "$0")/../.."
out=App/Shared/Resources/Licenses.txt
find_one() { find build ChiakiCore -path "*$1" -not -path "*/DerivedData/*" 2>/dev/null | head -1; }
{
  echo "ACPlay is free software licensed under the GNU Affero General Public License v3.0 (AGPL-3.0-only),"
  echo "because it includes chiaki-ng. Source code: see the About screen."
  echo
  for entry in \
    "chiaki-ng|ChiakiCore/chiaki-ng/COPYING" \
    "Opus 1.5.2|$(find_one 'opus-1.5.2/COPYING')" \
    "libevent 2.1.12|$(find_one 'libevent-2.1.12-stable/LICENSE')" \
    "Mbed TLS 2.28|$(find_one 'mbedtls-src/LICENSE')" \
    "json-c|$(find_one 'json-c-src/COPYING')" \
    "miniupnpc|$(find_one 'miniupnpc-src/LICENSE')" \
    "curl|ChiakiCore/chiaki-ng/third-party/curl/COPYING" \
    "nanopb|ChiakiCore/chiaki-ng/third-party/nanopb/LICENSE.txt" \
    "Jerasure|ChiakiCore/chiaki-ng/third-party/jerasure/COPYING" \
    "GF-Complete|ChiakiCore/chiaki-ng/third-party/gf-complete/COPYING"; do
    name=${entry%%|*}; file=${entry#*|}
    [ -f "$file" ] || { echo "missing license for $name" >&2; exit 1; }
    echo "======================================================================"
    echo "$name"
    echo "======================================================================"
    cat "$file"
    echo
  done
  cat Tools/licenses/backgrounds.txt   # 首页内置背景的署名（CC BY，Design/backgrounds/SOURCES.md）
} > "$out"
echo "wrote $out ($(wc -c < "$out") bytes)"
