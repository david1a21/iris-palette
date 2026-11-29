#!/usr/bin/env bash
# Iris 调色盘 · 一键发布工具
# 用法：./deploy/iris.sh [site|release|beacon|check|all|help]
# 凭证：~/.github_token（GitHub）、~/.cf_token + ~/.cf_account（Cloudflare）
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CMD="${1:-help}"

case "$CMD" in
  site)    exec bash "$HERE/site.sh"    "${@:2}" ;;
  release) exec bash "$HERE/release.sh" "${@:2}" ;;
  beacon)  exec bash "$HERE/beacon.sh"  "${@:2}" ;;
  check)   exec bash "$HERE/check.sh"   "${@:2}" ;;
  all)
    bash "$HERE/site.sh"    || exit 1
    bash "$HERE/release.sh" || exit 1
    bash "$HERE/check.sh"
    ;;
  help|--help|-h|"")
    cat <<'TXT'
Iris 一键发布

  ./deploy/iris.sh site      官网：打包站点目录 → 部署 iris-official（带 /download 直链）
  ./deploy/iris.sh release   把 pkgs/ 里的安装包上传到 GitHub Release（同名自动替换）
  ./deploy/iris.sh beacon    部署自测采集服务 iris-beacon
  ./deploy/iris.sh check     线上自检：首页文案、直链字节、sha256、Release 资产
  ./deploy/iris.sh all       site → release → check

约定
  站点源       /home/user/iris-release/site-dist
  安装包源     /home/user/iris-release/pkgs
  站点项目     iris-official  （官网，别和 irisplus 网页版混淆）
  发布 tag     v2.0.0（可用 TAG=v2.1.0 覆盖）

环境变量覆盖
  SITE_SRC  PKG_DIR  CF_PROJECT  REPO  TAG
TXT
    ;;
  *) echo "未知子命令：$CMD（试 ./deploy/iris.sh help）" >&2; exit 2 ;;
esac
