# Iris 发布脚本

一条命令发一版，不用记命令、也不用记上次是怎么传的。

```bash
./deploy/iris.sh site      # 官网：整理站点快照 → 部署 iris-official
./deploy/iris.sh release   # 安装包：上传 GitHub Release（同名自动替换）
./deploy/iris.sh beacon    # 自测采集服务：部署 iris-beacon
./deploy/iris.sh check     # 线上自检：文案 / 直链字节 / sha256 / Release 资产
./deploy/iris.sh all       # site → release → check
```

## 目录约定

| 用途 | 路径 | 说明 |
| --- | --- | --- |
| 站点源 | `/home/user/iris-release/site-dist` | `index.html` `about.html` `_headers` 和图标 |
| 安装包源 | `/home/user/iris-release/pkgs` | 放什么就发什么，文件名用 ASCII |
| 官网项目 | `iris-official` | **不是** `irisplus`（那个是网页版 App） |
| 采集项目 | `iris-beacon` | |
| Release | `david1a21/iris-palette` @ `v2.0.0` | 用 `TAG=` 覆盖 |

## 凭证（都不进仓库）

- `~/.github_token` — GitHub PAT，需要 `repo` 权限
- `~/.cf_token` — Cloudflare Pages:Edit
- `~/.cf_account` — Account ID

## 两个容易踩的坑（脚本已经替你挡了）

1. **Cloudflare Pages 每次部署是完整快照。** 只传 `index.html`、不带 `download/` 里的安装包，线上直链会直接 404。`site.sh` 因此每次都从 `pkgs/` 全量带上，并在部署前做**引用一致性检查**：页面里出现的每个 `download/xxx` 必须真实存在，否则中止。
2. **WiX 不支持中文产品名（codepage 1252）。** Windows 那边只出 NSIS，别把 `bundle.targets` 改回 `all`，否则 MSI 打包会失败。
3. **重传会重置该资产的下载计数。** `release.sh` 为了"线上永远是最新一份"，同名资产先删再传；GitHub 的 `download_count` 会随之归零。只想补新包时，把旧包从 `pkgs/` 移走再跑即可。

## 环境变量覆盖

```bash
SITE_SRC=... PKG_DIR=... CF_PROJECT=... REPO=... TAG=... ./deploy/iris.sh site
DRY=1 ./deploy/iris.sh release      # 只打印，不真传
```
