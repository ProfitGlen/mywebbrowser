import WebKit
import AppKit

/// Shows a "review trust score" on product pages (Amazon, and any shop that publishes its reviews as
/// schema.org data). It looks only at patterns in the reviews already on the page: a lopsided rating
/// spread, few verified purchases, reviews posted in bursts, near-identical wording, lots of free-product
/// reviews. It is an estimate, not proof, and it runs entirely in the page on your Mac (no AI, no servers).
/// The script lives in its own isolated world, so the page's scripts can't see it.
enum ReviewChecker {
    static let defaultsKey = "reviewScore"
    static let world = WKContentWorld.world(name: "mbReviews")

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    static func install(in controller: WKUserContentController) {
        guard isEnabled else { return }
        controller.add(ReviewCrawlHandler.shared, contentWorld: world, name: ReviewCrawlHandler.handlerName)
        controller.addUserScript(WKUserScript(source: source,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true,
                                              in: world))
    }

    /// Menu helper: reports what the review script can see on the current page.
    static func diagnose(_ tab: Tab?) {
        guard let tab else { return }
        let js = """
        JSON.stringify({scriptLoaded: !!window.__mbReviewScore, badgeOnPage: !!document.querySelector('[data-mb-review-score]'), url: location.href, productTitle: !!document.getElementById('productTitle'), reviewElements: document.querySelectorAll('[data-hook="review"]').length, histogram: !!document.querySelector('#histogramTable'), jsonLd: document.querySelectorAll('script[type="application/ld+json"]').length})
        """
        tab.webView.evaluateJavaScript(js, in: nil, in: world) { result in
            let text: String
            switch result {
            case .success(let v): text = "Enabled in Settings: \(isEnabled)\n\(v)"
            case .failure(let e): text = "Enabled in Settings: \(isEnabled)\nError: \(e.localizedDescription)"
            }
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "Review score diagnostics"
                alert.informativeText = text
                alert.runModal()
            }
        }
    }

    static let source = #"""
(function () {
  'use strict';
  if (window.__mbReviewScore) return;
  window.__mbReviewScore = true;

  var isAmazon = /(^|\.)amazon\.[a-z.]+$/i.test(location.hostname);
  var state = { url: '', more: [], dismissed: false, sig: '', host: null, root: null, open: false, busy: '' };

  function text(el) { return el ? (el.textContent || '').replace(/\s+/g, ' ').trim() : ''; }
  function decimal(s) {
    var m = String(s || '').match(/(\d+(?:[.,]\d+)?)/);
    return m ? parseFloat(m[1].replace(',', '.')) : NaN;
  }
  function integer(s) {
    var d = String(s || '').replace(/[^\d]/g, '');
    return d ? parseInt(d, 10) : NaN;
  }
  function parseDate(s) {
    var m = String(s || '').match(/\bon\s+(.+)$/i);
    var t = Date.parse(m ? m[1] : s);
    return isNaN(t) ? null : t;
  }

  // ---------------------------------------------------------------- Amazon
  function amazonReviews(root) {
    var out = [];
    root.querySelectorAll('[data-hook="review"]').forEach(function (el) {
      var star = el.querySelector('[data-hook="review-star-rating"], [data-hook="cmps-review-star-rating"]');
      out.push({
        id: el.id || '',
        rating: star ? decimal(text(star)) : NaN,
        body: text(el.querySelector('[data-hook="review-body"]')),
        date: parseDate(text(el.querySelector('[data-hook="review-date"]'))),
        verified: !!el.querySelector('[data-hook="avp-badge"], [data-hook="avp-badge-linkless"]') || /verified purchase/i.test(el.textContent || ''),
        vine: !!el.querySelector('[data-hook*="vine"]')
      });
    });
    return out;
  }
  function amazonHistogram(root) {
    var rows = root.querySelectorAll('#histogramTable tr, #histogramTable li, [data-hook="histogram-table"] tr');
    var vals = [];
    rows.forEach(function (r) {
      var m = text(r).match(/(\d{1,3})\s*%/);
      if (m) vals.push(parseInt(m[1], 10));
    });
    return vals.length >= 5 ? { 5: vals[0], 4: vals[1], 3: vals[2], 2: vals[3], 1: vals[4] } : null;
  }
  function amazonMeta(root) {
    var total = integer(text(root.querySelector('#acrCustomerReviewText, [data-hook="total-review-count"]')));
    var avgEl = root.querySelector('[data-hook="rating-out-of-text"], #acrPopover, #averageCustomerReviews .a-icon-alt');
    var avg = avgEl ? decimal(avgEl.getAttribute('title') || text(avgEl)) : NaN;
    return { total: total, avg: avg };
  }
  function amazonAsin() {
    var m = location.pathname.match(/\/(?:dp|product|gp\/product|product-reviews)\/([A-Z0-9]{10})/i);
    if (m) return m[1];
    var inp = document.getElementById('ASIN');
    return inp ? inp.value : '';
  }
  function looksLikeAmazonProduct() {
    return !!document.getElementById('productTitle') || /\/(dp|product-reviews|gp\/product)\//.test(location.pathname);
  }

  // ---------------------------------------------------- generic (schema.org)
  var ldCache = null;
  function jsonLd() {
    var revs = [], meta = { total: NaN, avg: NaN };
    document.querySelectorAll('script[type="application/ld+json"]').forEach(function (s) {
      var data;
      try { data = JSON.parse(s.textContent); } catch (e) { return; }
      var stack = [data];
      while (stack.length) {
        var o = stack.pop();
        if (!o || typeof o !== 'object') continue;
        if (Array.isArray(o)) { o.forEach(function (x) { stack.push(x); }); continue; }
        if (o['@graph']) stack.push(o['@graph']);
        var t = o['@type'];
        var types = Array.isArray(t) ? t : [t];
        if (types.indexOf('Product') < 0) continue;
        if (o.aggregateRating) {
          meta.avg = parseFloat(o.aggregateRating.ratingValue);
          meta.total = parseInt(o.aggregateRating.reviewCount || o.aggregateRating.ratingCount, 10);
        }
        var list = o.review ? (Array.isArray(o.review) ? o.review : [o.review]) : [];
        list.forEach(function (r) {
          var dt = r.datePublished ? Date.parse(r.datePublished) : NaN;
          revs.push({
            id: '',
            rating: r.reviewRating ? parseFloat(r.reviewRating.ratingValue) : NaN,
            body: String(r.reviewBody || r.description || ''),
            date: isNaN(dt) ? null : dt,
            verified: null,
            vine: false
          });
        });
      }
    });
    return { reviews: revs, meta: meta };
  }

  // -------------------------------------------------------------- analysis
  function words(s) { return String(s || '').toLowerCase().replace(/[^a-z0-9\s']/g, ' ').split(/\s+/).filter(Boolean); }
  function shingles(w) {
    var set = {}, count = 0;
    for (var i = 0; i + 2 < w.length; i++) { var k = w[i] + ' ' + w[i + 1] + ' ' + w[i + 2]; if (!set[k]) { set[k] = 1; count++; } }
    return { set: set, count: count };
  }
  function jaccard(a, b) {
    if (!a.count || !b.count) return 0;
    var inter = 0;
    for (var k in a.set) if (b.set[k]) inter++;
    return inter / (a.count + b.count - inter);
  }

  function analyze(data) {
    var rs = data.reviews, n = rs.length, hist = data.hist, meta = data.meta || {};
    var findings = [], penalty = 0;
    function add(level, msg, pts) { findings.push({ level: level, text: msg }); penalty += pts || 0; }

    // 1. Overall rating spread
    if (hist) {
      var five = hist[5], one = hist[1], mid = hist[2] + hist[3] + hist[4];
      if (five >= 90) add('bad', five + '% of all ratings are 5 stars, which is unusually high.', 18);
      else if (five >= 82) add('warn', five + '% of ratings are 5 stars, higher than most genuine products.', 8);
      else add('good', 'The spread of star ratings looks natural (' + five + '% are 5 stars).', 0);
      if (five >= 55 && one >= 20 && mid <= 15) add('warn', 'Ratings are split between 5 and 1 stars with very few in between, a pattern seen with boosted or attacked listings.', 12);
    } else if (n >= 8) {
      var fives = rs.filter(function (r) { return r.rating >= 4.95; }).length;
      var share = Math.round(100 * fives / n);
      if (share >= 90) add('bad', share + '% of the reviews analyzed are 5 stars.', 14);
      else if (share >= 80) add('warn', share + '% of the reviews analyzed are 5 stars.', 6);
    }

    // 2. Verified purchases (Amazon)
    var known = rs.filter(function (r) { return r.verified !== null; });
    // A real product with several reviews and not one verified purchase almost always means the label was not detected.
    if (known.length >= 5 && !known.some(function (r) { return r.verified; })) known = [];
    if (known.length >= 5) {
      var v = known.filter(function (r) { return r.verified; }).length / known.length;
      var vp = Math.round(100 * v);
      if (v < 0.5) add('bad', 'Only ' + vp + '% of these reviews are verified purchases.', 20);
      else if (v < 0.75) add('warn', 'Only ' + vp + '% of these reviews are verified purchases.', 10);
      else add('good', vp + '% of these reviews are verified purchases.', 0);

      var verifiedRated = known.filter(function (r) { return r.verified && !isNaN(r.rating); });
      var allRated = rs.filter(function (r) { return !isNaN(r.rating); });
      if (verifiedRated.length >= 5 && allRated.length >= 5) {
        var avgV = verifiedRated.reduce(function (a, r) { return a + r.rating; }, 0) / verifiedRated.length;
        var avgA = allRated.reduce(function (a, r) { return a + r.rating; }, 0) / allRated.length;
        if (avgA - avgV >= 0.4) add('warn', 'Unverified reviews rate it ' + (avgA - avgV).toFixed(1) + ' stars higher than verified buyers do.', 8);
      }
    }

    // 3. Reviews arriving in bursts
    var dated = rs.filter(function (r) { return r.date; }).map(function (r) { return Math.floor(r.date / 86400000); }).sort(function (a, b) { return a - b; });
    if (dated.length >= 8) {
      var best = 0;
      for (var i = 0, j = 0; i < dated.length; i++) {
        while (dated[i] - dated[j] > 2) j++;
        best = Math.max(best, i - j + 1);
      }
      var burst = best / dated.length;
      if (burst >= 0.5) add('bad', Math.round(burst * 100) + '% of the dated reviews were posted within the same 3 days.', 15);
      else if (burst >= 0.35) add('warn', Math.round(burst * 100) + '% of the dated reviews were posted within the same 3 days.', 7);
      else add('good', 'Reviews are spread over time rather than arriving all at once.', 0);
    }

    // 4. Copy-paste or near-identical text
    var sh = rs.map(function (r) { var w = words(r.body); return w.length >= 15 ? shingles(w) : null; });
    var similarPairs = 0, inSimilar = {};
    for (var a = 0; a < sh.length; a++) {
      if (!sh[a]) continue;
      for (var b = a + 1; b < sh.length; b++) {
        if (sh[b] && jaccard(sh[a], sh[b]) >= 0.5) { similarPairs++; inSimilar[a] = 1; inSimilar[b] = 1; }
      }
    }
    var similarCount = Object.keys(inSimilar).length;
    if (similarCount >= 3 || similarPairs >= 2) add('bad', similarCount + ' reviews share nearly the same wording.', 15);
    else if (similarPairs === 1) add('warn', 'Two reviews share nearly the same wording.', 6);
    else if (n >= 8) add('good', 'No copy-pasted reviews were found.', 0);

    // 5. Very short, generic praise
    if (n >= 8) {
      var short = rs.filter(function (r) { return words(r.body).length <= 10 && r.rating >= 4.5; }).length;
      var shortShare = short / n;
      if (shortShare >= 0.4) add('warn', Math.round(shortShare * 100) + '% are very short 5-star reviews with little detail.', 8);
    }

    // 6. Free or discounted products
    if (n >= 8) {
      var inc = rs.filter(function (r) {
        return r.vine || /in exchange for|received (this|the) (product|item)? ?(for )?(free|at a discount|as a gift)|free product|discounted (product|price) in return|honest review/i.test(r.body);
      }).length;
      var incShare = inc / n;
      if (incShare >= 0.4) add('warn', Math.round(incShare * 100) + '% were written for free or discounted products, which tends to inflate ratings.', 8);
    }

    // Confidence
    var confidence = n >= 25 ? 'good' : n >= 10 ? 'medium' : 'low';
    if (!isNaN(meta.total) && meta.total > 0 && meta.total < 20) add('info', 'Only ' + meta.total + ' ratings in total, so there is little to judge.', 0);

    var score = Math.max(0, Math.min(100, 100 - penalty));
    var label, tone;
    if (score >= 80) { label = 'Looks trustworthy'; tone = 'good'; }
    else if (score >= 60) { label = 'Mixed signals'; tone = 'warn'; }
    else if (score >= 40) { label = 'Be careful'; tone = 'caution'; }
    else { label = 'Many warning signs'; tone = 'bad'; }
    return { score: score, label: label, tone: tone, findings: findings, n: n, confidence: confidence };
  }

  // -------------------------------------------------------------------- UI
  var CSS = ':host{all:initial}*{box-sizing:border-box;font-family:-apple-system,BlinkMacSystemFont,"Helvetica Neue",sans-serif}' +
    '.card{position:fixed;top:84px;right:16px;width:300px;max-width:calc(100vw - 32px);z-index:2147483647;background:#fff;color:#1d1d1f;border-radius:14px;box-shadow:0 6px 24px rgba(0,0,0,.22);border:1px solid rgba(0,0,0,.08);overflow:hidden;font-size:13px;line-height:1.35}' +
    '@media (prefers-color-scheme:dark){.card{background:#2a2a2d;color:#f2f2f2;border-color:rgba(255,255,255,.12)}.muted{color:#aaa!important}.btn{background:#3a3a3e!important;color:#f2f2f2!important}}' +
    '.head{display:flex;align-items:center;gap:10px;padding:10px 12px;cursor:pointer}' +
    '.ring{width:42px;height:42px;border-radius:50%;display:flex;align-items:center;justify-content:center;font-weight:700;font-size:15px;color:#fff;flex:none}' +
    '.good{background:#2e9e4f}.warn{background:#d8a31a}.caution{background:#e0701f}.bad{background:#cf3a30}' +
    '.title{font-weight:600;font-size:13px}.muted{color:#6e6e73;font-size:11.5px}' +
    '.x{margin-left:auto;border:0;background:none;color:inherit;opacity:.5;font-size:16px;cursor:pointer;padding:2px 6px}.x:hover{opacity:1}' +
    '.body{padding:0 12px 12px;border-top:1px solid rgba(128,128,128,.2)}' +
    '.f{display:flex;gap:7px;margin-top:8px}.dot{flex:none;width:8px;height:8px;border-radius:50%;margin-top:5px}' +
    '.dot.good{background:#2e9e4f}.dot.warn{background:#d8a31a}.dot.bad{background:#cf3a30}.dot.info{background:#8e8e93}' +
    '.btn{margin-top:12px;width:100%;border:0;border-radius:8px;padding:7px;background:#ececf0;color:#1d1d1f;font-size:12.5px;cursor:pointer}.btn:disabled{opacity:.6;cursor:default}' +
    '.note{margin-top:10px;font-size:11px}';

  function esc(s) { return String(s).replace(/[&<>"]/g, function (c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]; }); }

  function ensureHost() {
    if (state.host && state.host.isConnected) return;
    state.host = document.createElement('div');
    state.host.setAttribute('data-mb-review-score', '');
    state.root = state.host.attachShadow({ mode: 'open' });
    document.documentElement.appendChild(state.host);
  }
  function removePanel() {
    if (state.host && state.host.parentNode) state.host.parentNode.removeChild(state.host);
    state.host = null; state.root = null; state.sig = '';
  }

  function render(result, data) {
    ensureHost();
    var confText = result.confidence === 'good' ? '' : result.confidence === 'medium' ? ' (moderate confidence)' : ' (low confidence: few reviews)';
    var html = '<style>' + CSS + '</style><div class="card"><div class="head" id="head">' +
      (result.confidence === 'low'
        ? '<div class="ring" style="background:#8e8e93">?</div><div><div class="title">Too few reviews to judge</div><div class="muted">Only ' + result.n + ' reviews could be read, so a score would be a guess</div></div>'
        : '<div class="ring ' + result.tone + '">' + result.score + '</div><div><div class="title">' + esc(result.label) + '</div><div class="muted">Review trust score · ' + result.n + ' reviews checked' + esc(confText) + '</div></div>') +
      '<button class="x" id="close" title="Hide for this page">×</button></div>';
    if (state.open) {
      html += '<div class="body">';
      result.findings.forEach(function (f) {
        html += '<div class="f"><span class="dot ' + f.level + '"></span><span>' + esc(f.text) + '</span></div>';
      });
      if (result.confidence === 'low') html += '<div class="f"><span class="dot info"></span><span>What the ' + result.n + ' visible reviews look like (not enough to trust):</span></div>';
      if (!result.findings.length) html += '<div class="f muted">Not enough information to find patterns.</div>';
      if (state.note) html += '<div class="f"><span class="dot info"></span><span>' + esc(state.note) + '</span></div>';
      if (isAmazon && amazonAsin()) {
        html += '<button class="btn" id="more"' + (state.busy ? ' disabled' : '') + '>' + esc(state.busy || 'Check all reviews') + '</button>';
      }
      html += '<div class="note muted">An estimate from patterns in the reviews shown, not proof that any review is fake or real. It never changes what the site displays.</div></div>';
    }
    html += '</div>';
    state.root.innerHTML = html;
    state.root.getElementById('head').addEventListener('click', function (e) {
      if (e.target.id === 'close') return;
      state.open = !state.open; state.sig = ''; run(true);
    });
    state.root.getElementById('close').addEventListener('click', function () { state.dismissed = true; removePanel(); });
    var more = state.root.getElementById('more');
    if (more) more.addEventListener('click', loadMore);
  }

  function scrollToReviews() {
    var el = document.querySelector('#cm-cr-dp-review-list, #reviewsMedley, #customerReviews, #cm_cr-review_list, [data-hook="reviews-medley-footer"]');
    if (el) el.scrollIntoView({ behavior: 'smooth', block: 'start' });
    else window.scrollTo({ top: document.body.scrollHeight * 0.6, behavior: 'smooth' });
  }
  function renderStub(data) {
    var sig = 'stub|' + data.reviews.length + '|' + state.busy + '|' + (state.note || '');
    if (sig === state.sig && state.host && state.host.isConnected) return;
    state.sig = sig;
    ensureHost();
    var n = data.reviews.length, total = data.meta && data.meta.total;
    var sub = n === 0
      ? 'Individual reviews have not loaded on this page yet' + (total === total && total ? ' (' + total.toLocaleString() + ' ratings)' : '')
      : 'Only ' + n + ' review' + (n === 1 ? '' : 's') + ' loaded so far, not enough to score';
    var html = '<style>' + CSS + '</style><div class="card"><div class="head" id="head">' +
      '<div class="ring" style="background:#8e8e93">?</div>' +
      '<div><div class="title">Review trust score</div><div class="muted">' + esc(sub) + '</div></div>' +
      '<button class="x" id="close" title="Hide for this page">\u00d7</button></div><div class="body">' +
      '<div class="f"><span class="dot info"></span><span>Amazon loads reviews as you scroll. Scroll down to the Customer reviews section and this will score automatically.</span></div>';
    if (state.note) html += '<div class="f"><span class="dot info"></span><span>' + esc(state.note) + '</span></div>';
    html += '<button class="btn" id="scroll">Scroll to reviews</button>';
    if (amazonAsin()) html += '<button class="btn" id="more"' + (state.busy ? ' disabled' : '') + '>' + esc(state.busy || 'Check all reviews') + '</button>';
    html += '</div></div>';
    state.root.innerHTML = html;
    state.root.getElementById('close').addEventListener('click', function () { state.dismissed = true; removePanel(); });
    state.root.getElementById('scroll').addEventListener('click', scrollToReviews);
    var more = state.root.getElementById('more');
    if (more) more.addEventListener('click', loadMore);
  }

  // Called from the app after it reads review pages in a hidden tab.
  var ingestSeen = null;
  window.__mbIngest = function (arr, status, note) {
    if (!ingestSeen) { ingestSeen = {}; state.more.forEach(function (r) { ingestSeen[r.id || r.body.slice(0, 80)] = 1; }); }
    (arr || []).forEach(function (x) {
      var r = { id: x.id || '', rating: decimal(x.star), body: String(x.body || ''), date: parseDate(x.dateText), verified: !!x.verified, vine: !!x.vine };
      var k = r.id || r.body.slice(0, 80);
      if (ingestSeen[k]) return;
      ingestSeen[k] = 1; state.more.push(r);
    });
    state.busy = status || '';
    if (note) state.note = note;
    state.sig = '';
    safeRun(true);
  };
  function crawlViaApp() {
    try {
      var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mbReviewCrawl;
      if (!h) return false;
      state.busy = 'Starting…'; state.note = ''; state.sig = ''; safeRun(true);
      h.postMessage({ asin: amazonAsin(), origin: location.origin });
      return true;
    } catch (e) { return false; }
  }

  // --------------------------------------------------------- loading more
  function loadMore() {
    var asin = amazonAsin();
    if (!asin || state.busy) return;
    if (crawlViaApp()) return;
    var added = 0, page = 1, maxPages = 5;
    function step() {
      if (page > maxPages) { finish(); return; }
      state.busy = 'Checking page ' + page + ' of ' + maxPages + '…'; state.sig = ''; run(true);
      var url = location.origin + '/product-reviews/' + asin + '/?sortBy=recent&reviewerType=all_reviews&pageNumber=' + page;
      var signin = false;
      fetch(url, { credentials: 'include' }).then(function (r) { signin = /\/ap\/(signin|cvf)|signin/i.test(r.url || ''); return r.text(); }).then(function (html) {
        var doc = new DOMParser().parseFromString(html, 'text/html');
        var got = amazonReviews(doc);
        if (!got.length) { state.busy = ''; state.note = signin ? 'Amazon asked for a sign-in on its reviews page, so more reviews could not be loaded. Scrolling down to the reviews on this page still works.' : 'Amazon did not return more reviews. Scrolling down to the reviews on this page still works.'; finish(true); return; }
        got.forEach(function (r) { state.more.push(r); added++; });
        page++;
        setTimeout(step, 700);
      }).catch(function () { state.busy = ''; finish(true); });
    }
    function finish() { state.busy = ''; state.sig = ''; run(true); }
    step();
  }

  // ----------------------------------------------------------------- main
  function collect() {
    var data;
    if (isAmazon) {
      if (!looksLikeAmazonProduct()) return null;
      data = { reviews: amazonReviews(document), hist: amazonHistogram(document), meta: amazonMeta(document) };
      var seen = {};
      data.reviews.forEach(function (r) { seen[r.id || r.body.slice(0, 80)] = 1; });
      state.more.forEach(function (r) {
        var k = r.id || r.body.slice(0, 80);
        if (!seen[k]) { seen[k] = 1; data.reviews.push(r); }
      });
    } else {
      if (!ldCache) ldCache = jsonLd();
      data = { reviews: ldCache.reviews, hist: null, meta: ldCache.meta };
    }
    return data;
  }

  // Amazon rewrites the address (extra parameters) while a page is open; identify the page by product instead.
  function pageKey() { var a = isAmazon ? amazonAsin() : ''; return a ? location.origin + '|' + a : location.href; }

  function run(force) {
    var key = pageKey();
    if (key !== state.url) { state.url = key; state.more = []; ingestSeen = null; state.dismissed = false; state.open = false; state.busy = ''; ldCache = null; removePanel(); }
    if (state.dismissed) return;
    var data = collect();
    if (!data) { removePanel(); return; }
    if (!(data.reviews.length >= 5 || (data.hist && data.reviews.length >= 1))) {
      if (isAmazon) { renderStub(data); } else { removePanel(); }
      return;
    }
    var sig = data.reviews.length + '|' + (data.hist ? [5, 4, 3, 2, 1].map(function (s) { return data.hist[s]; }).join(',') : '') + '|' + state.open + '|' + state.busy;
    if (!force && sig === state.sig) return;
    state.sig = sig;
    render(analyze(data), data);
  }

  var timer = null;
  function safeRun(force) { try { run(force); } catch (e) { if (window.console) console.log('review score error', e); } }
  // Throttle, not debounce: busy pages (Amazon) mutate constantly and would starve a debounce forever.
  function schedule() { if (timer) return; timer = setTimeout(function () { timer = null; safeRun(false); }, 1500); }
  if (isAmazon) {
    new MutationObserver(schedule).observe(document.body || document.documentElement, { childList: true, subtree: true });
    [1200, 3000, 6000, 12000].forEach(function (ms) { setTimeout(function () { safeRun(false); }, ms); });
    schedule();
  } else {
    [1000, 4000, 10000].forEach(function (ms) { setTimeout(function () { safeRun(false); }, ms); });
  }
  window.__mbReviewAnalyze = analyze; // for testing
})();

"""#
}
