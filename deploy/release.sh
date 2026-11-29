#!/usr/bin/env bash
# 把 pkgs/ 里的安装包上传到 GitHub Release；同名资产先删再传，保证线上永远是最新一份
# 用法：./deploy/iris.sh release        默认 tag v2.0.0
#       TAG=v2.1.0 ./deploy/iris.sh release
#       DRY=1 ./deploy/iris.sh release  只打印将要上传什么
set -euo pipefail

REPO="${REPO:-david1a21/iris-palette}"
TAG="${TAG:-v2.0.0}"
PKG_DIR="${PKG_DIR:-/home/user/iris-release/pkgs}"
TOKEN_FILE="${GH_TOKEN_FILE:-$HOME/.github_token}"
API="https://api.github.com/repos/$REPO"

die() { echo "  ✗ $*" >&2; exit 1; }
[ -f "$TOKEN_FILE" ] || die "缺少 GitHub 令牌 $TOKEN_FILE"
TOK="$(tr -d '\n' < "$TOKEN_FILE")"

shopt -s nullglob
FILES=( "$PKG_DIR"/* )
shopt -u nullglob
[ "${#FILES[@]}" -gt 0 ] || die "pkgs 目录 $PKG_DIR 是空的"

echo "==> 目标：$REPO @ $TAG"
REL=$(curl -s -H "Authorization: Bearer $TOK" "$API/releases/tags/$TAG")
RID=$(echo "$REL" | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("id",""))' 2>/dev/null || echo "")
[ -n "$RID" ] || die "找不到 tag $TAG 对应的 Release"

UP=$(echo "$REL" | python3 -c 'import sys,json;print(json.load(sys.stdin)["upload_url"].split("{")[0])')
EXIST=$(curl -s -H "Authorization: Bearer $TOK" "$API/releases/$RID/assets?per_page=100")

for f in "${FILES[@]}"; do
  NAME="$(basename "$f")"
  case "$NAME" in .*) continue ;; esac
  SIZE=$(stat -c%s "$f")
  printf '  上传 %-54s %9s bytes\n' "$NAME" "$SIZE"
  if [ "${DRY:-0}" = "1" ]; then continue; fi

  AID=$(echo "$EXIST" | NAME="$NAME" python3 -c '
import sys, json, os
name = os.environ["NAME"]
d = json.load(sys.stdin)
assets = d if isinstance(d, list) else d.get("assets", [])
for a in assets:
    if a.get("name") == name:
        print(a["id"]); break
' 2>/dev/null || true)

  if [ -n "${AID:-}" ]; then
    curl -s -X DELETE -H "Authorization: Bearer $TOK" "$API/releases/assets/$AID" >/dev/null
    echo "    · 已移除旧同名资产 #$AID"
  fi

  RESP=$(curl -s -X POST -H "Authorization: Bearer $TOK" \
         -H "Content-Type: application/octet-stream" \
         --data-binary @"$f" "$UP?name=$NAME")
  echo "$RESP" | python3 -c '
import sys, json
d = json.load(sys.stdin)
if d.get("state") == "uploaded":
    print("    ✓ 完成:", d["name"], d["size"], "bytes")
    print("      ", d["browser_download_url"])
else:
    print("    ✗ 失败:", d.get("message", d)[:120])
    sys.exit(1)
' || exit 1
done

echo "==> Release 资产现状"
curl -s -H "Authorization: Bearer $TOK" "$API/releases/$RID/assets?per_page=100" | python3 -c '
import sys, json
d = json.load(sys.stdin)
assets = d if isinstance(d, list) else d.get("assets", [])
for a in assets:
    print("  %-56s %8.2f MB  %d 次下载" % (a["name"], a["size"]/1048576, a["download_count"]))
'
