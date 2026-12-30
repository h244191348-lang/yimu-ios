// 译幕注入脚本 —— 作用与 WatchTranslate 的内容脚本一致：
// 在原网页的视频上叠加双语字幕，播放仍由原视频自己完成。
// 另外给 video 挂一条 WebVTT 字幕轨：iOS 万一把视频接管进系统播放器，
// 页面上的覆盖层会看不见，这条轨就是字幕的备份。
//
// 2.8 起多了一件事：在页面里直接「收声音」——
// 视频本来就在这个页面上播着，用 Web Audio 把正在播的音频取出来，
// 一小段一小段交回原生。这样不用再去下载视频文件，
// 防盗链、403、blob/HLS 这些坑全都绕开了。
(() => {
  if (window.__yimu) return;

  const MARK = '__yimu';
  let video = null;
  let overlay = null;
  let track = null;
  let cues = [];
  let vttURL = null;
  let wantShowing = false;

  const style = document.createElement('style');
  style.id = 'yimu-style';
  style.textContent = `
    #yimu-overlay{position:absolute;left:0;right:0;bottom:0;z-index:2147483640;padding:10px 14px;
      text-align:center;pointer-events:none;font-family:-apple-system,BlinkMacSystemFont,sans-serif;
      background:linear-gradient(to top,rgba(0,0,0,.88),rgba(0,0,0,.55) 70%,rgba(0,0,0,0));
      transition:opacity .18s;opacity:0;box-sizing:border-box}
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

  function host() {
    const parent = video.parentElement;
    if (!parent) return null;
    const cs = getComputedStyle(parent);
    if (cs.position === 'static') parent.style.position = 'relative';
    return parent;
  }

  function ensureOverlay() {
    if (overlay && overlay.isConnected) return overlay;
    const parent = host();
    if (!parent) return null;
    overlay = document.createElement('div');
    overlay.id = 'yimu-overlay';
    overlay.innerHTML = '<div class="yimu-zh"></div><div class="yimu-src"></div>';
    parent.appendChild(overlay);
    return overlay;
  }

  // 覆盖层跟着视频走，顺便按当前播放位置刷新字幕
  function follow() {
    if (video && video.isConnected) {
      const r = video.getBoundingClientRect();
      const p = overlay && overlay.parentElement;
      if (p && overlay) {
        const pr = p.getBoundingClientRect();
        const top = r.top - pr.top + r.height - overlay.offsetHeight;
        overlay.style.top = Math.max(0, top) + 'px';
        overlay.style.bottom = 'auto';
      }
      paint();
    }
    requestAnimationFrame(follow);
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
      video.appendChild(track);
      track.addEventListener('load', applyMode);
    }
    let body = 'WEBVTT\n\n';
    for (const c of cues) {
      const text = (c.zh || '') + (c.src ? '\n' + c.src : '');
      body += stamp(c.s) + ' --> ' + stamp(c.e) + '\n' + text + '\n\n';
    }
    const url = URL.createObjectURL(new Blob([body], { type: 'text/vtt' }));
    track.src = url;
    applyMode();
    if (vttURL) setTimeout(() => { try { URL.revokeObjectURL(vttURL); } catch (e) {} }, 4000);
    vttURL = url;
  }

  function paint() {
    if (!video) return;
    const now = video.currentTime;
    const hit = cues.find(c => now >= c.s && now < c.e);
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
    // iOS 接管视频时系统字幕条会盖住页面盖层，字幕轨改成 showing 顶上
    video.addEventListener('webkitbeginfullscreen', () => {
      try { if (track && track.track) track.track.mode = 'showing'; } catch (e) {}
      if (overlay) overlay.style.opacity = '0';
    });
    video.addEventListener('webkitendfullscreen', () => {
      try { if (track && track.track) track.track.mode = 'hidden'; } catch (e) {}
      paint();
    });
    video.addEventListener('timeupdate', paint);
    video.addEventListener('seeked', paint);
    video.addEventListener('play', paint);
    video.addEventListener('pause', paint);
    // 拖了进度：收音的音频和画面对不上了，丢掉重来
    video.addEventListener('seeking', () => {
      tapReset();
      nativePost({ t: 'reset' });
    });
    video.addEventListener('play', () => {
      if (tapCtx && tapCtx.state === 'suspended') tapCtx.resume().catch(() => {});
    });
    requestAnimationFrame(follow);
    paint();
    return true;
  }

  // ================= 页面内收音（WatchTranslate 那一套） =================

  let tapCtx = null, tapSource = null, tapProc = null;
  let tapOn = false, tapStarting = false, tapRate = 48000;
  let tapParts = [], tapSamples = 0, tapPeak = 0, tapQuiet = 0;
  let tapGestureHooked = false;

  // 页面 → 原生。原生侧收不到消息就说明这条路走不通，
  // 原生会退回到「自己去下载视频」那条老路。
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

  // 浏览器给的是 44.1k/48k，这里降成 16k 单声道 Int16（台式机就吃这个格式）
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

  // 两条采集路（ScriptProcessor / AudioWorklet）最后都汇到这里
  function handleFrames(chans, rate) {
    if (!tapOn) return;
    if (!video || video.paused || video.seeking || video.ended) { tapReset(); return; }
    const n = chans[0] ? chans[0].length : 0;
    if (!n) return;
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
    // 一段 1.5~4 秒：太短识别不准，太长字幕跟不上画面
    if ((tapSamples / rate > 1.5 && tapQuiet > 0.22) || tapSamples / rate >= 4.0) tapFlush();
  }

  function tapAudio(event) {
    const input = event.inputBuffer;
    const chans = [];
    for (let c = 0; c < input.numberOfChannels; c++) chans.push(input.getChannelData(c));
    handleFrames(chans, input.sampleRate);
  }

  // AudioWorklet 版本的采集器：把每帧音频拷出来送到主线程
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

  // 浏览器可能因为「没有用户手势」不让 AudioContext 跑起来，
  // 这时候装个手势钩子：用户一碰页面就自动重开一次。
  function tapHookGesture() {
    if (tapGestureHooked) return;
    tapGestureHooked = true;
    const go = () => {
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
    let ctx = null;
    try {
      ctx = new Context();
      // 先把上下文跑起来，再碰 video。
      // 顺序反了的话，video 的声音会被改道到一个跑不动的上下文里，视频就哑了。
      const res = await Promise.race([
        ctx.resume().then(() => 'ok'),
        new Promise((r) => setTimeout(() => r('timeout'), 2500))
      ]);
      if (ctx.state !== 'running') {
        throw new Error(res === 'timeout' ? 'resume-timeout' : 'suspended');
      }
      // 采集节点先建好再建 source：一旦 createMediaElementSource 生效，
      // video 的声音就被改道进 ctx 了，这时候再失败就会把视频搞哑。
      // 优先 AudioWorklet（Safari 新版本把 ScriptProcessor 标记成过时，
      // 早晚要拿掉），拿不到再退回 ScriptProcessor。
      let node = await makeWorklet(ctx);
      if (!node && ctx.createScriptProcessor) {
        const proc = ctx.createScriptProcessor(4096, 2, 1);
        proc.onaudioprocess = tapAudio;
        node = proc;
      }
      if (!node) throw new Error('no-capture-node');
      const source = ctx.createMediaElementSource(video);
      source.connect(ctx.destination);        // 视频照常出声
      source.connect(node);
      node.connect(ctx.destination);
      tapCtx = ctx; tapSource = source; tapProc = node;
      tapRate = ctx.sampleRate || 48000;
      tapOn = true; tapStarting = false;
      nativePost({ t: 'tap', state: 'running', rate: tapRate });
      hint('已经在收声音了');
    } catch (e) {
      tapOn = false; tapStarting = false;
      try { if (ctx) await ctx.close(); } catch (e2) {}
      nativePost({ t: 'tap', state: 'failed', why: 'start-failed', text: String((e && e.message) || e) });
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
    // 媒体的音频已经改道进 ctx 了，这里不能 close ctx，
    // 关了视频就没声音。断开采集节点，再把 source 接回 destination 就行。
    try {
      if (tapSource && tapCtx) { tapSource.disconnect(); tapSource.connect(tapCtx.destination); }
    } catch (e) {}
    tapProc = null;
    tapReset();
    nativePost({ t: 'tap', state: 'stopped' });
  }

  window[MARK] = {
    attach,
    videoURL() {
      if (!video) return null;
      const raw = video.currentSrc || video.src;
      if (!raw) return null;
      try { return new URL(raw, document.baseURI || location.href).href; } catch (e) { return null; }
    },
    currentTime() { return video ? video.currentTime : 0; },
    // 页面自己的 UA 和地址：取音轨时原样带上（防盗链站大多要 Referer + 浏览器 UA）
    userAgent() { try { return navigator.userAgent || ''; } catch (e) { return ''; } },
    pageURL() { try { return location.href || ''; } catch (e) { return ''; } },
    // 正在播吗（原生侧用它提醒用户先把正片播起来）
    playing() { return !!video && !video.paused && !video.ended; },
    // 视频源是什么类型：原生侧据此判断能不能取到音轨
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
    // 2.8：页面内收音的开关
    tapStart,
    tapStop,
    tapState() { return tapOn ? 'running' : (tapStarting ? 'starting' : 'stopped'); },
    hint
  };
})();
