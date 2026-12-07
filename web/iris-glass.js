/* Iris · 真折射玻璃（shader 内核源自 dashersw/liquid-glass-js，MIT）
   ---------------------------------------------------------------
   那套库的做法是「抓整页截图当纹理，再用边缘法线去掰 uv」，所以边缘真的会
   把背后的画面压弯，而不像 backdrop-filter 那样只会糊一层灰。

   用到 Iris 上做了三处关键改造：
   1) 不抓整页（Iris 页面 4 万行 + 满屏 WebGL，html2canvas 会直接拖死）。
      采样源改成「当前照片按 cover 铺满视口的 96×~ 覆盖图」，直接从 GL 画布
      drawImage 过来。玻璃只需要背后是照片，不需要整页。
   2) 每块玻璃渲染到自己的小画布，分辨率按 dpr 1.5 封顶，模糊不是逐像素
      精细活，省下来的都是帧率。
   3) 只在「照片变了 / 尺寸变了」时重绘一帧，界面静止时零开销。

   参数是照 Apple 那层玻璃的手感调的：边缘 6% 高度的内挤、rim 一圈白高光、
   顶部略亮底部略暗、tint 压到 0.4 让白字能读，再加 1px 内描边。 */
(function () {
  if (!window.WebGLRenderingContext) return;

  var VS = 'attribute vec2 a;varying vec2 v;void main(){v=vec2(a.x*0.5+0.5,0.5-a.y*0.5);gl_Position=vec4(a,0,1);}';

  var FS = [
    'precision mediump float;',
    'uniform sampler2D u_image;',
    'uniform vec2 u_res;',        // 本块玻璃的像素尺寸
    'uniform float u_radius;',    // 圆角（同上尺度）
    'uniform vec2 u_vp;',         // 视口 CSS 尺寸
    'uniform vec4 u_rect;',       // 玻璃在视口里的位置 x,y,w,h
    'uniform float u_blur;',
    'uniform float u_edge;',      // 边缘折射强度（占高度比例）
    'uniform float u_rim;',       // rim 高光强度
    'uniform float u_tint;',      // 压暗染色
    'uniform float u_light;',     // 整体提亮
    'varying vec2 v;',

    'float rr(vec2 c, vec2 s, float r){',
    '  vec2 p = c*s - s*0.5;',
    '  vec2 q = abs(p) - (s*0.5 - r);',
    '  return length(max(q,0.0)) + min(max(q.x,q.y),0.0) - r;',
    '}',

    'void main(){',
    '  vec2 c = v;',
    '  vec2 px = c * u_res;',
    '  float sd = rr(c, u_res, u_radius);',   // <0 在内部
    '  float d = max(-sd, 0.0);',             // 距边缘的像素，越大越靠里
    '  vec2 p = px - u_res*0.5;',
    '  vec2 n = normalize(p + vec2(1e-5));',   // 由中心指向外的法线

    // 三段衰减：edge 挤、rim 一圈白光、corner 转角额外
    '  float hi = max(u_res.x, u_res.y);',
    '  float edgeI = exp(-d / (hi*0.055));',
    '  float rimI  = exp(-d / (hi*0.020));',
    '  vec2 off = n * (edgeI * u_edge + rimI * u_rim * 0.35);',

    // 视口坐标 → 采样，位移作用在视口空间，这样边缘才会真的「压弯」背景
    '  vec2 vpp = u_rect.xy + c*u_rect.zw + off;',
    '  vec2 uv = vpp / u_vp;',

    // 9×9 高斯：模糊是玻璃的底味，但核不能大，不然手机扛不住
    '  vec4 col = vec4(0.0);',
    '  float tw = 0.0;',
    '  float sig = max(u_blur, 0.6);',
    '  vec2 texel = 1.0/u_vp * sig * 0.5;',
    '  for(int i=-4;i<=4;i++){',
    '    for(int j=-4;j<=4;j++){',
    '      float dd = length(vec2(float(i),float(j)));',
    '      if(dd>4.0) continue;',
    '      float w = exp(-(dd*dd)/(2.0*sig*sig));',
    '      col += texture2D(u_image, uv + vec2(float(i),float(j))*texel) * w;',
    '      tw += w;',
    '    }',
    '  }',
    '  col /= tw;',

    // 深色玻璃：压暗 + 提一点冷调，白字才站得住
    '  vec3 base = col.rgb;',
    '  base = mix(base, vec3(0.055,0.065,0.09), u_tint);',
    '  base *= u_light;',

    // 立体：上亮下暗，这是 Apple 那层玻璃最容易被忽略的一条
    '  base *= 0.90 + 0.22*(1.0 - c.y);',

    // rim 白高光 + 1px 内描边，玻璃才「立」起来而不是一片暗雾
    '  base += vec3(1.0) * rimI * 0.16 * u_rim;',
    '  base += vec3(1.0) * smoothstep(2.0,0.0,d) * 0.10;',

    '  float mask = 1.0 - smoothstep(-1.0, 0.6, sd);',
    '  gl_FragColor = vec4(base, mask);',
    '}'
  ].join('\n');

  var PARAMS = { blur: 8, edge: 0.055, rim: 0.55, tint: 0.40, light: 1.10, dpr: 1.5 };
  window.__irisGlassFxParams = PARAMS;

  /* 采样源：照片按 cover 铺满视口。GL 画布开了 preserveDrawingBuffer，
     所以随时可以 drawImage 拷出来，不需要跟渲染时序较劲。 */
  var cover = document.createElement('canvas');
  var coverCtx = cover.getContext('2d');
  var coverDirty = true;

  function capture() {
    var W = Math.round(window.innerWidth), H = Math.round(window.innerHeight);
    if (cover.width !== W || cover.height !== H) { cover.width = W; cover.height = H; }
    coverCtx.clearRect(0, 0, W, H);
    var src = document.getElementById('gl');
    if (!src || !src.width) return;
    var sw = src.width, sh = src.height;
    var sc = Math.max(W / sw, H / sh);        // cover：宁可裁掉也要铺满
    var dw = sw * sc, dh = sh * sc;
    coverCtx.drawImage(src, (W - dw) / 2, (H - dh) / 2, dw, dh);
    coverDirty = true;
  }

  var surfaces = [];

  function compile(gl, src, type) {
    var s = gl.createShader(type);
    gl.shaderSource(s, src); gl.compileShader(s);
    if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) {
      if (window.console) console.warn('glass shader', gl.getShaderInfoLog(s));
      return null;
    }
    return s;
  }

  function Surface(el, radius, opts) {
    this.el = el;
    this.radius = radius;
    // 每块玻璃可以有自己的厚度：顶栏要通透，底部面板要压深才看得清字
    this.p = opts ? Object.assign({}, PARAMS, opts) : PARAMS;
    if (!radius) {
      // 圆角从元素自身读，别硬编码：顶栏/面板/胶囊各不一样，猜错折射边就歪
      var cs = getComputedStyle(el);
      var br = parseFloat(cs.borderTopLeftRadius) || 12;
      if (cs.borderTopLeftRadius.indexOf('%') >= 0) br = Math.min(el.offsetWidth, el.offsetHeight) * br / 100;
      radius = br;
    }
    var cv = document.createElement('canvas');
    cv.className = 'ig-canvas';
    this.cv = cv;
    el.insertBefore(cv, el.firstChild);

    var gl = cv.getContext('webgl', { alpha: true, premultipliedAlpha: true, antialias: false, depth: false, stencil: false });
    if (!gl) { cv.remove(); return; }
    this.gl = gl;

    var vs = compile(gl, VS, gl.VERTEX_SHADER);
    var fs = compile(gl, FS, gl.FRAGMENT_SHADER);
    if (!vs || !fs) { cv.remove(); return; }
    var pr = gl.createProgram();
    gl.attachShader(pr, vs); gl.attachShader(pr, fs); gl.linkProgram(pr);
    if (!gl.getProgramParameter(pr, gl.LINK_STATUS)) { cv.remove(); return; }
    gl.useProgram(pr);
    this.pr = pr;

    var buf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, -1, 1, 1, -1, 1, 1]), gl.STATIC_DRAW);
    var loc = gl.getAttribLocation(pr, 'a');
    gl.enableVertexAttribArray(loc);
    gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);

    this.u = {
      image: gl.getUniformLocation(pr, 'u_image'),
      res: gl.getUniformLocation(pr, 'u_res'),
      radius: gl.getUniformLocation(pr, 'u_radius'),
      vp: gl.getUniformLocation(pr, 'u_vp'),
      rect: gl.getUniformLocation(pr, 'u_rect'),
      blur: gl.getUniformLocation(pr, 'u_blur'),
      edge: gl.getUniformLocation(pr, 'u_edge'),
      rim: gl.getUniformLocation(pr, 'u_rim'),
      tint: gl.getUniformLocation(pr, 'u_tint'),
      light: gl.getUniformLocation(pr, 'u_light')
    };

    this.tex = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, this.tex);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);

    surfaces.push(this);
    this.resize();
  }

  Surface.prototype.resize = function () {
    var el = this.el, cv = this.cv, gl = this.gl;
    if (!gl) return;
    var r = el.getBoundingClientRect();
    if (r.width < 4 || r.height < 4) { cv.style.display = 'none'; return; }
    var dpr = Math.min(this.p.dpr || PARAMS.dpr, window.devicePixelRatio || 1);
    var w = Math.round(r.width * dpr), h = Math.round(r.height * dpr);
    if (cv.width !== w || cv.height !== h) {
      cv.width = w; cv.height = h;
      gl.viewport(0, 0, w, h);
      this.needUpload = true;
    }
    cv.style.display = 'block';
    this.rect = { x: r.left, y: r.top, w: r.width, h: r.height };
    this.dirty = true;
  };

  Surface.prototype.draw = function () {
    var gl = this.gl; if (!gl) return;
    var r = this.rect || {}; if (!r.w) return;
    if (coverDirty || this.needUpload) {
      gl.bindTexture(gl.TEXTURE_2D, this.tex);
      gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, true);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, cover);
      this.needUpload = false;
    }
    gl.useProgram(this.pr);
    gl.uniform1i(this.u.image, 0);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, this.tex);
    gl.uniform2f(this.u.res, this.cv.width, this.cv.height);
    gl.uniform1f(this.u.radius, this.radius * (this.cv.width / (r.w || 1)));
    gl.uniform2f(this.u.vp, cover.width, cover.height);
    gl.uniform4f(this.u.rect, r.x, r.y, r.w, r.h);
    var P = this.p;
    gl.uniform1f(this.u.blur, P.blur);
    gl.uniform1f(this.u.edge, P.edge * r.h);
    gl.uniform1f(this.u.rim, P.rim);
    gl.uniform1f(this.u.tint, P.tint);
    gl.uniform1f(this.u.light, P.light);
    gl.clearColor(0, 0, 0, 0);
    gl.clear(gl.COLOR_BUFFER_BIT);
    gl.drawArrays(gl.TRIANGLES, 0, 6);
    this.dirty = false;
  };

  var rafPending = false;
  function schedule() {
    if (rafPending) return;
    rafPending = true;
    requestAnimationFrame(function () {
      rafPending = false;
      surfaces.forEach(function (s) {
        if (s.dirty) s.draw();
      });
      coverDirty = false;
    });
  }

  var TARGETS = [
    ['.topbar',  0,  { tint: 0.30, blur: 9,  rim: 0.66, light: 1.06 }],
    ['.dock',    0,  { tint: 0.68, blur: 15, rim: 0.34, light: 0.94 }],
    ['.zoomctl', 0,  { tint: 0.56, blur: 9,  rim: 0.44 }],
    ['.ip-hud',  0,  { tint: 0.52, blur: 9,  rim: 0.42 }],
    ['.cmp',     0,  { tint: 0.52, blur: 8,  rim: 0.34 }],
    ['.toast',   0,  { tint: 0.62, blur: 8,  rim: 0.36 }]
  ];

  function build() {
    var h = document.documentElement;
    if (!h.classList.contains('lg-fx')) h.classList.add('lg-fx');
    TARGETS.forEach(function (t) {
      document.querySelectorAll(t[0]).forEach(function (el) {
        if (el.__igSurf) return;
        var rad = t[1];
        el.__igSurf = new Surface(el, rad, t[2]);
      });
    });
    capture();
    surfaces.forEach(function (s) { s.resize(); });
    schedule();
  }

  /* 照片一变就重采一次；调色拖拽时按 260ms 节流，静止时完全不跑 */
  var capTimer = 0;
  function requestCapture() {
    clearTimeout(capTimer);
    capTimer = setTimeout(function () { capture(); schedule(); }, 260);
  }

  window.__irisGlassRefresh = function (immediate) {
    if (immediate) { capture(); surfaces.forEach(function (s) { s.resize(); }); schedule(); }
    else requestCapture();
  };

  window.addEventListener('resize', function () {
    surfaces.forEach(function (s) { s.resize(); });
    capture(); schedule();
  });

  function boot() {
    build();
    var gl = document.getElementById('gl');
    if (gl) {
      // 主画布每帧都在重画，但玻璃不需要每帧跟着：节流一次就够了
      var loop = function () { requestCapture(); requestAnimationFrame(loop); };
      setTimeout(function () { requestAnimationFrame(loop); }, 800);
    }
    setInterval(function () { surfaces.forEach(function (s) { s.resize(); }); }, 900);
  }

  if (document.readyState === 'complete' || document.readyState === 'interactive') setTimeout(boot, 400);
  else window.addEventListener('load', function () { setTimeout(boot, 400); });
})();
