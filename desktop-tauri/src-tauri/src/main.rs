#![cfg_attr(all(not(debug_assertions), target_os = "windows"), windows_subsystem = "windows")]

// Iris 调色盘 · Tauri 2 壳（桌面端 PoC）
// 设计原则：前端页面一行不改，注入同名 window.irisDesktop，复用原 shim.js。

use base64::{engine::general_purpose::STANDARD as B64, Engine};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use tauri::Manager;
use tauri_plugin_dialog::DialogExt;

/// 注入到页面主世界：先造 window.irisDesktop，再接上原 shim.js
const BRIDGE: &str = concat!(
    r#"(function(){
  if (!window.__TAURI__ || !window.__TAURI__.core) {
    console.error('[iris] __TAURI__ 未注入，withGlobalTauri 没开');
    return;
  }
  var invoke = window.__TAURI__.core.invoke;

  function b64ToU8(b64){
    var bin = atob(b64 || '');
    var n = bin.length, u = new Uint8Array(n);
    for (var i = 0; i < n; i++) u[i] = bin.charCodeAt(i);
    return u;
  }
  function u8ToB64(u){
    if (!u) return '';
    var parts = [], CH = 8192;
    for (var i = 0; i < u.length; i += CH) {
      parts.push(String.fromCharCode.apply(null, u.subarray(i, i + CH)));
    }
    return btoa(parts.join(''));
  }
  function plat(){
    var ua = navigator.userAgent || '';
    if (/Mac/i.test(ua)) return 'darwin';
    if (/Windows/i.test(ua)) return 'win32';
    return 'linux';
  }

  window.irisDesktop = {
    platform: plat(),
    runtime: 'tauri',
    electron: null,
    pick: async function(opts){
      var items = await invoke('iris_pick', { opts: opts || {} });
      return (items || []).map(function(it){
        return {
          name: it.name, path: it.path, mime: it.mime, size: it.size,
          data: b64ToU8(it.b64)
        };
      });
    },
    readFile: async function(p){
      var r = await invoke('iris_read', { p: p });
      if (!r) return null;
      return { name: r.name, path: r.path, mime: r.mime, size: r.size, data: b64ToU8(r.b64) };
    },
    saveBegin: function(opts){ return invoke('iris_save_begin', { opts: opts || {} }); },
    saveChunk: function(token, bytes){ return invoke('iris_save_chunk', { token: token, b64: u8ToB64(bytes) }); },
    saveEnd: function(token){ return invoke('iris_save_end', { token: token }); },
    reveal: function(p){ return invoke('iris_reveal', { p: p }); },
    cloud: function(id, method, url, auth, bodyB64){
      return invoke('iris_cloud', { id: id, method: method, url: url, auth: auth || '', bodyB64: bodyB64 || '' });
    },
    appInfo: function(){ return invoke('iris_app_info'); },
    onMenu: function(){ /* PoC 暂无原生菜单 */ },
    onOpenFiles: function(){ /* PoC 暂无命令行开文件 */ }
  };
})();
"#,
    include_str!("../../app/shim.js")
);

#[derive(Default)]
struct Saves {
    map: Mutex<HashMap<u64, SaveHandle>>,
    seq: AtomicU64,
}

struct SaveHandle {
    file: File,
    path: PathBuf,
    bytes: u64,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct PickOpts {
    accept: Option<String>,
    multiple: Option<bool>,
    title: Option<String>,
    default_path: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct SaveOpts {
    name: Option<String>,
    mime: Option<String>,
    last_dir: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct FileItem {
    name: String,
    path: String,
    mime: String,
    size: u64,
    b64: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SavedStart {
    token: u64,
    path: String,
    dir: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SavedEnd {
    path: String,
    dir: String,
    size: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct CloudResp {
    status: u32,
    b64: String,
    error: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AppInfo {
    version: String,
    platform: String,
    locale: String,
    user_data: String,
    downloads: String,
    is_packaged: bool,
}

// ---------- 小工具 ----------

fn file_name(p: &Path) -> String {
    p.file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| String::from("file"))
}

fn mime_of(p: &Path) -> String {
    let ext = p
        .extension()
        .map(|e| e.to_string_lossy().to_lowercase())
        .unwrap_or_default();
    match ext.as_str() {
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "webp" => "image/webp",
        "gif" => "image/gif",
        "bmp" => "image/bmp",
        "tif" | "tiff" => "image/tiff",
        "heic" => "image/heic",
        "heif" => "image/heif",
        "avif" => "image/avif",
        "cube" => "text/plain",
        "json" => "application/json",
        "txt" => "text/plain",
        _ => "application/octet-stream",
    }
    .to_string()
}

fn sanitize(name: &str) -> String {
    let cleaned: String = name
        .chars()
        .map(|c| match c {
            '\\' | '/' | ':' | '*' | '?' | '"' | '<' | '>' | '|' => '_',
            other => other,
        })
        .collect();
    if cleaned.trim().is_empty() {
        "iris.png".to_string()
    } else {
        cleaned
    }
}

fn filters(accept: &str) -> Vec<(String, Vec<String>)> {
    let lower = accept.to_lowercase();
    let mut out: Vec<(String, Vec<String>)> = Vec::new();

    let images = vec![
        "png", "jpg", "jpeg", "webp", "heic", "heif", "avif", "gif", "tif", "tiff", "bmp",
    ]
    .into_iter()
    .map(String::from)
    .collect::<Vec<String>>();

    if lower.contains("image") || lower.contains("png") || lower.contains("jpg") {
        out.push(("图像".to_string(), images.clone()));
    }
    if lower.contains(".cube") {
        out.push(("LUT（.cube）".to_string(), vec!["cube".to_string()]));
    }
    if lower.contains("json") {
        out.push(("预设（.json）".to_string(), vec!["json".to_string()]));
    }
    out.push(("全部文件".to_string(), vec!["*".to_string()]));
    out
}

// ---------- 命令 ----------

#[tauri::command]
fn iris_pick(app: tauri::AppHandle, opts: Option<PickOpts>) -> Result<Vec<FileItem>, String> {
    let o = opts.unwrap_or_default();
    let mut builder = app.dialog().file();

    if let Some(t) = o.title.as_deref() {
        builder = builder.set_title(t);
    }
    for (name, exts) in filters(o.accept.as_deref().unwrap_or("")) {
        let refs: Vec<&str> = exts.iter().map(|s| s.as_str()).collect();
        builder = builder.add_filter(name.as_str(), &refs);
    }
    if let Some(d) = o.default_path.as_deref() {
        if !d.is_empty() {
            builder = builder.set_directory(PathBuf::from(d));
        }
    }

    let picked: Vec<PathBuf> = if o.multiple.unwrap_or(false) {
        builder
            .blocking_pick_files()
            .unwrap_or_default()
            .into_iter()
            .filter_map(|f| f.into_path().ok())
            .collect()
    } else {
        builder
            .blocking_pick_file()
            .and_then(|f| f.into_path().ok())
            .into_iter()
            .collect()
    };

    let mut out = Vec::new();
    for p in picked {
        if let Ok(buf) = fs::read(&p) {
            out.push(FileItem {
                name: file_name(&p),
                path: p.to_string_lossy().to_string(),
                mime: mime_of(&p),
                size: buf.len() as u64,
                b64: B64.encode(&buf),
            });
        }
    }
    Ok(out)
}

#[tauri::command]
fn iris_read(p: String) -> Result<Option<FileItem>, String> {
    let path = PathBuf::from(&p);
    match fs::read(&path) {
        Ok(buf) => Ok(Some(FileItem {
            name: file_name(&path),
            path: path.to_string_lossy().to_string(),
            mime: mime_of(&path),
            size: buf.len() as u64,
            b64: B64.encode(&buf),
        })),
        Err(_) => Ok(None),
    }
}

#[tauri::command]
fn iris_save_begin(
    app: tauri::AppHandle,
    state: tauri::State<'_, Saves>,
    opts: Option<SaveOpts>,
) -> Result<Option<SavedStart>, String> {
    let o = opts.unwrap_or_default();
    let safe = sanitize(o.name.as_deref().unwrap_or("iris.png"));

    let mut builder = app.dialog().file().set_title("保存").set_file_name(safe.as_str());
    if let Some(d) = o.last_dir.as_deref() {
        if !d.is_empty() {
            builder = builder.set_directory(PathBuf::from(d));
        }
    }
    let _ = o.mime;

    let picked = builder.blocking_save_file().and_then(|f| f.into_path().ok());
    let Some(path) = picked else {
        return Ok(None);
    };

    let file = File::create(&path).map_err(|e| e.to_string())?;
    let token = state.seq.fetch_add(1, Ordering::SeqCst) + 1;

    state.map.lock().unwrap().insert(
        token,
        SaveHandle {
            file,
            path: path.clone(),
            bytes: 0,
        },
    );

    Ok(Some(SavedStart {
        token,
        path: path.to_string_lossy().to_string(),
        dir: path
            .parent()
            .map(|x| x.to_string_lossy().to_string())
            .unwrap_or_default(),
    }))
}

#[tauri::command]
fn iris_save_chunk(
    state: tauri::State<'_, Saves>,
    token: u64,
    b64: String,
) -> Result<bool, String> {
    let bytes = match B64.decode(b64.as_bytes()) {
        Ok(b) => b,
        Err(_) => return Ok(false),
    };
    let mut map = state.map.lock().unwrap();
    match map.get_mut(&token) {
        Some(h) => {
            h.file.write_all(&bytes).map_err(|e| e.to_string())?;
            h.bytes += bytes.len() as u64;
            Ok(true)
        }
        None => Ok(false),
    }
}

#[tauri::command]
fn iris_save_end(state: tauri::State<'_, Saves>, token: u64) -> Result<Option<SavedEnd>, String> {
    let mut map = state.map.lock().unwrap();
    let Some(h) = map.remove(&token) else {
        return Ok(None);
    };
    let bytes = h.bytes;
    let path = h.path.clone();
    drop(h);
    Ok(Some(SavedEnd {
        path: path.to_string_lossy().to_string(),
        dir: path
            .parent()
            .map(|x| x.to_string_lossy().to_string())
            .unwrap_or_default(),
        size: bytes,
    }))
}

#[tauri::command]
fn iris_reveal(p: String) -> Result<bool, String> {
    if p.is_empty() {
        return Ok(false);
    }

    #[cfg(target_os = "windows")]
    {
        let _ = std::process::Command::new("explorer")
            .arg(format!("/select,{}", p))
            .spawn();
    }

    #[cfg(target_os = "macos")]
    {
        let _ = std::process::Command::new("open").arg("-R").arg(&p).spawn();
    }

    #[cfg(target_os = "linux")]
    {
        let dir = PathBuf::from(&p)
            .parent()
            .map(|x| x.to_string_lossy().to_string())
            .unwrap_or_else(|| p.clone());
        let _ = std::process::Command::new("xdg-open").arg(dir).spawn();
    }

    Ok(true)
}

#[tauri::command]
async fn iris_cloud(
    id: String,
    method: String,
    url: String,
    auth: String,
    body_b64: String,
) -> Result<CloudResp, String> {
    // id 保留以和 Electron 版签名一致：用于页面侧区分不同云配置
    let _ = &id;

    let client = reqwest::Client::builder()
        .user_agent("Iris/2.0 (desktop-tauri)")
        .build()
        .map_err(|e| e.to_string())?;

    let verb = method.to_uppercase();
    let target = reqwest::Method::from_bytes(verb.as_bytes()).unwrap_or(reqwest::Method::GET);
    let mut req = client.request(target, &url);

    if !auth.is_empty() {
        req = req.header("authorization", format!("Basic {}", auth));
    }
    if !body_b64.is_empty() {
        let body = B64.decode(body_b64.as_bytes()).unwrap_or_default();
        req = req
            .header("content-type", "application/octet-stream")
            .body(body);
    }

    match req.send().await {
        Ok(res) => {
            let status = res.status().as_u16() as u32;
            let bytes = res.bytes().await.unwrap_or_default();
            Ok(CloudResp {
                status,
                b64: B64.encode(&bytes),
                error: String::new(),
            })
        }
        Err(e) => Ok(CloudResp {
            status: 0,
            b64: String::new(),
            error: e.to_string(),
        }),
    }
}

#[tauri::command]
fn iris_app_info(app: tauri::AppHandle) -> AppInfo {
    let version = app.package_info().version.to_string();
    let locale = sys_locale::get_locale().unwrap_or_else(|| "zh-CN".to_string());
    let user_data = app
        .path()
        .app_data_dir()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_default();
    let downloads = app
        .path()
        .download_dir()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_default();
    let platform = match std::env::consts::OS {
        "macos" => "darwin",
        other => other,
    };

    AppInfo {
        version,
        platform: platform.to_string(),
        locale,
        user_data,
        downloads,
        is_packaged: true,
    }
}

fn main() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(Saves::default())
        .setup(|app| {
            let url = tauri::WebviewUrl::App(std::path::PathBuf::from("index.html"));
            tauri::WebviewWindowBuilder::new(app, "main", url)
                .title("Iris 调色盘")
                .inner_size(1320.0, 860.0)
                .min_inner_size(960.0, 660.0)
                .center()
                .initialization_script(BRIDGE)
                .build()?;
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            iris_pick,
            iris_read,
            iris_save_begin,
            iris_save_chunk,
            iris_save_end,
            iris_reveal,
            iris_cloud,
            iris_app_info
        ])
        .run(tauri::generate_context!())
        .expect("Iris 启动失败");
}
