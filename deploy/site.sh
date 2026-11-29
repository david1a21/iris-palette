#!/usr/bin/env bash
# 官网一键部署：把站点目录 + /download 安装包整理成完整快照，推到 Cloudflare Pages
#   - 部署前强制做引用一致性检查：页面里出现的 download/xxx 必须真实存在，否则直链会 404
#   - Cloudflare Pages 每次部署是完整快照，漏带文件会把线上直链打空，所以这里不图省事
set -euo pipefail

SITE_SRC="${SITE_SRC:-/home/user/iris-release/site-dist}"
PKG_DIR="${PKG_DIR:-/home/user/iris-release/pkgs}"
PROJECT="${CF_PROJECT:-iris-official}"
OUT="${BUILD_DIR:-/tmp/iris-site-build}"
WRANGLER="${WRANGLER:-/home/user/.npm-global/bin/wrangler}"
TOKEN_FILE="${CF_TOKEN_FILE:-$HOME/.cf_token}"
ACCT_FILE="${CF_ACCT_FILE:-$HOME/.cf_account}"

die() { echo "  ✗ $*" >&2; exit 1; }

[ -f "$SITE_SRC/index.html" ] || die "找不到 $SITE_SRC/index.html"
[ -x "$WRANGLER" ] || die "找不到 wrangler：$WRANGLER"
[ -f "$TOKEN_FILE" ] || die "缺少 Cloudflare 令牌 $TOKEN_FILE"
[ -f "$ACCT_FILE" ] || die "缺少 Account ID $ACCT_FILE"

echo "==> 组装站点 $OUT → 项目 $PROJECT"
rm -rf "$OUT"; mkdir -p "$OUT/download"
cp "$SITE_SRC/index.html" "$SITE_SRC/about.html" "$SITE_SRC/_headers" "$OUT/"
for f in apple-touch-icon.png favicon-32.png icon-192.png icon-512.png; do
  [ -f "$SITE_SRC/$f" ] && cp "$SITE_SRC/$f" "$OUT/"
done

# 安装包：只带 pkgs 里的真实文件，忽略隐藏文件
shopt -s nullglob
PKGS=( "$PKG_DIR"/* )
for f in "${PKGS[@]}"; do
  case "$(basename "$f")" in .*) continue ;; esac
  [ -f "$f" ] && cp "$f" "$OUT/download/"
done
shopt -u nullglob
COUNT=$(ls -1 "$OUT/download" | wc -l | tr -d ' ')
[ "$COUNT" -gt 0 ] || die "pkgs 目录里没有可发布的安装包"

echo "==> 引用一致性检查（页面上出现的相对直链必须存在）"
REFS=$(grep -oE '(href|data-gh)="download/[^"]+"' "$SITE_SRC/index.html" \
       | sed -E 's/^[a-z-]+="//; s/"$//' | sort -u)
MISSING=0
while IFS= read -r r; do
  [ -z "$r" ] && continue
  if [ ! -f "$OUT/$r" ]; then
    echo "  ✗ 页面引用了不存在的文件：$r"
    MISSING=$((MISSING+1))
  fi
done <<< "$REFS"
[ "$MISSING" -eq 0 ] || die "有 $MISSING 个直链没有对应文件，已中止部署"

echo "==> 待发布内容"
printf '  %-56s %10s bytes\n' "$(basename "$OUT/index.html")" "$(stat -c%s "$OUT/index.html")"
for f in "$OUT"/download/*; do
  printf '  %-56s %10s bytes\n' "$(basename "$f")" "$(stat -c%s "$f")"
done

export CLOUDFLARE_API_TOKEN="$(tr -d '\n' < "$TOKEN_FILE")"
export CLOUDFLARE_ACCOUNT_ID="$(tr -d '\n' < "$ACCT_FILE")"

echo "==> 部署"
"$WRANGLER" pages deploy "$OUT" --project-name="$PROJECT" --branch=main --commit-dirty=true 2>&1 \
  | grep -E "Uploading|Success|Deployment complete|Error|error" | sed 's/^/  /'

echo "==> 完成：https://${PROJECT}.pages.dev"
echo "    直链校验请跑 ./deploy/iris.sh check"
