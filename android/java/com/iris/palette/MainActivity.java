package com.iris.palette;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.content.ActivityNotFoundException;
import android.content.ContentValues;
import android.content.Intent;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.media.MediaScannerConnection;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.util.Log;
import android.os.Handler;
import android.os.Looper;
import android.provider.MediaStore;
import android.util.Base64;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.JavascriptInterface;
import android.webkit.PermissionRequest;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

import org.json.JSONObject;

import java.io.ByteArrayInputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.net.HttpURLConnection;
import java.net.URL;
import java.security.MessageDigest;
import java.util.HashMap;
import java.util.Map;

/**
 * Iris 调色盘 —— 原生外壳。
 *
 * 页面本身是移动优先的单文件 WebGL 编辑器，这里不重写界面，只补齐它拿不到的原生能力：
 * 系统相册/文件选择、流式落盘到媒体库、系统分享、返回键语义、状态栏配色、字体缩放隔离。
 */
public class MainActivity extends Activity {

    private static final String TAG = "IrisSave";

    private static final String HOST = "iris.local";              /* 虚拟域名，请求全部由本地资源接管 */
    private static final String START_URL = "https://" + HOST + "/index.html";
    private static final int REQ_FILE = 2001;
    private static final int REQ_CAMERA = 2002;      /* WebView 相机授权一次性请求 */
    private PermissionRequest pendingCamera;         /* 等运行时授权回来再答复 WebView */

    private static final int INK = 0xFF08080A;
    private static final int CARD_BG = 0xF21A1A1E;
    private static final int ACCENT = 0xFFE3B65C;
    private static final int TXT = 0xFFF3F3F5;
    private static final int SUB = 0xFF85858E;

    private WebView web;
    private FrameLayout root;
    private ValueCallback<Uri[]> pendingPicker;
    private final Handler ui = new Handler(Looper.getMainLooper());
    private final Handler cardTimer = new Handler(Looper.getMainLooper());
    private View savedCard;
    private long lastBackAt = 0L;
    private boolean usedFileFallback = false;
    private File activePageFile = null;   /* 热更新页面：有则替代 assets/index.html */

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        getWindow().setStatusBarColor(INK);
        getWindow().setNavigationBarColor(INK);

        root = new FrameLayout(this);
        root.setBackgroundColor(INK);

        web = new WebView(this);
        web.setBackgroundColor(INK);
        web.setOverScrollMode(View.OVER_SCROLL_NEVER);

        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setMediaPlaybackRequiresUserGesture(false);
        s.setSupportZoom(false);
        s.setBuiltInZoomControls(false);
        s.setDisplayZoomControls(false);
        s.setUseWideViewPort(true);
        s.setLoadWithOverviewMode(false);
        s.setTextZoom(100);                       /* 隔离系统字体放大，避免布局被撑坏 */
        s.setAllowFileAccess(false);              /* 页面走 https 虚拟源，不需要裸文件访问 */
        s.setAllowContentAccess(false);
        s.setCacheMode(WebSettings.LOAD_DEFAULT);
        s.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        s.setJavaScriptCanOpenWindowsAutomatically(false);
        disableAutoDarkening(s);

        web.setWebViewClient(new Client());
        /* WebView 自身没有下载器：a[download] 一旦没被 shim 接管，文件会直接消失。
           这里把漏网的 URL 交回 JS 的 __irisRescue 重试，失败也要给用户一句话。 */
        web.setDownloadListener((url, ua, cd, mimeType, len) -> {
            Log.i(TAG, "download leaked to webview: " + url);
            String js = "(function(){try{return (window.__irisRescue&&window.__irisRescue(" + jsStr(url) + "))?'1':'0'}catch(e){return '0'}})()";
            web.evaluateJavascript(js, value -> {
                if (!"\"1\"".equals(value) && !"1".equals(value)) toast("导出没能落盘，请再点一次导出");
            });
        });
        web.setWebChromeClient(new Chrome());
        web.addJavascriptInterface(new IrisBridge(), "IrisNative");

        root.addView(web, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        setContentView(root);

        applyCachedPage();
        if (savedInstanceState != null) {
            web.restoreState(savedInstanceState);
        } else {
            web.loadUrl(START_URL);
        }
        startHotCheck();
        ui.postDelayed(this::askUpdate, 2000);   /* 上次没确认的 pending，这次启动继续问 */
    }

    /** 把 Java 字符串安全地塞进 JS 表达式里（URL 里可能有引号）。 */
    private static String jsStr(String v) {
        if (v == null) return "null";
        return "\"" + v.replace("\\", "\\\\").replace("\"", "\\\"") + "\"";
    }

    private static String mimeByExt(String name) {
        if (name == null) return null;
        String n = name.toLowerCase();
        if (n.endsWith(".png")) return "image/png";
        if (n.endsWith(".jpg") || n.endsWith(".jpeg")) return "image/jpeg";
        if (n.endsWith(".webp")) return "image/webp";
        if (n.endsWith(".gif")) return "image/gif";
        if (n.endsWith(".heic")) return "image/heic";
        if (n.endsWith(".mp4") || n.endsWith(".m4v")) return "video/mp4";
        if (n.endsWith(".webm")) return "video/webm";
        if (n.endsWith(".mov")) return "video/quicktime";
        if (n.endsWith(".zip")) return "application/zip";
        if (n.endsWith(".json")) return "application/json";
        if (n.endsWith(".cube") || n.endsWith(".txt")) return "text/plain";
        return null;
    }

    /** 只有用户想拿走的成品才允许落盘：图片、视频、打包、配置。 */
    private static boolean allowedMime(String m) {
        if (m == null) return false;
        if (m.startsWith("image/") || m.startsWith("video/")) return true;
        if (m.equals("application/zip") || m.equals("application/x-zip-compressed")) return true;
        if (m.equals("application/json") || m.equals("text/plain")) return true;
        return false;
    }

    /** 有些 ROM 的 WebView 会对深色页面做「算法压暗」，把自家配色二次压暗，必须关掉。 */
    private void disableAutoDarkening(WebSettings s) {
        try {
            if (Build.VERSION.SDK_INT >= 29 && Build.VERSION.SDK_INT < 33) {
                s.setForceDark(WebSettings.FORCE_DARK_OFF);
            }
        } catch (Throwable ignored) {
        }
        try {
            WebSettings.class.getMethod("setAlgorithmicDarkeningAllowed", boolean.class)
                    .invoke(s, false);
        } catch (Throwable ignored) {
        }
        try {
            WebSettings.class.getMethod("setForceDark", int.class).invoke(s, 0);
        } catch (Throwable ignored) {
        }
    }

    @Override
    protected void onSaveInstanceState(Bundle outState) {
        super.onSaveInstanceState(outState);
        if (web != null) web.saveState(outState);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (web != null) web.onResume();
    }

    @Override
    protected void onPause() {
        if (web != null) web.onPause();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        cardTimer.removeCallbacksAndMessages(null);
        if (savedCard != null && root != null) root.removeView(savedCard);
        if (web != null) {
            web.setWebChromeClient(null);
            web.destroy();
            web = null;
        }
        super.onDestroy();
    }

    /* ================= 返回键：先让页面自己收浮层，收不动才走退出语义 ================= */

    @Override
    public void onBackPressed() {
        if (web == null) {
            super.onBackPressed();
            return;
        }
        web.evaluateJavascript("(function(){try{return window.__irisBack?window.__irisBack():false}catch(e){return false}})()",
                value -> {
                    if ("true".equals(value)) return;       /* 页面收起了某个浮层/子页，吃掉这次返回 */
                    if (web != null && web.canGoBack()) {
                        web.goBack();
                        return;
                    }
                    long now = System.currentTimeMillis();
                    if (now - lastBackAt < 1600L) {
                        MainActivity.super.onBackPressed();
                    } else {
                        lastBackAt = now;
                        toast("再按一次退出 Iris");
                    }
                });
    }

    /* ================= 文件选择（照片 / 视频 / HEIC / LUT / JSON 都走这里） ================= */

    private class Chrome extends WebChromeClient {

        /* 页面调 getUserMedia 时走到这里。只放行相机，麦克风一律不接。 */
        @Override
        public void onPermissionRequest(final PermissionRequest request) {
            boolean wantsCamera = false;
            for (String res : request.getResources()) {
                if (PermissionRequest.RESOURCE_VIDEO_CAPTURE.equals(res)) wantsCamera = true;
            }
            if (!wantsCamera) { request.deny(); return; }
            if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                request.grant(new String[]{PermissionRequest.RESOURCE_VIDEO_CAPTURE});
                return;
            }
            pendingCamera = request;
            requestPermissions(new String[]{Manifest.permission.CAMERA}, REQ_CAMERA);
        }

        @Override
        public void onPermissionRequestCanceled(PermissionRequest request) {
            if (pendingCamera == request) pendingCamera = null;
        }

        @Override
        public boolean onShowFileChooser(WebView view, ValueCallback<Uri[]> callback,
                                         FileChooserParams params) {
            if (pendingPicker != null) {
                pendingPicker.onReceiveValue(null);
                pendingPicker = null;
            }
            pendingPicker = callback;
            Intent intent = buildPickerIntent(params);
            try {
                startActivityForResult(intent, REQ_FILE);
                return true;
            } catch (Throwable t) {
                pendingPicker = null;
                toast("系统里没有可用的文件选择器");
                return false;
            }
        }
    }

    /**
     * 页面 accept 里混着 image/*、video/*、.heic、.cube 这类写法。直接拿 accept 当 MIME 过滤，
     * 系统选择器会把 .cube / .heic 这类识别不出的文件藏起来，所以这里自己展开成 MIME 再决定是否放宽。
     */
    private Intent buildPickerIntent(WebChromeClient.FileChooserParams params) {
        Intent intent = new Intent(Intent.ACTION_GET_CONTENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);

        java.util.LinkedHashSet<String> mimes = new java.util.LinkedHashSet<>();
        boolean hasUnknownExt = false;

        String[] accepts = params != null ? params.getAcceptTypes() : null;
        if (accepts != null) {
            for (String raw : accepts) {
                if (raw == null) continue;
                for (String token : raw.split(",")) {
                    String a = token.trim().toLowerCase(java.util.Locale.US);
                    if (a.isEmpty()) continue;
                    if (a.startsWith(".")) {
                        String mapped = extToMime(a);
                        if (mapped == null) hasUnknownExt = true; else mimes.add(mapped);
                    } else if (a.contains("/")) {
                        mimes.add(a);
                    }
                }
            }
        }

        if (hasUnknownExt || mimes.isEmpty()) {
            intent.setType("*/*");            /* 有认不出的扩展名时不做 MIME 过滤，保证能选到文件 */
        } else if (mimes.size() == 1) {
            intent.setType(mimes.iterator().next());
        } else {
            intent.setType("*/*");
            intent.putExtra(Intent.EXTRA_MIME_TYPES, mimes.toArray(new String[0]));
        }

        if (params != null && params.getMode() == WebChromeClient.FileChooserParams.MODE_OPEN_MULTIPLE) {
            intent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);   /* 实况照片要能同时选 HEIC + MOV */
        }
        return intent;
    }

    private static String extToMime(String ext) {
        switch (ext) {
            case ".jpg": case ".jpeg": return "image/jpeg";
            case ".png": return "image/png";
            case ".webp": return "image/webp";
            case ".gif": return "image/gif";
            case ".heic": case ".heif": return "image/heic";
            case ".mp4": return "video/mp4";
            case ".m4v": return "video/x-m4v";
            case ".mov": return "video/quicktime";
            case ".json": return "application/json";
            default: return null;
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        if (requestCode == REQ_FILE) {
            if (pendingPicker == null) return;
            Uri[] result = null;
            if (resultCode == RESULT_OK && data != null) {
                if (data.getClipData() != null) {
                    int n = data.getClipData().getItemCount();
                    result = new Uri[n];
                    for (int i = 0; i < n; i++) result[i] = data.getClipData().getItemAt(i).getUri();
                } else if (data.getData() != null) {
                    result = new Uri[]{data.getData()};
                }
            }
            pendingPicker.onReceiveValue(result);
            pendingPicker = null;
            return;
        }
        super.onActivityResult(requestCode, resultCode, data);
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        if (requestCode == REQ_CAMERA) {
            PermissionRequest req = pendingCamera;
            pendingCamera = null;
            if (req != null) {
                boolean ok = grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED;
                if (ok) req.grant(new String[]{PermissionRequest.RESOURCE_VIDEO_CAPTURE});
                else { req.deny(); toast("相机权限被拒绝，实时相机模式用不了"); }
            }
            return;
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
    }

    /* ================= 虚拟 https 源：把 assets 当网站托管，保住 secure context ================= */

    private static String mimeOf(String name) {
        String n = name.toLowerCase();
        if (n.endsWith(".html") || n.endsWith(".htm")) return "text/html";
        if (n.endsWith(".js")) return "application/javascript";
        if (n.endsWith(".mjs")) return "application/javascript";
        if (n.endsWith(".wasm")) return "application/wasm";
        if (n.endsWith(".onnx")) return "application/octet-stream";
        if (n.endsWith(".css")) return "text/css";
        if (n.endsWith(".json")) return "application/json";
        if (n.endsWith(".png")) return "image/png";
        if (n.endsWith(".jpg") || n.endsWith(".jpeg")) return "image/jpeg";
        if (n.endsWith(".svg")) return "image/svg+xml";
        if (n.endsWith(".webp")) return "image/webp";
        if (n.endsWith(".woff2")) return "font/woff2";
        if (n.endsWith(".ttf")) return "font/ttf";
        return "application/octet-stream";
    }


    /* ================= 页面热更新（内容哈希判定） ================= */
    /* 国内网络：raw.githubusercontent.com 常被阻断，优先走 Pages 与 jsDelivr 镜像，raw 只做最后兜底 */
    private static final String[] HOT_MANIFESTS = {
        "https://irisplus.pages.dev/hot-update.json",
        "https://fastly.jsdelivr.net/gh/david1a21/iris-palette@main/web/hot-update.json",
        "https://gcore.jsdelivr.net/gh/david1a21/iris-palette@main/web/hot-update.json",
        "https://raw.githubusercontent.com/david1a21/iris-palette/main/web/hot-update.json"
    };
    private static final String[] HOT_PAGE_FALLBACKS = {
        "https://irisplus.pages.dev/index.html",
        "https://fastly.jsdelivr.net/gh/david1a21/iris-palette@main/web/index.html",
        "https://gcore.jsdelivr.net/gh/david1a21/iris-palette@main/web/index.html",
        "https://raw.githubusercontent.com/david1a21/iris-palette/main/web/index.html"
    };

    private static String sha256Of(InputStream in) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) md.update(buf, 0, n);
            StringBuilder sb = new StringBuilder();
            for (byte b : md.digest()) sb.append(String.format("%02x", b));
            return sb.toString();
        } catch (Exception e) {
            return null;
        } finally {
            try { in.close(); } catch (Exception ignored) {}
        }
    }

    private static String sha256Of(File f) {
        try { return sha256Of(new FileInputStream(f)); } catch (Exception e) { return null; }
    }

    private static String readText(File f) {
        try (BufferedReader r = new BufferedReader(new InputStreamReader(new FileInputStream(f), "UTF-8"))) {
            StringBuilder sb = new StringBuilder();
            String line;
            while ((line = r.readLine()) != null) sb.append(line);
            return sb.toString();
        } catch (Exception e) { return null; }
    }

    private File pageRoot() {
        return new File(getFilesDir(), "page");
    }

    private File approvedDir() {
        return new File(pageRoot(), "current");
    }

    private File pendingDir() {
        return new File(pageRoot(), "pending");
    }

    /** 校验某个槽位：页面存在且哈希与 meta 对得上 */
    private boolean validSlot(File dir) {
        File page = new File(dir, "index.html");
        File meta = new File(dir, "meta.json");
        if (!page.exists() || !meta.exists()) return false;
        String text = readText(meta);
        if (text == null) return false;
        try {
            String expected = new JSONObject(text).optString("sha256");
            return !expected.isEmpty() && expected.equals(sha256Of(page));
        } catch (Exception e) {
            return false;
        }
    }

    private String slotVersion(File dir) {
        String text = readText(new File(dir, "meta.json"));
        if (text == null) return "";
        try { return new JSONObject(text).optString("version"); } catch (Exception e) { return ""; }
    }

    private void applyCachedPage() {
        /* App 换过包就等于换了「出厂页面」：旧缓存一律作废，
           否则会出现「装的是新版本、看到的还是上一版页面」。 */
        int code = 0;
        try {
            code = getPackageManager().getPackageInfo(getPackageName(), 0).versionCode;
        } catch (Exception ignored) { }
        int saved = getSharedPreferences("iris_hot", MODE_PRIVATE).getInt("bundleCode", -1);
        if (saved != code) {
            getSharedPreferences("iris_hot", MODE_PRIVATE).edit().putInt("bundleCode", code).apply();
            deleteTree(approvedDir());
            deleteTree(pendingDir());
            try {
                new File(pageRoot(), "index.html").delete();
                new File(pageRoot(), "meta.json").delete();
            } catch (Throwable ignored) { }
            Log.i("IrisHot", "包已更新（code " + code + "），旧页面缓存清空");
            return;
        }
        if (validSlot(approvedDir())) {
            activePageFile = new File(approvedDir(), "index.html");
            Log.i("IrisHot", "使用已确认页面：" + slotVersion(approvedDir()));
            return;
        }
        // 兼容上一版单槽缓存
        if (validSlot(pageRoot())) {
            activePageFile = new File(pageRoot(), "index.html");
            Log.i("IrisHot", "使用旧缓存页面：" + slotVersion(pageRoot()));
        }
    }

    private File pendingPage() {
        return validSlot(pendingDir()) ? new File(pendingDir(), "index.html") : null;
    }

    private void promotePending() {
        File dir = pendingDir();
        File cur = approvedDir();
        try {
            if (!cur.exists() && !cur.mkdirs()) return;
            File src = new File(dir, "index.html");
            File dst = new File(cur, "index.html");
            File tmp = new File(cur, "index.html.tmp");
            copyFile(src, tmp);
            if (dst.exists() && !dst.delete()) return;
            if (!tmp.renameTo(dst)) return;
            copyFile(new File(dir, "meta.json"), new File(cur, "meta.json"));
            deleteTree(dir);
        } catch (Exception e) {
            Log.w("IrisHot", "转正失败：" + e.getMessage());
        }
    }

    private static void copyFile(File src, File dst) throws IOException {
        try (InputStream in = new FileInputStream(src); OutputStream out = new FileOutputStream(dst)) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
        }
    }

    private static void deleteTree(File f) {
        if (f == null || !f.exists()) return;
        File[] kids = f.listFiles();
        if (kids != null) for (File k : kids) deleteTree(k);
        f.delete();
    }

    /** 有 pending 就弹窗；选“稍后提醒”保持现状，下次启动还会再问 */
    private void askUpdate() {
        final File pending = pendingPage();
        if (pending == null) return;
        String activeSha = activePageFile != null ? sha256Of(activePageFile) : null;
        if (activeSha != null && activeSha.equals(sha256Of(pending))) {
            deleteTree(pendingDir());
            return;
        }
        final String ver = slotVersion(pendingDir());
        if (isFinishing() || isDestroyed()) return;
        new AlertDialog.Builder(MainActivity.this)
                .setTitle("发现新版本页面")
                .setMessage("已下载 " + (ver.isEmpty() ? "新页面" : ver)
                        + "，是否立即加载？\n选“稍后提醒”会继续用当前页面，下次启动再问你。")
                .setPositiveButton("立即加载", (d, w) -> {
                    promotePending();
                    File page = new File(approvedDir(), "index.html");
                    if (page.exists()) {
                        activePageFile = page;
                        web.loadUrl(START_URL);
                    }
                })
                .setNegativeButton("稍后提醒", null)
                .show();
    }


    /** 版本比较：远端必须高于包内 versionName，否则视为旧清单，不参与换页 */
    private static int cmpVersion(String a, String b) {
        String[] pa = (a == null ? "" : a).split("\\.");
        String[] pb = (b == null ? "" : b).split("\\.");
        for (int i = 0; i < 3; i++) {
            int x = i < pa.length ? atoiSafe(pa[i]) : 0;
            int y = i < pb.length ? atoiSafe(pb[i]) : 0;
            if (x != y) return x > y ? 1 : -1;
        }
        return 0;
    }

    private static int atoiSafe(String s) {
        try { return Integer.parseInt(s.trim()); } catch (Exception e) { return 0; }
    }

    private static String appVersionName(Context ctx) {
        try {
            PackageInfo pi = ctx.getPackageManager().getPackageInfo(ctx.getPackageName(), 0);
            return pi.versionName == null ? "" : pi.versionName;
        } catch (Exception e) { return ""; }
    }

    private static String withCacheBuster(String u) {
        if (u == null || u.contains("raw.githubusercontent.com")) return u;
        return u + (u.contains("?") ? "&" : "?") + "_t=" + System.currentTimeMillis();
    }

    private String fetchManifestJson() {
        for (String base : HOT_MANIFESTS) {
            HttpURLConnection c = null;
            try {
                c = (HttpURLConnection) new URL(withCacheBuster(base)).openConnection();
                c.setConnectTimeout(5000);
                c.setReadTimeout(6000);
                c.setRequestProperty("Cache-Control", "no-store");
                if (c.getResponseCode() == 200) {
                    String json = readTextStream(c.getInputStream());
                    if (json != null && json.contains("sha256")) {
                        Log.i("IrisHot", "清单来自 " + base);
                        return json;
                    }
                }
            } catch (Exception e) {
                Log.i("IrisHot", "清单源不可用，换下一个：" + base);
            } finally {
                if (c != null) c.disconnect();
            }
        }
        return null;
    }

    private byte[] fetchVerifiedPage(String pageUrl, String expectedSha) {
        HttpURLConnection pc = null;
        try {
            pc = (HttpURLConnection) new URL(withCacheBuster(pageUrl)).openConnection();
            pc.setConnectTimeout(12000);
            pc.setReadTimeout(20000);
            pc.setRequestProperty("Cache-Control", "no-store");
            if (pc.getResponseCode() != 200) return null;
            byte[] data = readAllBytes(pc.getInputStream());
            if (data == null) return null;
            if (!expectedSha.equals(sha256Bytes(data))) {
                Log.w("IrisHot", "下载页面哈希不匹配（可能是 CDN 旧缓存），换源重试");
                return null;
            }
            return data;
        } catch (Exception e) {
            return null;
        } finally {
            if (pc != null) pc.disconnect();
        }
    }

    private String activeVersionText() {
        if (activePageFile == null) return "";
        File metaParent = activePageFile.getParentFile();
        return metaParent != null ? slotVersion(metaParent) : "";
    }

    private void startHotCheck() {
        new Thread(() -> {
            try {
                String json = fetchManifestJson();
                if (json == null) return;
                JSONObject o = new JSONObject(json);
                String remote = o.optString("sha256");
                String url = o.optString("url");
                if (remote.isEmpty()) return;

                // 只升不降：同时对比包内 versionName 与当前已加载热更新页的版本，避免把热更新后的页面降级
                String remoteVersion = o.optString("version");
                String localVersion = appVersionName(this);
                String activeVer = activeVersionText();
                if (!activeVer.isEmpty() && cmpVersion(activeVer, localVersion) > 0) localVersion = activeVer;
                if (!remoteVersion.isEmpty() && !localVersion.isEmpty()
                        && cmpVersion(remoteVersion, localVersion) <= 0) {
                    deleteTree(pendingDir());
                    Log.i("IrisHot", "远端 " + remoteVersion + " 不高于本地 " + localVersion + "，跳过");
                    return;
                }

                String bundled = sha256Of(getAssets().open("index.html"));
                String activeSha = activePageFile != null ? sha256Of(activePageFile) : bundled;
                if (remote.equals(bundled) || remote.equals(activeSha)) {
                    deleteTree(pendingDir());
                    return;
                }
                File pending = pendingPage();
                if (pending != null && remote.equals(sha256Of(pending))) {
                    ui.post(this::askUpdate);
                    return;
                }

                byte[] data = null;
                if (!url.isEmpty()) data = fetchVerifiedPage(url, remote);
                if (data == null) {
                    for (String fb : HOT_PAGE_FALLBACKS) {
                        data = fetchVerifiedPage(fb, remote);
                        if (data != null) { Log.i("IrisHot", "页面来自 " + fb); break; }
                    }
                }
                if (data == null) return;
                File dir = pendingDir();
                if (!dir.exists() && !dir.mkdirs()) return;
                File tmp = new File(dir, "index.html.tmp");
                try (FileOutputStream out = new FileOutputStream(tmp)) { out.write(data); }
                File target = new File(dir, "index.html");
                if (target.exists() && !target.delete()) return;
                if (!tmp.renameTo(target)) return;
                JSONObject meta = new JSONObject();
                meta.put("version", o.optString("version"));
                meta.put("sha256", remote);
                meta.put("size", data.length);
                try (FileOutputStream out = new FileOutputStream(new File(dir, "meta.json"))) {
                    out.write(meta.toString().getBytes("UTF-8"));
                }
                Log.i("IrisHot", "已下载新页面，等待确认");
                ui.post(this::askUpdate);
            } catch (Exception e) {
                Log.w("IrisHot", "检查失败，继续用当前页面：" + e.getMessage());
            }
        }, "iris-hot-update").start();
    }

    private static String readTextStream(InputStream in) {
        try (InputStreamReader r = new InputStreamReader(in, "UTF-8")) {
            StringBuilder sb = new StringBuilder();
            char[] buf = new char[4096];
            int n;
            while ((n = r.read(buf)) > 0) sb.append(buf, 0, n);
            return sb.toString();
        } catch (Exception e) { return null; }
    }

    private static byte[] readAllBytes(InputStream in) {
        try (InputStream input = in) {
            java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int n;
            while ((n = input.read(buf)) > 0) out.write(buf, 0, n);
            return out.toByteArray();
        } catch (Exception e) { return null; }
    }

    private static String sha256Bytes(byte[] data) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            md.update(data);
            StringBuilder sb = new StringBuilder();
            for (byte b : md.digest()) sb.append(String.format("%02x", b));
            return sb.toString();
        } catch (Exception e) { return null; }
    }

    private WebResourceResponse assetResponse(Uri uri) {
        String path = uri.getPath();
        if (path == null || path.isEmpty() || "/".equals(path)) path = "/index.html";
        String name = path.startsWith("/") ? path.substring(1) : path;
        String mime = mimeOf(name);
        try {
            InputStream in = (name.equals("index.html") && activePageFile != null)
                    ? new FileInputStream(activePageFile)
                    : getAssets().open(name);
            String charset = mime.startsWith("text/") || mime.contains("javascript") || mime.contains("json")
                    ? "utf-8" : null;
            WebResourceResponse r = new WebResourceResponse(mime, charset, in);
            Map<String, String> headers = new HashMap<>();
            /* 页面入口每次取最新；ml/ 等内置模型二进制允许 WebView 磁盘缓存，二次打开不重读 APK */
            boolean htmlEntry = name.equals("index.html") || name.equals("hot-update.json");
            headers.put("Cache-Control", htmlEntry ? "no-store" : "public, max-age=86400");
            r.setResponseHeaders(headers);
            r.setStatusCodeAndReasonPhrase(200, "OK");
            return r;
        } catch (IOException e) {
            return new WebResourceResponse("text/plain", "utf-8",
                    new ByteArrayInputStream("404".getBytes()));
        }
    }

    private class Client extends WebViewClient {
        @Override
        public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
            Uri uri = request.getUrl();
            if (uri != null && HOST.equals(uri.getHost())) return assetResponse(uri);
            return null;
        }

        @Override
        @SuppressWarnings("deprecation")
        public WebResourceResponse shouldInterceptRequest(WebView view, String url) {
            Uri uri = Uri.parse(url);
            if (HOST.equals(uri.getHost())) return assetResponse(uri);
            return null;
        }

        @Override
        public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
            if (request != null && request.isForMainFrame() && !usedFileFallback) {
                usedFileFallback = true;
                view.getSettings().setAllowFileAccess(true);
                view.loadUrl("file:///android_asset/index.html");
            }
        }

        @Override
        public void onPageFinished(WebView view, String url) {
            injectShim(view);
        }

        @Override
        public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
            Uri uri = request.getUrl();
            if (uri == null) return false;
            String scheme = uri.getScheme() == null ? "" : uri.getScheme();
            if ("https".equals(scheme) && HOST.equals(uri.getHost())) return false;
            try {
                startActivity(new Intent(Intent.ACTION_VIEW, uri));
            } catch (Exception e) {
                toast("没有能打开这个链接的应用");
            }
            return true;
        }
    }

    private void injectShim(WebView view) {
        try {
            InputStream in = getAssets().open("iris-shim.js");
            BufferedReader br = new BufferedReader(new InputStreamReader(in, "UTF-8"));
            StringBuilder sb = new StringBuilder();
            String line;
            while ((line = br.readLine()) != null) sb.append(line).append('\n');
            br.close();
            view.evaluateJavascript(sb.toString(), null);
        } catch (IOException ignored) {
        }
    }

    /* ================= 落盘：JS 分块传字节，这里按 MIME 写进对应媒体库 ================= */

    /* 落点分级：相册优先，其次下载目录，最后才退到应用私有目录。
       DCIM 是三星 / 小米 / 华为相册都会并进「相机」的那个目录，
       Pictures 下的自建目录在部分 ROM 相册里要手动展开才看得见。 */
    private static final int PLACE_NONE = 0;
    private static final int PLACE_GALLERY = 1;
    private static final int PLACE_DOWNLOAD = 2;
    private static final int PLACE_PRIVATE = 3;
    private int place = PLACE_NONE;
    private String placeText = "Iris";

    private static String extFor(String mime) {
        if (mime == null) return "";
        switch (mime) {
            case "image/jpeg": return ".jpg";
            case "image/png": return ".png";
            case "image/webp": return ".webp";
            case "image/gif": return ".gif";
            case "image/heic": return ".heic";
            case "video/mp4": return ".mp4";
            case "video/quicktime": return ".mov";
            case "video/webm": return ".webm";
            case "application/zip": return ".zip";
            case "application/json": return ".json";
            default: return "";
        }
    }

    /* 没有扩展名的名字会让部分 ROM 的相册按 MIME 猜错类型，这里按后缀白名单补齐。
       注意不能只看「有没有点」——页面会用时间戳拼名，里面可能本来就带点。 */
    private static String completeName(String name, String mime) {
        if (name == null || name.isEmpty()) return "Iris_" + System.currentTimeMillis() + extFor(mime);
        String lower = name.toLowerCase();
        String[] known = {".jpg", ".jpeg", ".png", ".webp", ".gif", ".heic", ".mp4", ".mov",
                ".webm", ".zip", ".json", ".cube", ".txt"};
        for (String ext : known) {
            if (lower.endsWith(ext)) return name;
        }
        return name + extFor(mime);
    }

    public class IrisBridge {

        private OutputStream os;
        private Uri targetUri;
        private File targetFile;
        private String name = "iris.bin";
        private String mime = "application/octet-stream";
        private long bytes;

        private void openMediaTarget(String name, String mime) {
            boolean image = mime.startsWith("image/");
            boolean video = mime.startsWith("video/");

            if (image || video) {
                Uri col = video ? MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                        : MediaStore.Images.Media.EXTERNAL_CONTENT_URI;
                String nativeDir = (video ? Environment.DIRECTORY_MOVIES : Environment.DIRECTORY_PICTURES) + "/Iris";
                String dcim = Environment.DIRECTORY_DCIM + "/Iris";

                /* 三星相册对 Pictures 下的自建目录不敏感，只有 DCIM 才会并进「相机」；
                   其他机型一直用 Pictures/Iris 都正常，别为了个例把所有机器一起改道。 */
                boolean samsung = Build.MANUFACTURER != null
                        && Build.MANUFACTURER.toLowerCase().contains("samsung");
                String first = samsung ? dcim : nativeDir;
                String second = samsung ? nativeDir : dcim;

                openPending(col, first, name, mime);
                if (os != null) { place = PLACE_GALLERY; placeText = first; return; }
                openPending(col, second, name, mime);
                if (os != null) { place = PLACE_GALLERY; placeText = second; return; }
                /* 个别 ROM 对 RELATIVE_PATH 处理有 bug：去掉目录再试一次，交给系统定落点 */
                openPending(col, null, name, mime);
                if (os != null) { place = PLACE_GALLERY; placeText = "默认相册目录"; return; }
            }

            /* 媒体库这条路彻底走不通时，至少落到「下载」，用户能从文件 App 里找到 */
            openPending(MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                    Environment.DIRECTORY_DOWNLOADS + "/Iris", name, mime);
            if (os != null) {
                place = PLACE_DOWNLOAD;
                placeText = Environment.DIRECTORY_DOWNLOADS + "/Iris";
                return;
            }
            place = PLACE_NONE;
        }

        private void openPending(Uri collection, String rel, String name, String mime) {
            Uri uri = null;
            try {
                ContentValues cv = new ContentValues();
                cv.put(MediaStore.MediaColumns.DISPLAY_NAME, completeName(name, mime));
                cv.put(MediaStore.MediaColumns.MIME_TYPE, mime);
                if (rel != null) cv.put(MediaStore.MediaColumns.RELATIVE_PATH, rel);
                cv.put(MediaStore.MediaColumns.IS_PENDING, 1);
                uri = getContentResolver().insert(collection, cv);
                if (uri != null) {
                    OutputStream s = getContentResolver().openOutputStream(uri, "w");
                    if (s != null) { targetUri = uri; os = s; return; }
                    /* 插进去了却打不开：别在媒体库里留一个永远 pending 的空条目 */
                    try { getContentResolver().delete(uri, null, null); } catch (Throwable ignored) { }
                }
            } catch (Throwable t) {
                Log.i(TAG, "media insert failed: " + t);
            }
            targetUri = null;
        }

        /* 事务收尾：清 IS_PENDING 只是第一步，还要回读确认，
           否则条目会长久停在 pending —— 文件在，相册看不见。 */
        private void publishPending(Uri uri) {
            try {
                ContentValues cv = new ContentValues();
                cv.put(MediaStore.MediaColumns.IS_PENDING, 0);
                getContentResolver().update(uri, cv, null, null);
            } catch (Throwable t) {
                Log.i(TAG, "publish failed: " + t);
            }

            boolean stillPending = false;
            try (android.database.Cursor c = getContentResolver().query(uri,
                    new String[]{MediaStore.MediaColumns.IS_PENDING}, null, null, null)) {
                if (c != null && c.moveToFirst()) stillPending = c.getInt(0) != 0;
            } catch (Throwable ignored) { }

            if (stillPending) {
                try {
                    ContentValues cv = new ContentValues();
                    cv.put(MediaStore.MediaColumns.IS_PENDING, 0);
                    getContentResolver().update(uri, cv, null, null);
                } catch (Throwable t) {
                    Log.i(TAG, "publish retry failed: " + t);
                }
            }

            /* 再让扫描器认一次，规避个别 ROM 媒体索引滞后 */
            try (android.database.Cursor c = getContentResolver().query(uri,
                    new String[]{MediaStore.MediaColumns.DATA}, null, null, null)) {
                if (c != null && c.moveToFirst()) {
                    String path = c.getString(0);
                    if (path != null && !path.isEmpty()) {
                        MediaScannerConnection.scanFile(MainActivity.this, new String[]{path}, null, null);
                    }
                }
            } catch (Throwable ignored) { }
        }

        @JavascriptInterface
        public synchronized void start(String encodedName, String mimeIn) {
            closeAndDiscard();

            try { name = Uri.decode(encodedName); } catch (Throwable ignored) { }
            if (name == null || name.trim().isEmpty()) name = "Iris_" + System.currentTimeMillis();
            name = name.replace('/', '_').replace('\\', '_');
            mime = (mimeIn == null || mimeIn.isEmpty()) ? "application/octet-stream" : mimeIn;
            if (mime.equals("application/octet-stream")) {
                String byExt = mimeByExt(name);
                if (byExt != null) mime = byExt;
            }
            bytes = 0;

            /* 第二道闸：只接受真正会被用户看见的作品类型。
               任何非图片/视频/打包/配置文件一律拒绝，避免把页面内部的临时资源写进相册。 */
            if (!allowedMime(mime)) {
                Log.i(TAG, "save rejected, mime=" + mime + " name=" + name);
                toast("这种文件类型不能存到设备");
                mime = null;
                return;
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                openMediaTarget(name, mime);
            }

            if (os == null) {   /* 9 及以下没有媒体事务：沿用原来的私有目录 + 扫描，不改历史行为 */
                try {
                    File base = mime.startsWith("video/")
                            ? getExternalFilesDir(Environment.DIRECTORY_MOVIES)
                            : mime.startsWith("image/")
                            ? getExternalFilesDir(Environment.DIRECTORY_PICTURES)
                            : getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS);
                    File dir = new File(base != null ? base : getFilesDir(), "Iris");
                    if (!dir.exists()) dir.mkdirs();
                    targetFile = new File(dir, completeName(name, mime));
                    os = new FileOutputStream(targetFile);
                    place = PLACE_PRIVATE;
                } catch (Throwable t) {
                    os = null;
                    toast("保存失败：存储不可写");
                }
            }
        }

        @JavascriptInterface
        public void note(String msg) { toast(msg); }

        @JavascriptInterface
        public synchronized void append(String chunk) {
            if (os == null || chunk == null) return;
            try {
                byte[] data = Base64.decode(chunk, Base64.DEFAULT);
                os.write(data);
                bytes += data.length;
            } catch (Throwable ignored) {
            }
        }

        @JavascriptInterface
        public synchronized void finish() {
            if (os == null) return;
            try { os.flush(); } catch (Throwable ignored) { }
            try { os.close(); } catch (Throwable ignored) { }
            os = null;

            final String fName = name;
            final String fMime = mime;
            final long fBytes = bytes;
            final Uri outUri = targetUri;
            final File outFile = targetFile;
            targetUri = null;
            targetFile = null;

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                if (outUri != null) publishPending(outUri);
                ui.post(() -> onSaved(fName, fMime, outUri, fBytes));
                return;
            }

            if (outFile == null) return;
            if (outFile.length() <= 0) {
                outFile.delete();
                return;
            }
            if (isMedia(fMime)) {
                MediaScannerConnection.scanFile(MainActivity.this,
                        new String[]{outFile.getAbsolutePath()}, new String[]{fMime},
                        (path, scanned) -> ui.post(() -> onSaved(fName, fMime, scanned, fBytes)));
            } else {
                ui.post(() -> onSaved(fName, fMime, null, fBytes));
            }
        }

        @JavascriptInterface
        public synchronized void abort() {
            closeAndDiscard();
        }

        /* ================= 坚果云 WebDAV 代理 =================
           页面里 fetch 会被 CORS 掐断（坚果云不回 Access-Control-Allow-Origin），
           所以 HTTP 全部在这里代发，结果用 window.__irisCloudResult 回传页面。 */
        @JavascriptInterface
        public void cloud(final String id, final String method, final String url,
                          final String auth, final String bodyB64) {
            new Thread(() -> {
                int status = 0;
                String b64 = "";
                boolean ok = false;
                HttpURLConnection conn = null;
                try {
                    conn = (HttpURLConnection) new URL(url).openConnection();
                    conn.setRequestMethod(method == null || method.isEmpty() ? "GET" : method);
                    conn.setConnectTimeout(15000);
                    conn.setReadTimeout(30000);
                    conn.setInstanceFollowRedirects(true);
                    conn.setRequestProperty("Authorization", "Basic " + (auth == null ? "" : auth));
                    conn.setRequestProperty("User-Agent", "Iris/1.0 (Android)");
                    if (bodyB64 != null && !bodyB64.isEmpty() && !"GET".equalsIgnoreCase(method)) {
                        byte[] data = Base64.decode(bodyB64, Base64.DEFAULT);
                        conn.setDoOutput(true);
                        conn.setFixedLengthStreamingMode(data.length);
                        OutputStream os = conn.getOutputStream();
                        os.write(data);
                        os.flush();
                        os.close();
                    }
                    status = conn.getResponseCode();
                    ok = status > 0;
                    InputStream in = status >= 400 ? conn.getErrorStream() : conn.getInputStream();
                    if (in != null) {
                        java.io.ByteArrayOutputStream bos = new java.io.ByteArrayOutputStream();
                        byte[] buf = new byte[8192];
                        int n;
                        while ((n = in.read(buf)) > 0) bos.write(buf, 0, n);
                        in.close();
                        b64 = Base64.encodeToString(bos.toByteArray(), Base64.NO_WRAP);
                    }
                } catch (Throwable t) {
                    Log.w(TAG, "cloud request failed: " + t);
                } finally {
                    if (conn != null) conn.disconnect();
                }
                final int fStatus = status;
                final String fB64 = b64;
                final boolean fOk = ok;
                ui.post(() -> {
                    String js = "window.__irisCloudResult&&window.__irisCloudResult("
                            + JSONObject.quote(id) + "," + (fOk ? "true" : "false") + ","
                            + fStatus + "," + JSONObject.quote(fB64) + ")";
                    try { web.evaluateJavascript(js, null); } catch (Throwable ignored) { }
                });
            }, "iris-cloud").start();
        }

        private void closeAndDiscard() {
            try { if (os != null) os.close(); } catch (Throwable ignored) { }
            os = null;
            if (targetUri != null) {
                try { getContentResolver().delete(targetUri, null, null); } catch (Throwable ignored) { }
                targetUri = null;
            }
            if (targetFile != null) {
                try { targetFile.delete(); } catch (Throwable ignored) { }
                targetFile = null;
            }
        }
    }

    private static boolean isMedia(String mime) {
        return mime != null && (mime.startsWith("image/") || mime.startsWith("video/"));
    }

    /* ================= 保存完成后的原生小卡片（分享 / 打开） ================= */

    private void onSaved(String name, String mime, Uri uri, long bytes) {
        if (isFinishing() || isDestroyed()) return;
        if (web != null) web.performHapticFeedback(android.view.HapticFeedbackConstants.LONG_PRESS);
        showSavedCard(name, mime, uri, bytes);
    }

    private void showSavedCard(final String name, final String mime, final Uri uri, final long bytes) {
        if (root == null) return;
        cardTimer.removeCallbacksAndMessages(null);
        if (savedCard != null) {
            root.removeView(savedCard);
            savedCard = null;
        }

        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.HORIZONTAL);
        card.setGravity(Gravity.CENTER_VERTICAL);
        card.setPadding(dp(12), dp(10), dp(6), dp(10));

        GradientDrawable bg = new GradientDrawable();
        bg.setColor(CARD_BG);
        bg.setCornerRadius(dp(18));
        bg.setStroke(dp(1), 0x33FFFFFF);
        card.setBackground(bg);
        card.setElevation(dp(12));

        Bitmap thumb = loadThumb(uri, dp(56));
        if (thumb != null) {
            ImageView iv = new ImageView(this);
            iv.setImageBitmap(thumb);
            iv.setScaleType(ImageView.ScaleType.CENTER_CROP);
            GradientDrawable round = new GradientDrawable();
            round.setColor(0xFF24242A);
            round.setCornerRadius(dp(10));
            iv.setBackground(round);
            iv.setClipToOutline(true);
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(dp(44), dp(44));
            lp.rightMargin = dp(10);
            card.addView(iv, lp);
        }

        LinearLayout texts = new LinearLayout(this);
        texts.setOrientation(LinearLayout.VERTICAL);
        TextView t1 = new TextView(this);
        String where;
        if (uri == null) where = place == PLACE_PRIVATE ? "已保存到应用私有目录 · 相册不可见" : "已保存 · Iris";
        else if (place == PLACE_DOWNLOAD) where = "已保存到下载目录 · Iris";
        else where = "已保存到相册 · " + placeText;
        t1.setText(where);
        t1.setTextColor(TXT);
        t1.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f);
        t1.setTypeface(t1.getTypeface(), android.graphics.Typeface.BOLD);
        TextView t2 = new TextView(this);
        t2.setText(shortName(name) + "  ·  " + sizeText(bytes));
        t2.setTextColor(SUB);
        t2.setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f);
        t2.setSingleLine(true);
        t2.setEllipsize(android.text.TextUtils.TruncateAt.MIDDLE);
        texts.addView(t1);
        texts.addView(t2);
        LinearLayout.LayoutParams tlp = new LinearLayout.LayoutParams(0,
                ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        card.addView(texts, tlp);

        if (uri != null) {
            TextView share = new TextView(this);
            share.setText("分享");
            share.setTextColor(ACCENT);
            share.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f);
            share.setPadding(dp(10), dp(8), dp(10), dp(8));
            share.setOnClickListener(v -> {
                hideCard();
                shareUri(name, mime, uri);
            });
            card.addView(share);
            card.setOnClickListener(v -> {
                hideCard();
                openUri(mime, uri);
            });
        }

        TextView close = new TextView(this);
        close.setText("✕");
        close.setTextColor(SUB);
        close.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f);
        close.setPadding(dp(10), dp(8), dp(10), dp(8));
        close.setOnClickListener(v -> hideCard());
        card.addView(close);

        FrameLayout.LayoutParams lp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.gravity = Gravity.BOTTOM;
        lp.setMargins(dp(12), 0, dp(12), dp(18));
        card.setLayoutParams(lp);
        card.setAlpha(0f);
        card.setTranslationY(dp(26));

        root.addView(card);
        savedCard = card;
        card.animate().alpha(1f).translationY(0f).setDuration(220).start();

        cardTimer.postDelayed(this::hideCard, 7000);
    }

    private void hideCard() {
        final View card = savedCard;
        savedCard = null;
        if (card == null || root == null) return;
        card.animate().alpha(0f).translationY(dp(26)).setDuration(180)
                .withEndAction(() -> root.removeView(card)).start();
    }

    private void shareUri(String name, String mime, Uri uri) {
        try {
            Intent send = new Intent(Intent.ACTION_SEND);
            send.setType(mime == null ? "*/*" : mime);
            send.putExtra(Intent.EXTRA_STREAM, uri);
            send.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            startActivity(Intent.createChooser(send, "分享 " + shortName(name)));
        } catch (Throwable t) {
            toast("没有可用的分享应用");
        }
    }

    private void openUri(String mime, Uri uri) {
        try {
            Intent view = new Intent(Intent.ACTION_VIEW);
            view.setDataAndType(uri, mime);
            view.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            startActivity(view);
        } catch (Throwable t) {
            toast("没有能打开它的应用");
        }
    }

    private Bitmap loadThumb(Uri uri, int targetPx) {
        if (uri == null || !"content".equals(uri.getScheme())) return null;
        InputStream in = null;
        try {
            in = getContentResolver().openInputStream(uri);
            if (in == null) return null;
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inJustDecodeBounds = true;
            BitmapFactory.decodeStream(in, null, opts);
            in.close();
            if (opts.outWidth <= 0) return null;

            int sample = 1;
            while (opts.outWidth / sample > targetPx * 2) sample *= 2;

            in = getContentResolver().openInputStream(uri);
            BitmapFactory.Options o2 = new BitmapFactory.Options();
            o2.inSampleSize = sample;
            return BitmapFactory.decodeStream(in, null, o2);
        } catch (Throwable t) {
            return null;
        } finally {
            try { if (in != null) in.close(); } catch (Throwable ignored) { }
        }
    }

    private static String shortName(String name) {
        if (name == null) return "";
        return name.length() > 26 ? name.substring(0, 12) + "…" + name.substring(name.length() - 8) : name;
    }

    private static String sizeText(long bytes) {
        if (bytes >= 1024 * 1024) return String.format(java.util.Locale.US, "%.1f MB", bytes / 1048576f);
        if (bytes >= 1024) return String.format(java.util.Locale.US, "%.0f KB", bytes / 1024f);
        return bytes + " B";
    }

    private int dp(float v) {
        return Math.round(v * getResources().getDisplayMetrics().density);
    }

    private void toast(String msg) {
        ui.post(() -> Toast.makeText(MainActivity.this, msg, Toast.LENGTH_SHORT).show());
    }
}
