// 译幕注入脚本 —— 作用与 WatchTranslate 的内容脚本一致：
// 在原网页的视频上叠加双语字幕，播放仍由原视频自己完成。
// 另外给 video 挂一条 WebVTT 字幕轨：iOS 万一把视频接管进系统播放器，
// 页面上的覆盖层会看不见，这条轨就是字幕的备份。
//
// 2.9 改的是「怎么把声音拿到手」：
//   2.8 直接把正在播的那个 video 接到 Web Audio 上 —— 跨域数据被判成污染，
//   WebKit 按规范把这个元素静音，于是「本来有声音，开翻译后就没声音了」，
//   而且采到的也是静音。
//   2.9 改成：先探媒体域名给不给 CORS 头，
//     给 CORS  -> 直接接正在播的那个（数据干净，声音不受影响）
//     不给     -> 另开一个「影子 video」（同一份地址）去收音，
//                  正在播的那个一个字都不碰，声音绝对安全；
//                  影子采不到声音就交给原生侧去下载文件（见 MediaDownloader）。
(() => {
  if (window.__yimu) return;

  const MARK = '__yimu';
  let video = null;
  let overlay = null;
  let track = null;
  let cues = [];
  let vttURL = null;
  let wantShowing = false;
  let armHooked = false;

  const style = document.createElement('style');
  style.id = 'yimu-style';
  style.textContent = `
    #yimu-overlay{position:fixed;left:0;top:0;width:100%;z-index:2147483646;padding:10px 14px;
      text-align:center;pointer-events:none;font-family:-apple-system,BlinkMacSystemFont,sans-serif;
      background:linear-gradient(to top,rgba(0,0,0,.88),rgba(0,0,0,.55) 70%,rgba(0,0,0,0));
      transition:opacity .18s;opacity:0;box-sizing:border-box;visibility:hidden}
    #yimu-fs-mask{position:fixed;left:0;top:0;width:100vw;height:100vh;background:#000;z-index:2147483643}
    #yimu-overlay .yimu-zh{font-size:clamp(18px,4.6vw,30px);font-weight:650;line-height:1.42;
      color:#fff;text-shadow:0 1px 5px rgba(0,0,0,.95);word-break:break-word}
    #yimu-overlay .yimu-src{font-size:14px;line-height:1.4;color:#d8e6e8;margin-top:3px;
      text-shadow:0 1px 4px rgba(0,0,0,.95);word-break:break-word}
    #yimu-overlay .yimu-tip{font-size:13px;color:#ffd9a8;margin-top:2px}
    #yimu-hint{position:fixed;left:50%;bottom:calc(28px + env(safe-area-inset-bottom,0px));
      transform:translateX(-50%);z-index:2147483647;padding:10px 16px;border-radius:22px;
      background:rgba(8,20,26,.92);color:#dff6f2;font:600 14px -apple-system,sans-serif;
      border:1px solid rgba(255,255,255,.18);box-shadow:0 6px 24px rgba(0,0,0,.45)}
    video[data-yimu-block]{pointer-events:none !important;-webkit-user-select:none !important}
  `;
  (document.head || document.documentElement).appendChild(style);

  function hint(text) {
    let el = document.getElementById('yimu-hint');
    if (!text) { if (el) el.remove(); return; }
    if (!el) {
      el = document.createElement('div');
      el.id = 'yimu-hint';
      document.body.appendChild(el);
    }
    el.textContent = text;
    clearTimeout(el.__timer);
    el.__timer = setTimeout(() => el.remove(), 4000);
  }

  function bestVideo() {
    let best = null, score = -1;
    for (const v of document.querySelectorAll('video')) {
      if (v.mediaKeys || v.webkitKeys) continue;
      const r = v.getBoundingClientRect();
      if (r.width < 120 || r.height < 80) continue;
      let s = r.width * r.height;
      if (!v.paused) s += 1e7;
      if (v.currentTime > 0) s += 1e6;
      if (s > score) { score = s; best = v; }
    }
    return best;
  }

  function ensureOverlay() {
    if (overlay && overlay.isConnected) return overlay;
    if (!document.body) return null;
    overlay = document.createElement('div');
    overlay.id = 'yimu-overlay';
    overlay.innerHTML = '<div class="yimu-zh"></div><div class="yimu-src"></div>';
    // 挂到 body 上：position:fixed 才是相对视口。
    // 挂在视频的容器里，会被页面里的 transform / overflow 裁掉，字幕就跑到页面别处去了。
    document.body.appendChild(overlay);
    return overlay;
  }

  // 字幕盖贴着视频画面走：每帧按视频在视口里的位置更新
  function follow() {
    // 字幕盖必须挂在 body 上：position:fixed 才是相对视口。
    // 某些站会把 body 里的浮层挪进自己的容器（实测这条视频的播放器
    // 就把字幕盖挪进了 page-video），一旦那边有 transform / overflow，
    // 字幕就会被裁掉，全屏时更是直接跑到屏幕外 —— 一直盯住它，挪跑了就搬回来。
    if (overlay && overlay.parentElement !== document.body) {
      try { document.body.appendChild(overlay); } catch (e) {}
    }
    if (video && video.isConnected) {
      const r = video.getBoundingClientRect();
      const vw = window.innerWidth || document.documentElement.clientWidth || 0;
      const vh = window.innerHeight || document.documentElement.clientHeight || 0;
      const el = ensureOverlay();
      if (el) {
        const h = el.offsetHeight || 70;
        const inView = r.width > 1 && r.height > 1 && r.bottom > 0 && r.top < vh && r.right > 0 && r.left < vw;
        const left = Math.max(0, Math.min(r.left, Math.max(0, vw - 1)));
        const width = Math.max(80, Math.min(r.width, Math.max(80, vw - left)));
        el.style.left = left + 'px';
        el.style.width = width + 'px';
        el.style.top = Math.max(0, Math.min(r.bottom - h, Math.max(0, vh - h))) + 'px';
        // 2.24：自己全屏时字幕盖照常显示（它就贴在视频画面底下，
        // 位置比原生字幕条准）。原生那条留着当兜底。
        el.style.visibility = inView ? 'visible' : 'hidden';
      }
      paint();
    }
    requestAnimationFrame(follow);
  }

  // ================= 全屏：交给系统播放器，字幕靠 <track> 跟着走 =================
  // WatchTranslate 那套的关键不是自己画字幕，而是把译文挂成一条 <track> 字幕轨：
  // 点网页播放器的全屏 → 跳系统全屏 → 系统播放器自己认这条轨、自己把字幕画出来，
  // 所以字幕全程跟着画面走。我们就照这个来。
  //
  // 但网页里那层盖在系统全屏里是看不见的，所以进全屏前要把轨切成 showing，
  // 退出全屏再切回 hidden（平时由页面里那层盖显示，样式更好看）。
  let fsHome = null, fsNext = null, fsOn = false, fsDispatching = false;

  function cssFullscreen(on) {
    if (!video) return;
    if (on) {
      if (fsOn) return;
      fsOn = true;
      fsHome = video.parentElement;
      fsNext = video.nextSibling;
      const st = video.style;
      st.setProperty('position', 'fixed');
      st.setProperty('left', '0');
      st.setProperty('top', '0');
      st.setProperty('width', '100vw');
      st.setProperty('height', '100vh');
      st.setProperty('object-fit', 'contain');
      st.setProperty('background', '#000');
      st.setProperty('z-index', '2147483644');
      st.setProperty('margin', '0');
      document.body.appendChild(video);
      let mask = document.getElementById('yimu-fs-mask');
      if (!mask) {
        mask = document.createElement('div');
        mask.id = 'yimu-fs-mask';
        document.body.appendChild(mask);
      }
      document.documentElement.style.setProperty('overflow', 'hidden');
      // 字幕盖也搬到 body：跟着 body 走才是相对视口
      if (overlay && overlay.parentElement !== document.body) {
        try { document.body.appendChild(overlay); } catch (e) {}
      }
      try { const p = video.play(); if (p && p.catch) p.catch(function () {}); } catch (e) {}
      // 我们自己派发的 fullscreenchange，监听它的人别被绕进去
      try { fsDispatching = true; document.dispatchEvent(new Event('fullscreenchange')); } catch (e) {}
      finally { fsDispatching = false; }
      // 网页内全屏（备用路线）：告诉原生把界面收起来，字幕交给原生那条画
      nativePost({ t: 'fullscreen', on: true });
    } else {
      if (!fsOn) return;
      fsOn = false;
      const st = video.style;
      st.removeProperty('position'); st.removeProperty('left'); st.removeProperty('top');
      st.removeProperty('width'); st.removeProperty('height'); st.removeProperty('object-fit');
      st.removeProperty('background'); st.removeProperty('z-index'); st.removeProperty('margin');
      if (fsHome) {
        try { fsHome.insertBefore(video, fsNext); } catch (e) { document.body.appendChild(video); }
      }
      const mask = document.getElementById('yimu-fs-mask');
      if (mask) mask.remove();
      document.documentElement.style.removeProperty('overflow');
      try { fsDispatching = true; document.dispatchEvent(new Event('fullscreenchange')); } catch (e) {}
      finally { fsDispatching = false; }
      nativePost({ t: 'fullscreen', on: false });
    }
    paint();
  }

  // 2.24：全屏不让系统播放器接管网页视频。
  //
  // 2.21 试过「让系统播放器接管、字幕挂 <track>」这条路，2.23 真机实测不成立：
  //   · 全屏事件起来了（webkitbeginfullscreen）
  //   · 字幕轨 trackMode=showing、cue 也有（122 条）、src 是 data:text/vtt
  //   · 结果系统全屏里一个字都没画
  // 根因：WKWebView 根本不渲染 video 的字幕轨，
  // 系统播放器接管网页视频时也就没字幕可画（Safari 才行，WKWebView 不行）。
  //
  // 所以全屏我们自己接管：video 铺满整屏，字幕盖挂在 body 上跟着画面走，
  // 字幕保证看得见，也不用再赌系统播放器什么时候接管。
  // 想要「系统播放器 + 字幕全程跟着」就用译幕自带播放器（右上角 ▶）：
  // 它的字幕是画在播放器的 contentOverlayView 上，进系统全屏会一起带走。
  function watchFullscreen() {
    const proto = window.HTMLVideoElement && window.HTMLVideoElement.prototype;
    if (!proto) return;
    if (proto.__yimuFsHijack) return;
    proto.__yimuFsHijack = true;
    if (proto.requestFullscreen) {
      proto.requestFullscreen = function () { cssFullscreen(true); return Promise.resolve(); };
    }
    if (proto.exitFullscreen) {
      proto.exitFullscreen = function () { cssFullscreen(false); return Promise.resolve(); };
    }
    if (proto.webkitEnterFullscreen) {
      proto.webkitEnterFullscreen = function () { cssFullscreen(true); };
    }
    if (proto.webkitExitFullscreen) {
      proto.webkitExitFullscreen = function () { cssFullscreen(false); };
    }
    // 2.25：页面退出全屏有两条路。video 上的 exitFullscreen / webkitExitFullscreen
    // 上面已经接管了；还有 document.exitFullscreen() —— 这条以前没管。
    // 页面一点「退出全屏」，我们自己的 CSS 全屏还挂着，
    // 而页面自己的退出按钮早被铺满的 video 盖住了，人就卡在全屏里出不来。
    if (document.exitFullscreen) {
      document.exitFullscreen = function () { cssFullscreen(false); return Promise.resolve(); };
    }
    // documentElement.requestFullscreen()（整页全屏）也归我们管
    if (window.Element && window.Element.prototype && window.Element.prototype.requestFullscreen
        && !window.Element.prototype.__yimuFsHijack) {
      window.Element.prototype.__yimuFsHijack = true;
      window.Element.prototype.requestFullscreen = function () { cssFullscreen(true); return Promise.resolve(); };
    }
  }

  // 顶栏「全屏」按钮走这条：优先系统播放器，其次整页全屏，最后才是自己拼的 CSS 全屏。
  function nativeFullscreen() {
    if (!video) return 'none';
    // 2.24：顶栏「全屏」也走译幕自己的全屏。
    // 系统播放器那条路在 WKWebView 里没字幕（实测），不能拿它当默认。
    cssFullscreen(true);
    return 'css';
  }

  // 进系统全屏前就把字幕轨打开，系统播放器一接管就能画。
  // 只认「全屏按钮」：页面上随便点一下就把轨打开，页面里会多出一条系统字幕，没必要。
  function armForNativeFullscreen(event) {
    if (wantShowing) return;
    let hit = false;
    let el = event && event.target;
    for (let i = 0; el && i < 4; i++, el = el.parentElement) {
      const id = el.id || '';
      const cls = (el.getAttribute && el.getAttribute('class')) || '';
      const aria = (el.getAttribute && el.getAttribute('aria-label')) || '';
      const s = (id + ' ' + cls + ' ' + aria).toLowerCase();
      if (s.indexOf('fullscreen') >= 0 || s.indexOf('full-screen') >= 0
          || s.indexOf('full_screen') >= 0 || s.indexOf('全屏') >= 0) {
        hit = true;
        break;
      }
    }
    if (!hit) return;
    wantShowing = true;
    applyMode();
    // 万一用户没点全屏（只是个普通点击），2.5 秒后收回去
    setTimeout(function () {
      if (!video || !video.webkitDisplayingFullscreen) {
        wantShowing = false;
        applyMode();
      }
    }, 2500);
  }

  function stamp(t) {
    t = Math.max(0, Number(t) || 0);
    const h = Math.floor(t / 3600), m = Math.floor(t % 3600 / 60), s = t % 60;
    return (h ? h + ':' : '') + String(m).padStart(2, '0') + ':' + (s < 10 ? '0' : '') + s.toFixed(3);
  }

  // 字幕轨的显示状态：平时 hidden（页面字幕层负责显示），
  // iOS 把视频接管进系统播放器时切成 showing，由系统自己显示同一批字幕。
  function applyMode() {
    try {
      if (track && track.track) track.track.mode = wantShowing ? 'showing' : 'hidden';
    } catch (e) {}
  }

  function rebuildTrack() {
    if (!video) return;
    if (!track) {
      track = document.createElement('track');
      track.kind = 'subtitles';
      track.srclang = 'zh';
      track.label = '中文';
      // default：系统播放器默认就选中这条轨，用户不用再点一下 CC
      track.setAttribute('default', '');
      video.appendChild(track);
      track.addEventListener('load', applyMode);
    }
    let body = 'WEBVTT\n\n';
    for (const c of cues) {
      const text = (c.zh || '') + (c.src ? '\n' + c.src : '');
      body += stamp(c.s) + ' --> ' + stamp(c.e) + '\n' + text + '\n\n';
    }
    // src 必须是系统播放器也读得到的地址。
    // blob: URL 属于网页渲染进程，系统播放器在另一个进程里取不到，
    // 所以用 data: URL（自包含），全屏时它自己就能把字幕画出来。
    const url = 'data:text/vtt;charset=utf-8,' + encodeURIComponent(body);
    if (vttURL !== url) {
      track.src = url;
      vttURL = url;
    }
    applyMode();
  }

  function paint() {
    if (!video) return;
    const now = video.currentTime;
    let hit = cues.find(c => now >= c.s && now < c.e);
    if (!hit) {
      // 识别翻译比画面慢几秒的时候，退一步：
      // 只显示「已经开口」的那一条里最新的。
      // 绝不能拿还没说到的那一条 —— 画面一暂停，字幕就还在往前跳，看着跟画面对不上。
      let best = null;
      for (const c of cues) {
        if (c.s <= now && now - c.e <= 5) {
          if (!best || c.s > best.s) best = c;
        }
      }
      hit = best;
    }
    const el = ensureOverlay();
    if (!el) return;
    const zh = el.querySelector('.yimu-zh');
    const src = el.querySelector('.yimu-src');
    if (hit) {
      zh.textContent = hit.zh || '';
      src.textContent = hit.src || '';
      el.style.opacity = '1';
    } else {
      el.style.opacity = '0';
    }
  }

  function attach() {
    const found = bestVideo();
    if (!found) { hint('这页还没有可翻译的视频'); return false; }
    if (found === video) return true;
    video = found;
    video.setAttribute('data-yimu-block', '');
    video.setAttribute('playsinline', '');
    if (overlay) overlay.remove();
    overlay = null;
    ensureOverlay();
    rebuildTrack();
    watchFullscreen();
    // 视频不在当前视口里就滚过去，省得用户自己找
    try {
      const vr = video.getBoundingClientRect();
      const vh = window.innerHeight || 0;
      if (vr.bottom <= 0 || vr.top >= vh) {
        video.scrollIntoView({ block: 'center', inline: 'center' });
      }
    } catch (e) {}
    // 进系统全屏：把字幕轨切成 showing，系统播放器自己画字幕（WatchTranslate 那套）。
    // 网页里那层盖在系统全屏里看不见，全靠这条轨。
    video.addEventListener('webkitbeginfullscreen', () => {
      wantShowing = true;
      applyMode();
      nativePost({ t: 'fullscreen', on: true });
      try { document.dispatchEvent(new Event('fullscreenchange')); } catch (e) {}
    });
    video.addEventListener('webkitendfullscreen', () => {
      wantShowing = false;
      applyMode();
      nativePost({ t: 'fullscreen', on: false });
      paint();
    });
    // 用户点播放器的全屏按钮之前，先把轨打开 ——
    // 系统播放器是那一刻才创建的，它读的就是这个状态。
    if (!armHooked) {
      armHooked = true;
      document.addEventListener('touchend', armForNativeFullscreen, true);
      document.addEventListener('click', armForNativeFullscreen, true);
    }
    video.addEventListener('timeupdate', paint);
    video.addEventListener('seeked', paint);
    video.addEventListener('play', paint);
    video.addEventListener('pause', paint);
    video.addEventListener('seeking', () => {
      tapReset();
      nativePost({ t: 'reset' });
    });
    requestAnimationFrame(follow);
    paint();
    return true;
  }

  // ================= 页面内收音 =================

  let tapCtx = null, tapSource = null, tapProc = null;
  let tapEl = null;                 // 被接上 Web Audio 的那个元素（2.9 可能是影子）
  let tapOn = false, tapStarting = false, tapRate = 48000;
  let tapParts = [], tapSamples = 0, tapPeak = 0, tapQuiet = 0;
  let tapFrames = 0, tapMode = '', tapCors = null;
  let tapGestureHooked = false;

  function nativePost(obj) {
    try {
      const h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.yimu;
      if (h) { h.postMessage(obj); return true; }
    } catch (e) {}
    return false;
  }

  function tapReset() {
    tapParts = []; tapSamples = 0; tapPeak = 0; tapQuiet = 0;
  }

  function to16k(parts, n, rate) {
    const all = new Float32Array(n);
    let off = 0;
    for (const p of parts) { all.set(p, off); off += p.length; }
    const ratio = rate / 16000;
    const count = Math.floor(n / ratio);
    const out = new Int16Array(count);
    let from = 0;
    for (let i = 0; i < count; i++) {
      const to = Math.min(n, Math.round((i + 1) * ratio));
      let sum = 0;
      for (let j = from; j < to; j++) sum += all[j];
      const v = sum / Math.max(to - from, 1);
      out[i] = Math.round(Math.min(1, Math.max(-1, v)) * 32767);
      from = to;
    }
    return out;
  }

  function b64of(bytes) {
    let s = '';
    const step = 0x8000;
    for (let i = 0; i < bytes.length; i += step) {
      s += String.fromCharCode.apply(null, bytes.subarray(i, i + step));
    }
    return btoa(s);
  }

  function tapFlush() {
    const n = tapSamples;
    if (!n) return;
    const parts = tapParts, rate = tapRate, peak = tapPeak;
    tapReset();
    if (peak < 0.0015) return;              // 全是静音，不送
    const pcm = to16k(parts, n, rate);
    if (!pcm.length) return;
    const t = video ? video.currentTime : 0;
    nativePost({ t: 'pcm', b64: b64of(new Uint8Array(pcm.buffer)), time: t });
  }

  function handleFrames(chans, rate) {
    if (!tapOn) return;
    tapFrames++;
    const n = chans[0] ? chans[0].length : 0;
    if (!n) return;
    // 影子元素自己的播放状态才算数：正在播的那个暂停了也不影响影子
    const el = tapEl || video;
    if (!el || el.paused || el.seeking || el.ended) { tapReset(); return; }
    const data = new Float32Array(n);
    for (const ch of chans) {
      for (let i = 0; i < n; i++) data[i] += ch[i] / chans.length;
    }
    let e = 0;
    for (const x of data) e += x * x;
    const rms = Math.sqrt(e / Math.max(1, data.length));
    const seconds = data.length / rate;
    tapPeak = Math.max(tapPeak, rms);
    if (rms < 0.0015) tapQuiet += seconds; else tapQuiet = 0;
    tapParts.push(data); tapSamples += data.length;
    if ((tapSamples / rate > 1.5 && tapQuiet > 0.22) || tapSamples / rate >= 4.0) tapFlush();
  }

  function tapAudio(event) {
    const input = event.inputBuffer;
    const chans = [];
    for (let c = 0; c < input.numberOfChannels; c++) chans.push(input.getChannelData(c));
    handleFrames(chans, input.sampleRate);
  }

  const WORKLET_CODE = `
  class YimuTap extends AudioWorkletProcessor {
    process(inputs) {
      const input = inputs[0];
      if (input && input.length) {
        const chans = [];
        for (let c = 0; c < input.length; c++) chans.push(new Float32Array(input[c]));
        this.port.postMessage({ rate: sampleRate, chans: chans }, chans.map(c => c.buffer));
      }
      return true;
    }
  }
  registerProcessor('yimu-tap', YimuTap);
  `;

  async function makeWorklet(ctx) {
    if (!ctx.audioWorklet) return null;
    const url = URL.createObjectURL(new Blob([WORKLET_CODE], { type: 'application/javascript' }));
    try {
      await ctx.audioWorklet.addModule(url);
    } catch (e) {
      try { URL.revokeObjectURL(url); } catch (e2) {}
      return null;
    }
    let node = null;
    try {
      node = new AudioWorkletNode(ctx, 'yimu-tap', {
        numberOfInputs: 1, numberOfOutputs: 1,
        channelCount: 2, channelCountMode: 'explicit'
      });
    } catch (e) {
      node = null;
    }
    if (!node) { try { URL.revokeObjectURL(url); } catch (e2) {} return null; }
    node.port.onmessage = (event) => {
      const data = event.data || {};
      if (data.chans && data.rate) handleFrames(data.chans, data.rate);
    };
    setTimeout(() => { try { URL.revokeObjectURL(url); } catch (e2) {} }, 10000);
    return node;
  }

  // 探一下媒体域名给不给 CORS 头。
  // 不给的话数据就是「污染」的：WebKit 会把接上 Web Audio 的那个元素静音，
  // 采到的也是静音 —— 这正是 2.8「本来有声音，开翻译后就没声音了」的原因。
  function probeCORS(url) {
    return fetch(url, { method: 'GET', headers: { Range: 'bytes=0-1' }, cache: 'no-store' })
      .then(function (r) {
        return { ok: true, status: r.status, acao: r.headers.get('access-control-allow-origin') || '' };
      })
      .catch(function (e) {
        return { ok: false, error: String((e && e.message) || e) };
      });
  }

  // 影子元素：另开一个 video 播同一份地址，专门用来收音。
  // 正在播的那个一个字都不碰，所以声音绝对不会被影响。
  // useCORS=true 时带 crossOrigin='anonymous'：服务器给 CORS 头的话，
  // 数据是干净的，能实时收音；不给的话这个元素根本加载不了，
  // 我们就知道这条路走不通，马上转「下载文件」。
  function makeGhost(url, useCORS) {
    const g = document.createElement('video');
    g.muted = true;
    g.playsInline = true;
    g.setAttribute('playsinline', '');
    g.preload = 'auto';
    if (useCORS) g.crossOrigin = 'anonymous';
    g.src = url;
    return g;
  }

  function waitPlayable(el, ms) {
    return new Promise(function (resolve) {
      if (el.readyState >= 3) { resolve(true); return; }
      let done = false;
      const ok = function () { if (done) return; done = true; resolve(true); };
      const bad = function () { if (done) return; done = true; resolve(false); };
      el.addEventListener('loadeddata', ok, { once: true });
      el.addEventListener('error', bad, { once: true });
      setTimeout(bad, ms);
    });
  }

  // 浏览器可能因为「没有用户手势」不让 AudioContext 跑起来，
  // 这时候装个手势钩子：用户一碰页面就自动重开一次。
  function tapHookGesture() {
    if (tapGestureHooked) return;
    tapGestureHooked = true;
    const go = function () {
      if (tapOn || tapStarting) return;
      tapStarting = true;
      tapStartAsync();
    };
    document.addEventListener('touchend', go, true);
    document.addEventListener('click', go, true);
  }

  async function tapStartAsync() {
    const Context = window.AudioContext || window.webkitAudioContext;
    if (!Context) {
      nativePost({ t: 'tap', state: 'failed', why: 'no-audio-api', text: '这个浏览器不支持页面内收音' });
      return;
    }
    const mediaURL = video ? (video.currentSrc || video.src || '') : '';
    if (!mediaURL) {
      nativePost({ t: 'tap', state: 'failed', why: 'no-video', text: '页面里没找到视频地址' });
      return;
    }
    // 先探 CORS，决定是接正在播的那个还是另开影子
    tapCors = await probeCORS(mediaURL);
    const clean = !!(tapCors && tapCors.ok);
    tapMode = clean ? 'direct' : 'ghost';
    nativePost({ t: 'probe', cors: tapCors, mode: tapMode, mediaURL: mediaURL });

    let ctx = null;
    try {
      ctx = new Context();
      // 先把上下文跑起来，再碰元素。
      // 顺序反了的话，元素的音频会被改道进一个跑不动的上下文里，就哑了。
      const res = await Promise.race([
        ctx.resume().then(() => 'ok'),
        new Promise((r) => setTimeout(() => r('timeout'), 2500))
      ]);
      if (ctx.state !== 'running') {
        throw new Error(res === 'timeout' ? 'resume-timeout' : 'suspended');
      }

      // 采集节点先建好再建 source：一旦接上元素，音频就被改道了，
      // 这时候再失败就会把元素搞哑。
      let node = await makeWorklet(ctx);
      let nodeKind = 'worklet';
      if (!node && ctx.createScriptProcessor) {
        const proc = ctx.createScriptProcessor(4096, 2, 1);
        proc.onaudioprocess = tapAudio;
        node = proc;
        nodeKind = 'scriptprocessor';
      }
      if (!node) throw new Error('no-capture-node');

      let target = video;
      if (!clean) {
        // 跨域：绝不能接正在播的那个（接了它就会被静音），
        // 另开一个「影子」去收音，正片的声音一根汗毛都不动。
        //
        // 关键：影子要带 crossOrigin='anonymous'。
        // 这样服务器给不给 Access-Control-Allow-Origin 试一次就知道：
        //   能播 -> 数据是干净的，能实时收音（零下载，最快）
        //   播不了 -> 这个站不给 CORS，页面内收音这条路根本走不通，
        //              马上告诉原生去走「下载文件」那条路，别在这儿干等十几秒。
        const ghost = makeGhost(mediaURL, true);
        document.body.appendChild(ghost);
        const playable = await waitPlayable(ghost, 6000);
        if (!playable) {
          try { ghost.removeAttribute('src'); ghost.load(); ghost.remove(); } catch (e) {}
          throw new Error('no-cors');
        }
        try { await ghost.play(); } catch (e) {}
        tapEl = ghost;
        target = ghost;
        tapMode = 'ghost-cors';
      }

      const source = ctx.createMediaElementSource(target);
      if (clean) {
        source.connect(ctx.destination);   // 数据干净：声音照旧从 destination 出
      } else {
        // 影子只用来取数据，不接 destination —— 影子不出声，正片也不受影响
        tapEl.muted = true;
      }
      source.connect(node);
      if (clean) node.connect(ctx.destination);

      tapCtx = ctx; tapSource = source; tapProc = node;
      tapRate = ctx.sampleRate || 48000;
      tapOn = true; tapStarting = false;
      nativePost({
        t: 'tap', state: 'running', mode: tapMode, nodeKind: nodeKind,
        rate: tapRate, cors: tapCors,
        ctxState: ctx.state, ctxTime: ctx.currentTime
      });
      hint('已经在收声音了');
    } catch (e) {
      tapOn = false; tapStarting = false;
      try { if (ctx) await ctx.close(); } catch (e2) {}
      const msg = String((e && e.message) || e);
      nativePost({
        t: 'tap', state: 'failed',
        // no-cors：这个站不给 CORS，页面内收音没戏，原生那边别等了，直接下载
        why: msg === 'no-cors' ? 'no-cors' : 'start-failed',
        text: msg, mode: tapMode, cors: tapCors
      });
      tapHookGesture();
    }
  }

  function tapStart() {
    if (!attach()) return 'no-video';
    if (!video) return 'no-video';
    if (tapOn) return 'running';
    if (tapStarting) return 'starting';
    tapStarting = true;
    tapStartAsync();
    return 'starting';
  }

  function tapStop() {
    tapOn = false; tapStarting = false;
    try {
      if (tapProc) {
        tapProc.onaudioprocess = null;
        if (tapProc.port) tapProc.port.onmessage = null;
        tapProc.disconnect();
      }
    } catch (e) {}
    // 2.9：影子元素整个扔掉，别让它接着下载。
    // 正在播的那个如果是「数据干净」模式接上去的，声音要接回 destination。
    try {
      if (tapSource && tapCtx && tapMode === 'direct') {
        tapSource.disconnect();
        tapSource.connect(tapCtx.destination);
      }
    } catch (e) {}
    if (tapEl && tapEl !== video) {
      try { tapEl.pause(); tapEl.removeAttribute('src'); tapEl.load(); tapEl.remove(); } catch (e) {}
    }
    tapEl = null; tapProc = null; tapSource = null;
    tapReset();
    nativePost({ t: 'tap', state: 'stopped' });
  }

  // 给原生侧看的实时状态
  function rectOf(el) {
    if (!el || !el.getBoundingClientRect) return null;
    const r = el.getBoundingClientRect();
    return [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)];
  }

  function tapDiag() {
    const zhEl = overlay && overlay.querySelector('.yimu-zh');
    const parent = overlay && overlay.parentElement;
    return {
      mode: tapMode,
      nodeKind: tapProc && tapProc.port ? 'worklet' : (tapProc ? 'scriptprocessor' : 'none'),
      frames: tapFrames,
      peak: tapPeak,
      samples: tapSamples,
      ctxState: tapCtx ? tapCtx.state : 'none',
      ctxTime: tapCtx ? tapCtx.currentTime : 0,
      cors: tapCors,
      ghostReady: tapEl ? tapEl.readyState : -1,
      ghostPaused: tapEl ? tapEl.paused : null,
      videoPaused: video ? video.paused : null,
      videoMuted: video ? video.muted : null,
      videoVolume: video ? video.volume : null,
      videoReady: video ? video.readyState : null,
      videoTime: video ? video.currentTime : 0,
      videoDuration: video ? video.duration : 0,
      videoRect: rectOf(video),
      // 视频到底在不在眼前：不在的话用户看的是系统播放器，网页这一层等于被盖住了
      scrollY: Math.round(window.scrollY || 0),
      innerW: Math.round(window.innerWidth || 0),
      innerH: Math.round(window.innerHeight || 0),
      docH: document.documentElement ? document.documentElement.scrollHeight : 0,
      cssFs: fsOn,
      nativeFs: !!document.fullscreenElement,
      videoVisible: video ? (function () {
        const r = video.getBoundingClientRect();
        const vh = window.innerHeight || 0;
        return r.bottom > 0 && r.top < vh && r.width > 1 && r.height > 1;
      })() : false,
      allVideos: Array.from(document.querySelectorAll('video')).map(function (v) { return rectOf(v); }),
      // 字幕层：到底有没有画出来
      cueCount: cues.length,
      overlayExists: !!overlay,
      overlayOpacity: overlay ? overlay.style.opacity : null,
      overlayText: zhEl ? String(zhEl.textContent || '').slice(0, 80) : '',
      overlayRect: rectOf(overlay),
      overlayParent: parent ? (parent.id || parent.className || parent.tagName) : null,
      overlayParentPosition: parent ? getComputedStyle(parent).position : null,
      // 字幕轨：系统全屏靠它渲染，得能看出它到底被不被认下
      trackExists: !!track,
      trackMode: (track && track.track) ? track.track.mode : null,
      trackCueCount: (track && track.track && track.track.cues) ? track.track.cues.length : null,
      trackSrcHead: track ? String(track.src || '').slice(0, 28) : null,
      wantShowing: wantShowing,
      nativeFsNow: video ? !!video.webkitDisplayingFullscreen : false,
      mediaURL: video ? (video.currentSrc || video.src || '') : '',
      pageURL: location.href
    };
  }

  window[MARK] = {
    attach,
    cssFullscreen,
    nativeFullscreen,
    // 原生那边按「退出全屏」时调用
    exitFullscreen() { cssFullscreen(false); },
    // 原生侧问：字幕盖此刻在不在画面上、视频在不在眼前
    state() {
      const visible = video ? (function () {
        const r = video.getBoundingClientRect();
        const vh = window.innerHeight || 0;
        return r.bottom > 0 && r.top < vh && r.width > 1 && r.height > 1;
      })() : false;
      return {
        videoRect: rectOf(video),
        // 页面视口尺寸（CSS 像素）：原生那边用它算网页的缩放比
        innerW: Math.round(window.innerWidth || 0),
        innerH: Math.round(window.innerHeight || 0),
        overlayVisible: !!(overlay && overlay.style.visibility !== 'hidden' && overlay.style.opacity !== '0'),
        cssFullscreen: fsOn,
        videoVisible: visible
      };
    },
    videoURL() {
      if (!video) return null;
      const raw = video.currentSrc || video.src;
      if (!raw) return null;
      try { return new URL(raw, document.baseURI || location.href).href; } catch (e) { return null; }
    },
    currentTime() { return video ? video.currentTime : 0; },
    // 切到译幕自己的播放器时，网页这边要停下来（不然两个声音一起出）
    pause() { try { if (video && !video.paused) video.pause(); } catch (e) {} },
    play() { try { if (video) { const p = video.play(); if (p && p.catch) p.catch(function () {}); } } catch (e) {} },
    userAgent() { try { return navigator.userAgent || ''; } catch (e) { return ''; } },
    pageURL() { try { return location.href || ''; } catch (e) { return ''; } },
    playing() { return !!video && !video.paused && !video.ended; },
    sourceKind() {
      if (!video) return '';
      const raw = video.currentSrc || video.src || '';
      if (!raw) return '';
      if (raw.indexOf('blob:') === 0) return 'blob';
      if (/\.m3u8(\?|$)/i.test(raw)) return 'HLS';
      if (/\.mpd(\?|$)/i.test(raw)) return 'DASH';
      if (/\.(mp4|m4v|mov)(\?|$)/i.test(raw)) return 'MP4';
      if (/\.(webm|ogv)(\?|$)/i.test(raw)) return 'WebM';
      if (/\.(ts|m4s)(\?|$)/i.test(raw)) return '分片';
      return '直链';
    },
    duration() { return video && isFinite(video.duration) ? video.duration : 0; },
    cues(list) {
      cues = (list || []).map(c => ({
        s: Number(c.s) || 0, e: Number(c.e) || 0,
        zh: String(c.zh || ''), src: String(c.src || '')
      }));
      rebuildTrack();
      paint();
      return cues.length;
    },
    mode(on) {
      wantShowing = !!on;
      applyMode();
    },
    tapStart,
    tapStop,
    tapDiag,
    tapState() { return tapOn ? 'running' : (tapStarting ? 'starting' : 'stopped'); },
    hint
  };
})();
