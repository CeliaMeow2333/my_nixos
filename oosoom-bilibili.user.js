// ==UserScript==
// @name         oosoom — Bilibili AI Slop Filter
// @namespace    local.oosoom.bilibili
// @version      1.0.0
// @description  Out Of Sight, Out Of Mind: queries local oosoom microservice to flag AI-generated thumbnails and slop-farm UP主s on Bilibili
// @match        https://www.bilibili.com/*
// @match        https://search.bilibili.com/*
// @match        https://space.bilibili.com/*
// @grant        GM_xmlhttpRequest
// @grant        GM_addStyle
// @grant        GM_getValue
// @grant        GM_setValue
// @connect      127.0.0.1
// @connect      api.bilibili.com
// @run-at       document-idle
// ==/UserScript==

(function () {
  "use strict";

  const CONFIG = {
    baseUrl: "http://127.0.0.1:8765",
    maxConcurrency: 2,
    dwellMs: 120,
    skipPre2023: true,
    skipSubscribedChannels: true,
    subscribedCacheTtlMs: 30 * 60 * 1000, // 30 minutes
    // Fresh + low-view heuristic (< 100 views and < 7 days old)
    highScrutinyMaxViews: 100,
    highScrutinyMaxAgeDays: 7,
    // Hide single SLOP cards completely instead of blurring
    hideCardOnSlop: false,
    // Hide entire cards from confirmed SLOP FARM channels instead of blurring
    hideCardOnSlopFarm: false,
    // Show debug badges on UNCERTAIN / NOT_SLOP cards
    debugBadges: false,
  };

  GM_addStyle(`
    .oosoom-card-hidden {
      display: none !important;
    }
    .oosoom-blur img,
    .oosoom-blur video {
      filter: blur(20px) brightness(0.65) !important;
      transition: filter 0.15s ease;
    }
    .oosoom-blur.oosoom-revealed img,
    .oosoom-blur.oosoom-revealed video {
      filter: none !important;
    }
    .oosoom-badge {
      position: absolute;
      top: 6px;
      left: 6px;
      z-index: 2000;
      display: inline-flex;
      align-items: center;
      flex-wrap: wrap;
      gap: 6px;
      max-width: calc(100% - 12px);
      padding: 3px 7px;
      border-radius: 4px;
      font: 600 11px/1.2 system-ui, -apple-system, sans-serif;
      color: #fff;
      background: rgba(185, 28, 28, 0.92);
      border: 1px solid rgba(255, 255, 255, 0.25);
      user-select: none;
      backdrop-filter: blur(4px);
      pointer-events: auto;
    }
    .oosoom-badge--farm {
      background: rgba(107, 33, 168, 0.94);
    }
    .oosoom-badge--hover {
      background: rgba(24, 24, 27, 0.86);
      font-weight: 500;
      opacity: 0;
      transition: opacity 0.12s ease;
    }
    .oosoom-thumb:hover .oosoom-badge--hover,
    .oosoom-badge--hover:hover {
      opacity: 1;
    }
    .oosoom-btn {
      cursor: pointer;
      text-decoration: underline;
      opacity: 0.92;
    }
    .oosoom-btn:hover {
      opacity: 1;
    }
  `);

  const CARD_SELECTOR = [
    ".bili-video-card",
    ".video-page-card-small",
    ".video-page-operator-card-small",
    ".video-card",
    ".rank-item",
    ".small-item",
  ].join(",");

  const SUBSCRIBED_STORAGE_KEY = "oosoom_bili_subscribed_channels_v1";

  const resultCache = new Map(); // `${videoId}:${highScrutiny ? 1 : 0}` -> result
  const channelCache = new Map(); // `bili:${mid}` -> channelStats
  const subscribedChannels = new Set(); // `bili:${mid}`
  const subscribedChannelNames = new Set(); // lowercased UP主 display names
  const inflight = new Map();
  const visibleCards = new WeakSet();
  const dwellTimers = new WeakMap();
  const pendingBatchCards = new Set();
  let batchTimer = null;
  const requestQueue = [];
  let activeRequests = 0;

  function pumpQueue() {
    while (activeRequests < CONFIG.maxConcurrency && requestQueue.length > 0) {
      // LIFO: classify the most recently scrolled-into-view videos first
      const item = requestQueue.pop();

      if (item.card && (!item.card.isConnected || !visibleCards.has(item.card))) {
        item.cancel();
        continue;
      }

      activeRequests++;
      item.run().finally(() => {
        activeRequests--;
        pumpQueue();
      });
    }
  }

  function gmRequestJson(method, url, payload, timeoutMs = 15000) {
    return new Promise((resolve, reject) => {
      const opts = {
        method,
        url,
        timeout: timeoutMs,
        onload: (res) => {
          try {
            if (res.status !== 200) throw new Error(`HTTP ${res.status}`);
            resolve(JSON.parse(res.responseText));
          } catch (err) {
            reject(err);
          }
        },
        onerror: reject,
        ontimeout: () => reject(new Error("timeout")),
      };
      if (payload !== undefined) {
        opts.headers = { "Content-Type": "application/json" };
        opts.data = JSON.stringify(payload);
      }
      GM_xmlhttpRequest(opts);
    });
  }

  function getJson(path) {
    return gmRequestJson("GET", `${CONFIG.baseUrl}${path}`, undefined, 5000);
  }

  function postJson(path, payload) {
    return gmRequestJson("POST", `${CONFIG.baseUrl}${path}`, payload, 15000);
  }

  function classifyVideo(payload, card) {
    const cacheKey = `${payload.video_id}:${payload.high_scrutiny ? 1 : 0}`;
    if (resultCache.has(cacheKey)) {
      return Promise.resolve(resultCache.get(cacheKey));
    }
    if (inflight.has(cacheKey)) {
      const idx = requestQueue.findIndex((item) => item.cacheKey === cacheKey);
      if (idx !== -1) {
        const [queued] = requestQueue.splice(idx, 1);
        queued.card = card;
        requestQueue.push(queued);
      }
      return inflight.get(cacheKey);
    }

    let resolvePromise;
    let rejectPromise;
    const promise = new Promise((resolve, reject) => {
      resolvePromise = resolve;
      rejectPromise = reject;
    });

    inflight.set(cacheKey, promise);

    const item = {
      cacheKey,
      card,
      cancel: () => {
        inflight.delete(cacheKey);
        resolvePromise(null);
      },
      run: () =>
        postJson("/classify", payload)
          .then((parsed) => {
            resultCache.set(cacheKey, parsed);
            if (parsed.channel?.channel_id) {
              channelCache.set(parsed.channel.channel_id, parsed.channel);
            }
            resolvePromise(parsed);
          })
          .catch((err) => {
            rejectPromise(err);
          })
          .finally(() => {
            inflight.delete(cacheKey);
          }),
    };
    requestQueue.push(item);
    pumpQueue();

    return promise;
  }

  async function setChannelOverride(channelId, channelName, status) {
    const res = await postJson("/channel_override", {
      channel_id: channelId,
      channel_name: channelName,
      status,
    });
    if (res.channel?.channel_id) {
      channelCache.set(res.channel.channel_id, res.channel);
      refreshChannelCards(res.channel.channel_id);
    }
  }

  async function setVideoFeedback(card, channelInfo, label) {
    const info = extractVideoInfo(card);
    if (!info) return;
    const meta = extractCardMetadata(card);
    const thumbUrl = extractThumbnailUrl(card);
    const prevSlopFarm = Boolean(
      channelInfo.channelId && channelCache.get(channelInfo.channelId)?.is_slop_farm
    );
    const res = await postJson("/video_feedback", {
      video_id: info.videoId,
      label,
      channel_id: channelInfo.channelId,
      channel_name: channelInfo.channelName,
      is_short: false,
      high_scrutiny: meta.highScrutiny,
      thumbnail_url: thumbUrl,
    });
    const cacheKey = `${info.videoId}:${meta.highScrutiny ? 1 : 0}`;
    resultCache.set(cacheKey, res);
    if (res.channel?.channel_id) {
      channelCache.set(res.channel.channel_id, res.channel);
    }
    card.dataset.slopCheckedId = info.videoId;
    applyVerdictUI(card, res, channelInfo);
    if (
      res.channel?.channel_id &&
      Boolean(res.channel.is_slop_farm) !== prevSlopFarm
    ) {
      refreshChannelCards(res.channel.channel_id);
    }
  }

  function isAdCard(card) {
    if (
      card.querySelector(
        ".bili-video-card__info--ad, .bili-video-card__info--creative-ad, .bili-video-card__info--ad-img"
      )
    ) {
      return true;
    }
    const adLink = card.querySelector('a[href*="cm.bilibili.com"]');
    return Boolean(adLink);
  }

  function extractVideoInfo(card) {
    if (isAdCard(card)) return null;
    const links = card.querySelectorAll('a[href*="/video/"]');
    for (const link of links) {
      const href = link.getAttribute("href") || link.href || "";
      if (!href || href.includes("cm.bilibili.com")) continue;
      const m = href.match(/\/video\/(BV[0-9A-Za-z]{10}|av\d+)/i);
      if (m) {
        const rawId = m[1];
        const canonical = rawId.startsWith("BV") ? rawId : rawId.toLowerCase();
        return { videoId: `bili:${canonical}`, rawId: canonical, isShort: false };
      }
    }
    return null;
  }

  function normalizeThumbCandidate(raw) {
    if (!raw || typeof raw !== "string") return null;
    // srcset can contain "url 1x, ..."
    const first = raw.trim().split(/[\s,]+/)[0];
    if (!first || first.startsWith("data:") || first.startsWith("blob:")) return null;
    if (first.includes("/bfs/face/") || first.includes("/bfs/garb/")) return null;
    let url = first;
    if (url.startsWith("//")) url = `https:${url}`;
    else if (url.startsWith("http://")) url = `https://${url.slice(7)}`;
    if (!/^https:\/\/[^/]+\.(?:hdslb\.com|biliimg\.com)\//i.test(url)) return null;
    // Strip Bilibili's @672w_378h_1c.avif resize/transcode suffix to fetch original cover
    return url.split("@")[0];
  }

  function extractThumbnailUrl(card) {
    const scope = findThumbContainer(card) || card;
    const imgs = scope.querySelectorAll("img");
    for (const img of imgs) {
      for (const cand of [
        img.getAttribute("src"),
        img.dataset?.src,
        img.getAttribute("data-src"),
        img.currentSrc,
      ]) {
        const clean = normalizeThumbCandidate(cand);
        if (clean) return clean;
      }
    }
    const sources = scope.querySelectorAll("picture source[srcset]");
    for (const srcEl of sources) {
      const clean = normalizeThumbCandidate(srcEl.getAttribute("srcset"));
      if (clean) return clean;
    }
    return null;
  }

  function extractChannelInfo(card) {
    let channelId = null;
    let channelName = null;

    const ownerLink = card.querySelector(
      'a.bili-video-card__info--owner, a[href*="space.bilibili.com/"]'
    );
    if (ownerLink) {
      const href = ownerLink.getAttribute("href") || ownerLink.href || "";
      const m = href.match(/space\.bilibili\.com\/(\d+)/);
      if (m) channelId = `bili:${m[1]}`;
    }

    const authorEl = card.querySelector(
      [
        ".bili-video-card__info--author",
        ".upname .name",
        ".upname a",
        ".up-name",
        ".author",
        ".up-info .name",
      ].join(",")
    );
    if (authorEl) {
      const txt = (authorEl.textContent || "").trim();
      if (txt) channelName = txt;
    } else if (ownerLink) {
      const txt = (ownerLink.textContent || "").split("·")[0].trim();
      if (txt) channelName = txt;
    }

    // Fallback when browsing an UP主's own space.bilibili.com/<mid> page
    if (!channelId && location.hostname === "space.bilibili.com") {
      const pm = location.pathname.match(/^\/(\d+)/);
      if (pm) {
        channelId = `bili:${pm[1]}`;
        if (!channelName) {
          const spaceName = document.querySelector("#h-name, .nickname, .upinfo-detail__top__name");
          channelName = (spaceName?.textContent || "").trim() || null;
        }
      }
    }

    return { channelId, channelName };
  }

  function parseBiliViewCount(text) {
    if (!text) return null;
    const cleaned = text.replace(/[,，\s]/g, "");
    const m = cleaned.match(/^([\d.]+)(万|亿|[KMB])?$/i);
    if (!m) return null;
    const base = parseFloat(m[1]);
    if (!Number.isFinite(base)) return null;
    const unit = (m[2] || "").toUpperCase();
    if (unit === "万") return Math.round(base * 1e4);
    if (unit === "亿") return Math.round(base * 1e8);
    if (unit === "K") return Math.round(base * 1e3);
    if (unit === "M") return Math.round(base * 1e6);
    if (unit === "B") return Math.round(base * 1e9);
    return Math.round(base);
  }

  const PRE2023_CUTOFF_DAYS = Math.max(
    365,
    (Date.now() - Date.UTC(2023, 0, 1)) / 86400000
  );

  function parseBiliDate(raw) {
    if (!raw) return { ageDays: null, pre2023: false };
    const txt = raw.replace(/^[\s·・\-–—]+/, "").trim();
    if (!txt) return { ageDays: null, pre2023: false };

    if (/^(刚刚|just\s+now)$/i.test(txt)) return { ageDays: 0, pre2023: false };
    if (txt === "昨天") return { ageDays: 1, pre2023: false };
    if (txt === "前天") return { ageDays: 2, pre2023: false };

    let m = txt.match(/^(\d+)\s*秒前$/);
    if (m) return { ageDays: parseInt(m[1], 10) / 86400, pre2023: false };
    m = txt.match(/^(\d+)\s*分钟前$/);
    if (m) return { ageDays: parseInt(m[1], 10) / 1440, pre2023: false };
    m = txt.match(/^(\d+)\s*小时前$/);
    if (m) return { ageDays: parseInt(m[1], 10) / 24, pre2023: false };
    m = txt.match(/^(\d+)\s*天前$/);
    if (m) return { ageDays: parseInt(m[1], 10), pre2023: false };

    // Explicit year: 2022-11-05, 2021/3/8, 2020年8月12日
    m = txt.match(/(\d{4})[-/.年](\d{1,2})[-/.月](\d{1,2})日?/);
    if (m) {
      const year = parseInt(m[1], 10);
      const month = parseInt(m[2], 10);
      const day = parseInt(m[3], 10);
      const ts = Date.UTC(year, month - 1, day);
      const ageDays = Math.max(0, (Date.now() - ts) / 86400000);
      return { ageDays, pre2023: year < 2023 };
    }

    // Same-year short date: 12-10 or 12月10日
    m = txt.match(/^(\d{1,2})[-/.月](\d{1,2})日?$/);
    if (m) {
      const now = new Date();
      let year = now.getFullYear();
      const month = parseInt(m[1], 10);
      const day = parseInt(m[2], 10);
      let ts = Date.UTC(year, month - 1, day);
      if (ts > Date.now() + 86400000) {
        year -= 1;
        ts = Date.UTC(year, month - 1, day);
      }
      const ageDays = Math.max(0, (Date.now() - ts) / 86400000);
      return { ageDays, pre2023: year < 2023 };
    }

    return { ageDays: null, pre2023: false };
  }

  function extractCardMetadata(card) {
    let views = null;
    let ageDays = null;
    let pre2023 = false;

    const viewEl = card.querySelector(
      [
        ".bili-video-card__stats--left .bili-video-card__stats--item:first-child .bili-video-card__stats--text",
        ".video-page-card-small .playinfo",
        ".play-text",
        ".play",
      ].join(",")
    );
    if (viewEl) {
      const rawView = (viewEl.textContent || "").trim().split(/\s+/)[0];
      views = parseBiliViewCount(rawView);
    }

    const dateEl = card.querySelector(
      [
        ".bili-video-card__info--date",
        ".bili-video-card__info--bottom .date",
        ".time",
        ".pubdate",
        ".meta-date",
      ].join(",")
    );
    if (dateEl) {
      const parsed = parseBiliDate(dateEl.textContent || "");
      ageDays = parsed.ageDays;
      pre2023 = parsed.pre2023;
    }

    if (ageDays !== null && ageDays >= PRE2023_CUTOFF_DAYS) {
      pre2023 = true;
    }

    const lowViews = views !== null && views < CONFIG.highScrutinyMaxViews;
    const recentUpload = ageDays !== null && ageDays < CONFIG.highScrutinyMaxAgeDays;

    return {
      views,
      ageDays,
      pre2023,
      highScrutiny: lowViews && recentUpload,
    };
  }

  function findThumbContainer(card) {
    return (
      card.querySelector(
        [
          ".bili-video-card__image",
          ".pic-box",
          ".video-card__content",
          ".img",
          ".cover",
        ].join(",")
      ) || card.querySelector('a[href*="/video/"]')
    );
  }

  function findHideTarget(card) {
    return card.closest(".feed-card, .bili-feed-card") || card;
  }

  function makeBtn(label, title, onClick) {
    const span = document.createElement("span");
    span.className = "oosoom-btn";
    span.textContent = label;
    span.title = title;
    span.addEventListener("click", (e) => {
      e.preventDefault();
      e.stopPropagation();
      e.stopImmediatePropagation();
      onClick(span);
    });
    return span;
  }

  function applyVerdictUI(card, result, channelInfo) {
    const thumb = findThumbContainer(card);
    if (!thumb) return;

    const hideTarget = findHideTarget(card);
    thumb.querySelectorAll(".oosoom-badge").forEach((el) => el.remove());
    thumb.classList.remove("oosoom-blur", "oosoom-revealed");
    hideTarget.classList.remove("oosoom-card-hidden");

    const chStats =
      (channelInfo.channelId && channelCache.get(channelInfo.channelId)) ||
      result?.channel ||
      null;
    const isSlopFarm = Boolean(chStats?.is_slop_farm);
    const isVideoSlop = result?.verdict === "SLOP";

    if (isSlopFarm) {
      if (CONFIG.hideCardOnSlopFarm) {
        hideTarget.classList.add("oosoom-card-hidden");
        return;
      }

      if (getComputedStyle(thumb).position === "static") {
        thumb.style.position = "relative";
      }
      thumb.classList.add("oosoom-blur");

      const badge = document.createElement("div");
      badge.className = "oosoom-badge oosoom-badge--farm";

      const countText =
        chStats.override === "BLOCK"
          ? "banned"
          : `${chStats.slop_count}/${chStats.slop_count + chStats.not_slop_count}`;
      const label = document.createElement("span");
      label.textContent = `SLOP FARM (${countText})`;
      badge.appendChild(label);

      badge.appendChild(
        makeBtn("reveal", "Toggle thumbnail blur", (btn) => {
          const revealed = thumb.classList.toggle("oosoom-revealed");
          btn.textContent = revealed ? "blur" : "reveal";
        })
      );

      if (chStats.channel_id) {
        badge.appendChild(
          makeBtn("unban", "Allowlist this UP主", () => {
            setChannelOverride(chStats.channel_id, chStats.channel_name, "ALLOW");
          })
        );
      }

      thumb.appendChild(badge);
      return;
    }

    if (isVideoSlop) {
      if (CONFIG.hideCardOnSlop) {
        hideTarget.classList.add("oosoom-card-hidden");
        return;
      }

      if (getComputedStyle(thumb).position === "static") {
        thumb.style.position = "relative";
      }
      thumb.classList.add("oosoom-blur", "oosoom-thumb");

      const rStr = result.raiw_p != null ? result.raiw_p.toFixed(2) : "-";
      const dStr = result.detectra_p != null ? result.detectra_p.toFixed(2) : "-";
      const hsTag = result.high_scrutiny ? " · HS" : "";
      const isManualSlop = result.manual_label === "SLOP";

      const badge = document.createElement("div");
      badge.className = "oosoom-badge";

      const label = document.createElement("span");
      label.textContent = isManualSlop
        ? "SLOP (manual)"
        : `SLOP (${rStr}/${dStr}${hsTag})`;
      badge.appendChild(label);

      badge.appendChild(
        makeBtn("reveal", "Toggle thumbnail blur", (btn) => {
          const revealed = thumb.classList.toggle("oosoom-revealed");
          btn.textContent = revealed ? "blur" : "reveal";
        })
      );

      if (isManualSlop) {
        badge.appendChild(
          makeBtn("undo", "Clear manual label", () => {
            setVideoFeedback(card, channelInfo, null);
          })
        );
      } else {
        badge.appendChild(
          makeBtn("not slop", "Mark this video as NOT slop (for training)", () => {
            setVideoFeedback(card, channelInfo, "NOT_SLOP");
          })
        );
      }

      if (channelInfo.channelId) {
        badge.appendChild(
          makeBtn("ban ch", "Mark entire UP主 as a slop farm", () => {
            setChannelOverride(channelInfo.channelId, channelInfo.channelName, "BLOCK");
          })
        );
      }

      thumb.appendChild(badge);
      return;
    }

    if (result) {
      if (getComputedStyle(thumb).position === "static") {
        thumb.style.position = "relative";
      }
      thumb.classList.add("oosoom-thumb");

      const badge = document.createElement("div");
      badge.className = "oosoom-badge oosoom-badge--hover";

      if (CONFIG.debugBadges) {
        const rStr = result.raiw_p != null ? result.raiw_p.toFixed(2) : "-";
        const dStr = result.detectra_p != null ? result.detectra_p.toFixed(2) : "-";
        const dbg = document.createElement("span");
        dbg.textContent = `${result.verdict} (${rStr}/${dStr})`;
        badge.appendChild(dbg);
        badge.style.opacity = "1";
      }

      if (result.manual_label === "NOT_SLOP") {
        const tag = document.createElement("span");
        tag.textContent = "not slop ✓";
        badge.appendChild(tag);
        badge.appendChild(
          makeBtn("undo", "Clear manual label", () => {
            setVideoFeedback(card, channelInfo, null);
          })
        );
      } else {
        badge.appendChild(
          makeBtn("slop", "Mark this video as SLOP (for training)", () => {
            setVideoFeedback(card, channelInfo, "SLOP");
          })
        );
        badge.appendChild(
          makeBtn("not slop", "Confirm this video is NOT slop (for training)", () => {
            setVideoFeedback(card, channelInfo, "NOT_SLOP");
          })
        );
      }

      thumb.appendChild(badge);
    }
  }

  function clearVerdictUI(card) {
    const thumb = findThumbContainer(card);
    if (thumb) {
      thumb.querySelectorAll(".oosoom-badge").forEach((el) => el.remove());
      thumb.classList.remove("oosoom-blur", "oosoom-revealed");
    }
    findHideTarget(card).classList.remove("oosoom-card-hidden");
  }

  function refreshChannelCards(targetChannelId) {
    document.querySelectorAll(CARD_SELECTOR).forEach((card) => {
      if (card.parentElement && card.parentElement.closest(CARD_SELECTOR)) return;
      const ch = extractChannelInfo(card);
      if (ch.channelId !== targetChannelId) return;

      const info = extractVideoInfo(card);
      const meta = info ? extractCardMetadata(card) : null;
      const cachedResult = info
        ? resultCache.get(`${info.videoId}:${meta?.highScrutiny ? 1 : 0}`) ||
          resultCache.get(`${info.videoId}:0`) ||
          resultCache.get(`${info.videoId}:1`) ||
          null
        : null;

      applyVerdictUI(card, cachedResult, ch);
    });
  }

  function finalizeCardResult(card, videoId, channelInfo, result, prevSlopFarm) {
    viewportObserver.unobserve(card);
    visibleCards.delete(card);

    if (extractVideoInfo(card)?.videoId !== videoId) return;
    if (isSubscribedChannel(channelInfo)) {
      clearVerdictUI(card);
      return;
    }

    applyVerdictUI(card, result, channelInfo);

    if (result.channel?.channel_id && result.channel.is_slop_farm && !prevSlopFarm) {
      refreshChannelCards(result.channel.channel_id);
    }
  }

  async function evaluateUncachedEntry(entry) {
    const { card, info, channelInfo, payload, prevSlopFarm } = entry;
    const { videoId } = info;
    try {
      const result = await classifyVideo(payload, card);
      if (result === null) {
        delete card.dataset.slopCheckedId;
        return;
      }
      finalizeCardResult(card, videoId, channelInfo, result, prevSlopFarm);
    } catch {
      delete card.dataset.slopCheckedId;
    }
  }

  function isSubscribedChannel(channelInfoOrId) {
    if (!CONFIG.skipSubscribedChannels) return false;
    if (!channelInfoOrId) return false;
    if (typeof channelInfoOrId === "string") {
      return subscribedChannels.has(channelInfoOrId);
    }
    if (channelInfoOrId.channelId && subscribedChannels.has(channelInfoOrId.channelId)) {
      return true;
    }
    if (
      channelInfoOrId.channelName &&
      subscribedChannelNames.has(channelInfoOrId.channelName.trim().toLowerCase())
    ) {
      return true;
    }
    return false;
  }

  function loadSubscribedCache() {
    try {
      const raw =
        typeof GM_getValue === "function"
          ? GM_getValue(SUBSCRIBED_STORAGE_KEY, null)
          : localStorage.getItem(SUBSCRIBED_STORAGE_KEY);
      if (!raw) return { fresh: false };
      const parsed = typeof raw === "string" ? JSON.parse(raw) : raw;
      if (Array.isArray(parsed.ids)) {
        for (const id of parsed.ids) {
          if (typeof id === "string" && id) subscribedChannels.add(id);
        }
      }
      if (Array.isArray(parsed.names)) {
        for (const name of parsed.names) {
          if (typeof name === "string" && name) subscribedChannelNames.add(name);
        }
      }
      const age = Date.now() - (parsed.updatedAt || 0);
      return {
        fresh:
          subscribedChannels.size > 0 &&
          age >= 0 &&
          age < CONFIG.subscribedCacheTtlMs,
      };
    } catch {
      return { fresh: false };
    }
  }

  function saveSubscribedCache() {
    const data = JSON.stringify({
      updatedAt: Date.now(),
      ids: Array.from(subscribedChannels),
      names: Array.from(subscribedChannelNames),
    });
    try {
      if (typeof GM_setValue === "function") {
        GM_setValue(SUBSCRIBED_STORAGE_KEY, data);
      } else {
        localStorage.setItem(SUBSCRIBED_STORAGE_KEY, data);
      }
    } catch {
      // Ignore storage errors
    }
  }

  function clearSubscribedCardsInDOM() {
    if (
      !CONFIG.skipSubscribedChannels ||
      (subscribedChannels.size === 0 && subscribedChannelNames.size === 0)
    ) {
      return;
    }
    document.querySelectorAll(CARD_SELECTOR).forEach((card) => {
      if (card.parentElement && card.parentElement.closest(CARD_SELECTOR)) return;
      const ch = extractChannelInfo(card);
      if (!isSubscribedChannel(ch)) return;
      const info = extractVideoInfo(card);
      if (info) card.dataset.slopCheckedId = info.videoId;
      viewportObserver.unobserve(card);
      visibleCards.delete(card);
      clearVerdictUI(card);
    });
  }

  async function refreshSubscribedChannels() {
    if (!CONFIG.skipSubscribedChannels) return;
    try {
      const nav = await gmRequestJson(
        "GET",
        "https://api.bilibili.com/x/web-interface/nav",
        undefined,
        8000
      );
      if (nav?.code !== 0 || !nav?.data?.isLogin || !nav?.data?.mid) {
        return;
      }
      const myMid = nav.data.mid;
      const freshIds = new Set();
      const freshNames = new Set();

      for (let pn = 1; pn <= 10; pn++) {
        const res = await gmRequestJson(
          "GET",
          `https://api.bilibili.com/x/relation/followings?vmid=${myMid}&pn=${pn}&ps=50`,
          undefined,
          8000
        );
        if (res?.code !== 0 || !Array.isArray(res?.data?.list)) break;
        const list = res.data.list;
        for (const u of list) {
          if (u?.mid) freshIds.add(`bili:${u.mid}`);
          if (typeof u?.uname === "string" && u.uname.trim()) {
            freshNames.add(u.uname.trim().toLowerCase());
          }
        }
        if (list.length < 50) break;
      }

      if (freshIds.size > 0) {
        subscribedChannels.clear();
        subscribedChannelNames.clear();
        for (const id of freshIds) subscribedChannels.add(id);
        for (const name of freshNames) subscribedChannelNames.add(name);
        saveSubscribedCache();
        clearSubscribedCardsInDOM();
        console.info(
          `[oosoom-bili] Loaded ${subscribedChannels.size} followed UP主 IDs`
        );
      }
    } catch (err) {
      console.warn("[oosoom-bili] Failed to refresh followed UP主s:", err);
    }
  }

  function tryFastPathCard(card) {
    const info = extractVideoInfo(card);
    if (!info) return true;
    const { videoId } = info;
    const channelInfo = extractChannelInfo(card);

    // Fast path 0: skip UP主s the user follows
    if (isSubscribedChannel(channelInfo)) {
      card.dataset.slopCheckedId = videoId;
      viewportObserver.unobserve(card);
      visibleCards.delete(card);
      clearVerdictUI(card);
      return true;
    }

    // Fast path 1: already-known slop farm UP主
    if (channelInfo.channelId && channelCache.get(channelInfo.channelId)?.is_slop_farm) {
      card.dataset.slopCheckedId = videoId;
      viewportObserver.unobserve(card);
      visibleCards.delete(card);
      applyVerdictUI(card, null, channelInfo);
      return true;
    }

    if (card.dataset.slopCheckedId === videoId) return true;

    const meta = extractCardMetadata(card);
    if (CONFIG.skipPre2023 && meta.pre2023) {
      card.dataset.slopCheckedId = videoId;
      viewportObserver.unobserve(card);
      visibleCards.delete(card);
      return true;
    }

    // Fast path 2: in-memory result cache hit
    const cacheKey = `${videoId}:${meta.highScrutiny ? 1 : 0}`;
    if (resultCache.has(cacheKey)) {
      card.dataset.slopCheckedId = videoId;
      finalizeCardResult(card, videoId, channelInfo, resultCache.get(cacheKey), false);
      return true;
    }

    return false;
  }

  async function flushCacheBatch() {
    batchTimer = null;
    const cards = Array.from(pendingBatchCards);
    pendingBatchCards.clear();

    const entries = [];
    for (const card of cards) {
      if (!card.isConnected || !visibleCards.has(card)) continue;
      if (tryFastPathCard(card)) continue;

      const info = extractVideoInfo(card);
      if (!info) continue;
      const { videoId } = info;
      const channelInfo = extractChannelInfo(card);
      const meta = extractCardMetadata(card);
      const thumbUrl = extractThumbnailUrl(card);

      card.dataset.slopCheckedId = videoId;
      entries.push({
        card,
        info,
        channelInfo,
        cacheKey: `${videoId}:${meta.highScrutiny ? 1 : 0}`,
        prevSlopFarm: Boolean(
          channelInfo.channelId && channelCache.get(channelInfo.channelId)?.is_slop_farm
        ),
        payload: {
          video_id: videoId,
          channel_id: channelInfo.channelId,
          channel_name: channelInfo.channelName,
          is_short: false,
          high_scrutiny: meta.highScrutiny,
          age_days: meta.ageDays,
          thumbnail_url: thumbUrl,
        },
      });
    }

    if (entries.length === 0) return;

    let cachedResults = {};
    try {
      const res = await postJson("/cache_lookup", {
        items: entries.map((e) => e.payload),
      });
      cachedResults = res?.results || {};
    } catch {
      cachedResults = {};
    }

    for (const entry of entries) {
      const hit = cachedResults[entry.cacheKey];
      if (hit) {
        resultCache.set(entry.cacheKey, hit);
        if (hit.channel?.channel_id) {
          channelCache.set(entry.channel.channel_id, hit.channel);
        }
        finalizeCardResult(
          entry.card,
          entry.info.videoId,
          entry.channelInfo,
          hit,
          entry.prevSlopFarm
        );
      } else if (entry.card.isConnected && visibleCards.has(entry.card)) {
        evaluateUncachedEntry(entry);
      } else {
        delete entry.card.dataset.slopCheckedId;
      }
    }
  }

  function scheduleCardBatch(card) {
    pendingBatchCards.add(card);
    if (batchTimer === null) {
      batchTimer = setTimeout(flushCacheBatch, 25);
    }
  }

  const viewportObserver = new IntersectionObserver(
    (entries) => {
      for (const entry of entries) {
        const card = entry.target;
        if (entry.isIntersecting) {
          visibleCards.add(card);
          if (tryFastPathCard(card)) continue;
          if (!dwellTimers.has(card)) {
            const timer = setTimeout(() => {
              dwellTimers.delete(card);
              if (card.isConnected && visibleCards.has(card)) {
                scheduleCardBatch(card);
              }
            }, CONFIG.dwellMs);
            dwellTimers.set(card, timer);
          }
        } else {
          visibleCards.delete(card);
          const timer = dwellTimers.get(card);
          if (timer !== undefined) {
            clearTimeout(timer);
            dwellTimers.delete(card);
          }
          pendingBatchCards.delete(card);
        }
      }
    },
    { rootMargin: "250px 0px" }
  );

  async function preloadSlopFarms() {
    try {
      const res = await getJson("/slop_farms");
      const farmIds = new Set();
      for (const stats of res?.slop_farms || []) {
        if (stats?.channel_id && stats.channel_id.startsWith("bili:")) {
          channelCache.set(stats.channel_id, stats);
          farmIds.add(stats.channel_id);
        }
      }
      if (farmIds.size === 0) return;

      document.querySelectorAll(CARD_SELECTOR).forEach((card) => {
        if (card.parentElement && card.parentElement.closest(CARD_SELECTOR)) return;
        const ch = extractChannelInfo(card);
        if (!ch.channelId || !farmIds.has(ch.channelId)) return;
        if (isSubscribedChannel(ch)) return;
        const info = extractVideoInfo(card);
        if (info) card.dataset.slopCheckedId = info.videoId;
        viewportObserver.unobserve(card);
        visibleCards.delete(card);
        applyVerdictUI(card, null, ch);
      });
    } catch {
      // Microservice may not be running yet; ignore silently
    }
  }

  function registerCard(card) {
    if (card.parentElement && card.parentElement.closest(CARD_SELECTOR)) {
      return;
    }
    viewportObserver.observe(card);
  }

  function scanRoot(root = document) {
    if (root.nodeType !== Node.ELEMENT_NODE && root !== document) return;
    if (root.matches && root.matches(CARD_SELECTOR)) {
      registerCard(root);
    }
    root.querySelectorAll(CARD_SELECTOR).forEach(registerCard);
  }

  const domObserver = new MutationObserver((mutations) => {
    for (const m of mutations) {
      if (m.type === "childList") {
        for (const node of m.addedNodes) {
          if (node.nodeType === Node.ELEMENT_NODE) {
            scanRoot(node);
          }
        }
      } else if (m.type === "attributes" && m.target instanceof HTMLAnchorElement) {
        const card = m.target.closest(CARD_SELECTOR);
        if (card) {
          const outer = card.parentElement?.closest(CARD_SELECTOR) || card;
          const info = extractVideoInfo(outer);
          if (!info || outer.dataset.slopCheckedId !== info.videoId) {
            delete outer.dataset.slopCheckedId;
            clearVerdictUI(outer);
            viewportObserver.observe(outer);
          }
        }
      }
    }
  });

  domObserver.observe(document.body, {
    childList: true,
    subtree: true,
    attributes: true,
    attributeFilter: ["href"],
  });

  // Re-scan on SPA route changes (Bilibili search pagination, space tabs, watch sidebar clicks)
  const origPushState = history.pushState;
  history.pushState = function (...args) {
    const ret = origPushState.apply(this, args);
    setTimeout(() => scanRoot(document), 250);
    return ret;
  };
  window.addEventListener("popstate", () => {
    setTimeout(() => scanRoot(document), 250);
  });

  if (CONFIG.skipSubscribedChannels) {
    const { fresh } = loadSubscribedCache();
    if (!fresh) {
      refreshSubscribedChannels();
    }
  }
  preloadSlopFarms();
  scanRoot(document);
})();
