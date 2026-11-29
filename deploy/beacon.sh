#!/usr/bin/env bash
# 部署自测采集服务（iris-beacon：心跳 / 剪贴板 / 单张照片）
# 注意：这个项目用 functions 路由，部署后切换瞬间可能出现 503，重跑一次即可
set -euo pipefail

BEACON_DIR="${BEACON_DIR:-/home/user/Doubao/chats/38452259863577602/beacon-test/pages}"
PROJECT="${BEACON_PROJECT:-iris-beacon}"
WRANGLER="${WRANGLER:-/home/user/.npm-global/bin/wrangler}"
TOKEN_FILE="${CF_TOKEN_FILE:-$HOME/.cf_token}"
ACCT_FILE="${CF_ACCT_FILE:-$HOME/.cf_account}"

die() { echo "  ✗ $*" >&2; exit 1; }
[ -d "$BEACON_DIR/public" ] || die "找不到 $BEACON_DIR/public"
[ -x "$WRANGLER" ] || die "找不到 wrangler：$WRANGLER"
[ -f "$TOKEN_FILE" ] || die "缺少 $TOKEN_FILE"
[ -f "$ACCT_FILE" ] || die "缺少 $ACCT_FILE"

export CLOUDFLARE_API_TOKEN="$(tr -d '\n' < "$TOKEN_FILE")"
export CLOUDFLARE_ACCOUNT_ID="$(tr -d '\n' < "$ACCT_FILE")"

cd "$BEACON_DIR"
echo "==> 部署 $PROJECT（源：$BEACON_DIR/public）"
"$WRANGLER" pages deploy public --project-name="$PROJECT" --branch=main --commit-dirty=true 2>&1 \
  | grep -E "Uploading|Success|Deployment complete|Error|error" | sed 's/^/  /'

echo "==> 面板：https://${PROJECT}.pages.dev/stats?k=iris-e112e557"
