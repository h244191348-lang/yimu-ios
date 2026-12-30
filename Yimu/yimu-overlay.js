// 译幕注入脚本 —— 作用与 WatchTranslate 的内容脚本一致：
// 在原网页的视频上叠加双语字幕，播放仍由原视频自己完成。
// 另外给 video 挂一条 WebVTT 字幕轨：iOS 万一把视频接管进系统播放器，
// 页面上的覆盖层会看不见，这条轨就是字幕的备份。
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
    requestAnimationFrame(follow);
    paint();
    return true;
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
    hint
  };
})();
