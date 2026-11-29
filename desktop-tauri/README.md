# Iris 调色盘 · Tauri 2 桌面壳（PoC）

与 `desktop/`（Electron）并存，互不影响。

- 页面：直接复用 `../desktop/app/assets/index.html`（一行不改）
- 桥接：注入同名 `window.irisDesktop`，再接原 `../desktop/app/shim.js`
- 图标：取自 `../desktop/app/ui/`，并补了 Tauri 需要的尺寸

构建（需要 Rust + Node）：

```bash
npm install
npx tauri build
```

产物在 `src-tauri/target/release/bundle/`。
