#!/usr/bin/env bash
# 公式 Lua 5.4.9 (MIT) の C ソースを Vendor/CLua/src へ取得・展開する。
# Vendor/ は Git にコミットしない (Vendor/CRubberBand と同じ運用)。GitHub Actions がこのスクリプトを呼ぶ。
#
# iOS SDK ではコンパイルできない / サンドボックス外に触れるファイルは、ここで削除してビルド対象から外す:
#   lua.c luac.c (コマンドライン本体) / loslib.c (system() を呼ぶので iOS SDK でエラーになる) / liolib.c / loadlib.c / ldblib.c / linit.c
# 代わりに Sources/Plugins/CLua/LuaSandboxLibs.c が、安全な標準ライブラリを提供する。
set -euo pipefail

LUA_VERSION="5.4.9"
LUA_URL="https://www.lua.org/ftp/lua-${LUA_VERSION}.tar.gz"
LUA_SHA256="2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6"
DEST="Vendor/CLua"
TMP_DIR="/tmp/lua-${LUA_VERSION}-fetch"

if [ -f "${DEST}/src/lua.h" ] && grep -q "LUA_VERSION_RELEASE.*\"9\"" "${DEST}/src/lua.h"; then
  echo "Vendor/CLua (${LUA_VERSION}) already present."
  exit 0
fi

rm -rf "${TMP_DIR}" "${DEST}"
mkdir -p "${TMP_DIR}" "${DEST}/src"

curl -fsSL "${LUA_URL}" -o "${TMP_DIR}/lua.tar.gz"
if command -v shasum >/dev/null 2>&1; then
  ACTUAL="$(shasum -a 256 "${TMP_DIR}/lua.tar.gz" | awk '{print $1}')"
else
  ACTUAL="$(sha256sum "${TMP_DIR}/lua.tar.gz" | awk '{print $1}')"
fi
if [ "${ACTUAL}" != "${LUA_SHA256}" ]; then
  echo "error: SHA-256 mismatch for lua-${LUA_VERSION}.tar.gz" >&2
  echo "  expected: ${LUA_SHA256}" >&2
  echo "  actual:   ${ACTUAL}" >&2
  exit 1
fi

tar -xzf "${TMP_DIR}/lua.tar.gz" -C "${TMP_DIR}"
SRC_DIR="${TMP_DIR}/lua-${LUA_VERSION}/src"

cp "${SRC_DIR}"/*.c "${SRC_DIR}"/*.h "${DEST}/src/"
# iOS 非対応 (system() 使用の loslib.c) および不要・サンドボックス外ファイルを除外
rm -f \
  "${DEST}/src/lua.c" \
  "${DEST}/src/luac.c" \
  "${DEST}/src/loslib.c" \
  "${DEST}/src/liolib.c" \
  "${DEST}/src/loadlib.c" \
  "${DEST}/src/ldblib.c" \
  "${DEST}/src/linit.c"

# MIT ライセンス表記を保存
awk '/Copyright \(C\)/,0' "${TMP_DIR}/lua-${LUA_VERSION}/README" > "${DEST}/LICENSE" || true
rm -rf "${TMP_DIR}"
echo "Prepared ${DEST}/src ($(ls -1 "${DEST}/src"/*.c | wc -l | tr -d ' ') C files)."
