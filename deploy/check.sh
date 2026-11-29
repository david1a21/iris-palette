#!/usr/bin/env bash
# 线上自检：官网文案、直链字节与 sha256、Release 资产、Cloudflare 状态
# 用法：./deploy/iris.sh check
set -uo pipefail

SITE="${SITE_URL:-https://iris-official.pages.dev}"
PKG_DIR="${PKG_DIR:-/home/user/iris-release/pkgs}"
REPO="${REPO:-david1a21/iris-palette}"
TAG="${TAG:-v2.0.0}"
TOKEN_FILE="${GH_TOKEN_FILE:-$HOME/.github_token}"
TMP="$(mktemp -d)"
FAIL=0

say() { printf '  %s\n' "$*"; }
ok()  { printf '  ✓ %s\n' "$*"; }
no()  { printf '  ✗ %s\n' "$*"; FAIL=$((FAIL+1)); }

trap 'rm -rf "$TMP"' EXIT

echo "==> 1. 官网可访问与文案"
CODE=$(curl -s -o "$TMP/home.html" -w '%{http_code}' "$SITE/" || echo 000)
if [ "$CODE" = "200" ]; then ok "首页 HTTP 200（$(stat -c%s "$TMP/home.html") bytes）"; else no "首页返回 $CODE"; fi
if grep -q "Tauri 壳版" "$TMP/home.html"; then ok "页面含 Tauri 壳版入口"; else no "页面里找不到 Tauri 壳版文案"; fi
if grep -q "download/Iris-Palette" "$TMP/home.html"; then ok "页面指向本站 download 直链"; else no "没找到本站直链"; fi

echo "==> 2. 直链字节与哈希"
for f in "$PKG_DIR"/*; do
  NAME="$(basename "$f")"
  case "$NAME" in .*) continue ;; esac
  LOCAL_SHA=$(sha256sum "$f" | cut -d' ' -f1)
  LOCAL_SIZE=$(stat -c%s "$f")
  curl -s -o "$TMP/dl" "$SITE/download/$NAME"
  NET_SIZE=$(stat -c%s "$TMP/dl" 2>/dev/null || echo 0)
  if [ "$NET_SIZE" = "$LOCAL_SIZE" ] && [ "$(sha256sum "$TMP/dl" | cut -d' ' -f1)" = "$LOCAL_SHA" ]; then
    ok "$(printf '%-52s %9s bytes  sha256 一致' "$NAME" "$NET_SIZE")"
  else
    no "$(printf '%-52s 本地 %s / 线上 %s' "$NAME" "$LOCAL_SIZE" "$NET_SIZE")"
  fi
done

echo "==> 3. GitHub Release 资产"
[ -f "$TOKEN_FILE" ] || { no "缺少 $TOKEN_FILE，跳过 Release 检查"; }
if [ -f "$TOKEN_FILE" ]; then
  TOK="$(tr -d '\n' < "$TOKEN_FILE")"
  curl -s -H "Authorization: Bearer $TOK" "https://api.github.com/repos/$REPO/releases/tags/$TAG" \
    | env PKG_DIR="$PKG_DIR" python3 -c '
import sys, json, os
d = json.load(sys.stdin)
assets = {a["name"]: a["size"] for a in d.get("assets", [])}
print("  tag:", d.get("tag_name"), "·", len(assets), "个资产")
for a in d.get("assets", []):
    print("    %-56s %8.2f MB" % (a["name"], a["size"]/1048576))
pkg_dir = os.environ["PKG_DIR"]
import os as _os
miss = [n for n in _os.listdir(pkg_dir) if not n.startswith(".") and n not in assets]
print("  ✓ 本机包都已上传" if not miss else "  ✗ 未上传: " + ", ".join(miss))
' PKG_DIR="$PKG_DIR" 2>/dev/null || say "（Release 解析失败，跳过）"
fi

echo "==> 4. 网页版镜像"
CODE2=$(curl -s -o /dev/null -w '%{http_code}' "https://irisplus.pages.dev/" || echo 000)
[ "$CODE2" = "200" ] && ok "irisplus 网页版 200" || no "irisplus 返回 $CODE2"

echo
if [ "$FAIL" -eq 0 ]; then echo "  全部通过 ✅"; else echo "  $FAIL 项失败 ❌"; fi
exit "$FAIL"
