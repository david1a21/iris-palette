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
    'uniform float u_edge;',      // 边缘折射（px）
    'uniform float u_rim;',       // rim 高光
    'uniform float u_tint;',      // 压暗染色
    'uniform float u_light;',     // 整体提亮
    'uniform float u_corner;',    // 四角额外折射（px）
    'uniform float u_ripple;',    // 边缘细波纹（px）
    'varying vec2 v;',

    // ── 三个 SDF，写法照抄上游 container.js 的 roundedRectDistance / circleDistance / pillDistance ──
    'float roundedRectDistance(vec2 coord, vec2 size, float radius){',
    '  vec2 center = size*0.5;',
    '  vec2 pixelCoord = coord*size;',
    '  vec2 toCorner = abs(pixelCoord - center) - (center - radius);',
    '  float outsideCorner = length(max(toCorner, 0.0));',
    '  float insideCorner = min(max(toCorner.x, toCorner.y), 0.0);',
    '  return outsideCorner + insideCorner - radius;',
    '}',
    'float circleDistance(vec2 coord, vec2 size, float radius){',
    '  vec2 center = vec2(0.5,0.5);',
    '  return length(coord*size - center*size) - radius;',
    '}',
    'bool isPill(vec2 size, float radius){',
    '  return abs(radius - size.y*0.5) < 2.0 && size.x > size.y + 4.0;',
    '}',
    'bool isCircle(vec2 size, float radius){',
    '  float m = min(size.x, size.y);',
    '  return abs(radius - m*0.5) < 1.5 && abs(size.x - size.y) < 4.0;',
    '}',
    'float pillDistance(vec2 coord, vec2 size, float radius){',
    '  vec2 center = size*0.5;',
    '  vec2 pixelCoord = coord*size;',
    '  vec2 a = vec2(radius, center.y);',
    '  vec2 b = vec2(size.x - radius, center.y);',
    '  vec2 axis = b - a;',
    '  float len2 = dot(axis,axis);',
    '  if (len2 > 0.0) {',
    '    float t = clamp(dot(pixelCoord - a, axis)/len2, 0.0, 1.0);',
    '    return length(pixelCoord - (a + t*axis)) - radius;',
    '  }',
    '  return length(pixelCoord - center) - radius;',
    '}',
    'vec2 pillNormal(vec2 coord, vec2 size, float radius){',
    '  vec2 pixelCoord = coord*size;',
    '  vec2 a = vec2(radius, size.y*0.5);',
    '  vec2 b = vec2(size.x - radius, size.y*0.5);',
    '  vec2 axis = b - a;',
    '  float len2 = dot(axis,axis);',
    '  vec2 np = pixelCoord - a;',
    '  if (len2 > 0.0) {',
    '    float t = clamp(dot(np,axis)/len2, 0.0, 1.0);',
    '    np = pixelCoord - (a + t*axis);',
    '  }',
    '  return length(np) > 0.0 ? normalize(np) : vec2(0.0,1.0);',
    '}',

    // 上游的 sampledGradient：在玻璃背后上/中/下各取一行，混成「这层玻璃自己的厚度色」。
    // 有它颜色才会跟着照片走；没有它就永远是一块灰玻璃。
    'vec3 gradientAt(vec2 c){',
    '  float bx = u_rect.x/u_vp.x;',
    '  float bw = u_rect.z/u_vp.x;',
    '  float ty = clamp((u_rect.y + u_rect.w*0.12)/u_vp.y, 0.0, 1.0);',
    '  float my = clamp((u_rect.y + u_rect.w*0.50)/u_vp.y, 0.0, 1.0);',
    '  float by = clamp((u_rect.y + u_rect.w*0.88)/u_vp.y, 0.0, 1.0);',
    '  vec3 tC = vec3(0.0); vec3 mC = vec3(0.0); vec3 bC = vec3(0.0);',
    '  for (int k=0;k<7;k++){',
    '    float fx = clamp(bx + bw*(0.12 + 0.76*float(k)/6.0), 0.0, 1.0);',
    '    tC += texture2D(u_image, vec2(fx, ty)).rgb;',
    '    mC += texture2D(u_image, vec2(fx, my)).rgb;',
    '    bC += texture2D(u_image, vec2(fx, by)).rgb;',
    '  }',
    '  tC /= 7.0; mC /= 7.0; bC /= 7.0;',
    '  if (c.y < 0.5) return mix(tC, mC, c.y*2.0);',
    '  return mix(mC, bC, (c.y-0.5)*2.0);',
    '}',

    'void main(){',
    '  vec2 c = v;',
    '  vec2 px = c * u_res;',
    '  float sd; vec2 n;',
    '  if (isPill(u_res, u_radius)) { sd = pillDistance(c,u_res,u_radius); n = pillNormal(c,u_res,u_radius); }',
    '  else if (isCircle(u_res, u_radius)) { sd = circleDistance(c,u_res,u_radius); n = normalize(px - u_res*0.5 + 1e-5); }',
    '  else { sd = roundedRectDistance(c,u_res,u_radius); n = normalize(px - u_res*0.5 + 1e-5); }',
    '  float d = max(-sd, 0.0);',
    '  float hi = max(u_res.x, u_res.y);',

    // 三段衰减（上游 baseIntensity / edgeIntensity / rimIntensity）
    '  float baseI = 1.0 - exp(-d/(hi*0.26));',
    '  float edgeI = exp(-d/(hi*0.055));',
    '  float rimI  = exp(-d/(hi*0.018));',

    // cornerBoost：四角往外的额外掰弯，苹果玻璃最容易认出来的就是这圈
    '  float cornerDist = max(min(c.x, 1.0-c.x), min(c.y, 1.0-c.y)) * min(u_res.x,u_res.y);',
    '  float cornerI = exp(-cornerDist*0.30);',

    // ripple：沿边缘一圈 sin 波纹，垂直于法线，玻璃才不是一块死平的塑料
    '  vec2 perp = vec2(-n.y, n.x);',
    '  float ripI = sin(d/(min(u_res.x,u_res.y))*25.0) * rimI;',

    // 位移单位是屏幕 px：edge 越大，边缘背后画面被拽得越狠。
    // 上一版只有 4px，等于什么都没做——这就是「只是换了个透明度」的来源。
    '  vec2 off = n * (edgeI*u_edge + rimI*u_rim*0.30 + baseI*hi*0.012)',
    '           + n * (cornerI*u_corner)',
    '           + perp * (ripI*u_ripple);',

    // 真正的折射还得有「透镜」：边缘把整块背后的画面往中心吸，
    // 内容在边上被压成一道细条，眼睛才认得出是玻璃而不是半透明色块。
    '  vec2 uv0 = (u_rect.xy + c*u_rect.zw) / u_vp;',
    '  vec2 ctr = (u_rect.xy + u_rect.zw*0.5) / u_vp;',
    '  float lensK = 1.0 - edgeI*0.30;',
    '  vec2 uv = ctr + (uv0 - ctr)*lensK + off/u_vp;',

    // 9×9 高斯（上游 13×13，手机上砍一点核，观感差别很小）
    '  vec4 bc = vec4(0.0);',
    '  float tw = 0.0;',
    '  float sig = max(u_blur*(1.0 - 0.78*edgeI), 0.7);',
    '  vec2 texel = 1.0/u_vp * sig * 0.5;',
    '  for(int i=-4;i<=4;i++){',
    '    for(int j=-4;j<=4;j++){',
    '      float dd = length(vec2(float(i),float(j)));',
    '      if(dd>4.0) continue;',
    '      float w = exp(-(dd*dd)/(2.0*sig*sig));',
    '      bc += texture2D(u_image, uv + vec2(float(i),float(j))*texel) * w;',
    '      tw += w;',
    '    }',
    '  }',
    '  bc /= tw;',

    // 色散：边缘 R/B 各向反向掰一点，玻璃边缘才会出现那条细细的彩边。
    '  float disp = edgeI*1.4;',
    '  vec2 dv = n*disp/u_vp;',
    '  vec3 rb = bc.rgb;',
    '  rb.r = texture2D(u_image, uv + dv).r;',
    '  rb.b = texture2D(u_image, uv - dv).b;',
    '  rb = mix(bc.rgb, rb, smoothstep(0.35,0.95,edgeI)*0.85);',

    '  vec3 base = rb;',
    '  base = mix(base, gradientAt(c), u_tint*0.30);',          // 厚度色
    '  base = mix(base, vec3(0.055,0.065,0.09), u_tint);',      // 压暗，白字才站得住
    '  base *= u_light;',
    '  base *= 0.90 + 0.22*(1.0 - c.y);',                       // 上亮下暗
    '  base += vec3(1.0) * rimI * 0.22 * u_rim;',
    '  base += vec3(1.0) * pow(edgeI, 3.0) * 0.30 * u_rim;',                          // 紧边一圈亮弧
    '  base += vec3(1.0) * smoothstep(8.0,1.0,d) * smoothstep(0.0,1.5,d) * 0.05;', // 外侧柔光
    '  base *= 1.0 - smoothstep(2.0,0.0,d) * 0.28;',                                 // 贴边一道暗线
    '  base += vec3(1.0) * smoothstep(2.0,0.0,d) * 0.10;',      // 1px 内描边
    '  float streak = smoothstep(0.30,0.0,abs(c.y - 0.20)) * 0.10 * u_rim;',   // 顶部横光
    '  float diag = smoothstep(0.10,0.0,abs((c.x*0.55 + c.y*0.45) - 0.22)) * 0.05 * u_rim;', // 斜向反光
    '  base += vec3(1.0) * (streak + diag);',

    '  float mask = 1.0 - smoothstep(-1.0, 0.6, sd);',
    '  gl_FragColor = vec4(base, mask);',
    '}'
  ].join('\n');

  var PARAMS = { blur: 5, edge: 0.34, rim: 0.55, tint: 0.22, light: 1.10, corner: 0.09, ripple: 0.022, dpr: 1.5 };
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
    /* 采样源必须是「当前照片本身」。之前从 #gl 拷帧是个彻底的错误：
       #gl 的 drawing buffer 取回来是另一幅画面（抽象示意），跟屏幕上那张照片
       根本对不上，于是玻璃边缘再怎么掰也掰不到照片——看起来就只剩一层半透明膜。
       直接用 LIVE.still（Image / ImageBitmap / canvas）才是屏幕上的那张图。 */
    var src = null;
    try { if (typeof LIVE !== 'undefined' && LIVE) src = LIVE.still || LIVE.fullSource || null; } catch (e) {}
    if (!src) src = document.getElementById('gl');
    if (!src) return;
    var sw = src.width || src.naturalWidth, sh = src.height || src.naturalHeight;
    if (!sw || !sh) return;
    var sc = Math.max(W / sw, H / sh);        // cover：宁可裁掉也要铺满
    var dw = sw * sc, dh = sh * sc;
    coverCtx.drawImage(src, (W - dw) / 2, (H - dh) / 2, dw, dh);
    coverDirty = true; window.__igCover = cover;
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
      light: gl.getUniformLocation(pr, 'u_light'),
      corner: gl.getUniformLocation(pr, 'u_corner'),
      ripple: gl.getUniformLocation(pr, 'u_ripple')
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
    gl.uniform1f(this.u.edge, P.edge * Math.min(r.w, r.h));   // 折射幅度按自身短边算，控件大小不同也不会失衡
    gl.uniform1f(this.u.rim, P.rim);
    gl.uniform1f(this.u.tint, P.tint);
    gl.uniform1f(this.u.light, P.light);
    gl.uniform1f(this.u.corner, P.corner * Math.min(r.w, r.h));
    gl.uniform1f(this.u.ripple, P.ripple * Math.min(r.w, r.h));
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
    ['.topbar',  0,  { tint: 0.30, blur: 6,  rim: 0.70, light: 1.08, edge: 0.55, corner: 0.14 }],
    ['.dock',    0,  { tint: 0.56, blur: 18, rim: 0.30, light: 0.98, edge: 0.14, corner: 0.02 }],
    ['.zoomctl', 0,  { tint: 0.26, blur: 5,  rim: 0.48, edge: 0.55, corner: 0.12 }],
    ['.ip-hud',  0,  { tint: 0.26, blur: 5,  rim: 0.46, edge: 0.36, corner: 0.09 }],
    ['.cmp',     0,  { tint: 0.24, blur: 5,  rim: 0.40, edge: 0.55, corner: 0.12 }],
    ['.toast',   0,  { tint: 0.34, blur: 6,  rim: 0.40, edge: 0.32, corner: 0.07 }]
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
