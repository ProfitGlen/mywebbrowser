import WebKit
import AppKit

/// Reads many pages of an Amazon product's reviews, one page at a time, in a hidden tab that shares your
/// Amazon sign-in. It behaves like you clicking "See more reviews", at a relaxed pace, and hands what it
/// reads to the review trust score badge. Nothing leaves your Mac.
final class ReviewCrawlHandler: NSObject, WKScriptMessageHandler {
    static let shared = ReviewCrawlHandler()
    static let handlerName = "mbReviewCrawl"
    private var running = Set<ObjectIdentifier>()

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let asin = body["asin"] as? String,
              let origin = body["origin"] as? String,
              let page = message.webView,
              asin.range(of: "^[A-Za-z0-9]{10}$", options: .regularExpression) != nil,
              let base = URL(string: origin), base.scheme == "https",
              let host = base.host, host.range(of: "(^|\\.)amazon\\.[a-z.]+$", options: .regularExpression) != nil
        else { return }
        let key = ObjectIdentifier(page)
        if running.contains(key) { return }
        running.insert(key)
        Task { @MainActor [weak page] in
            if let page {
                let crawler = ReviewCrawler(store: page.configuration.websiteDataStore)
                await crawler.run(asin: asin, origin: origin, report: page)
            }
            self.running.remove(key)
        }
    }
}

@MainActor
final class ReviewCrawler: NSObject, WKNavigationDelegate {
    private let web: WKWebView
    private var window: NSWindow?
    private var cont: CheckedContinuation<Bool, Never>?
    private var loadID = 0

    init(store: WKWebsiteDataStore) {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = store
        cfg.applicationNameForUserAgent = "Version/\(Tab.safariVersion) Safari/605.1.15"
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 900), configuration: cfg)
        super.init()
        web.navigationDelegate = self
        // A web view that isn't in any window can be paused by the system, so give it an invisible one.
        let w = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1100, height: 900),
                         styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.alphaValue = 0.01
        w.ignoresMouseEvents = true
        w.hasShadow = false
        w.contentView = web
        w.orderFrontRegardless()
        window = w
    }

    private func closeWindow() {
        window?.orderOut(nil)
        window?.contentView = nil
        window?.close()
        window = nil
    }

    private func load(_ url: URL) async -> Bool {
        loadID += 1
        let id = loadID
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            cont = c
            web.load(URLRequest(url: url))
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
                if let self, self.loadID == id { self.finish(false) }
            }
        }
    }

    private func finish(_ ok: Bool) {
        let c = cont
        cont = nil
        c?.resume(returning: ok)
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in self.finish(true) }
    }
    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finish(false) }
    }
    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finish(false) }
    }

    private static let extractJS = """
    (function () {
      var blocked = /\\/ap\\/(signin|cvf)|\\/errors\\/validateCaptcha/.test(location.href) ||
        /robot check|sign-in|sign in/i.test(document.title);
      var out = [];
      document.querySelectorAll('[data-hook="review"], [id^="customer_review"], div.review[id]').forEach(function (el) {
        function t(sel) { var n = el.querySelector(sel); return n ? (n.textContent || '').replace(/\\s+/g, ' ').trim() : ''; }
        out.push({
          id: el.id || '',
          star: t('[data-hook="review-star-rating"], [data-hook="cmps-review-star-rating"], [data-hook*="review-star-rating"], .review-rating .a-icon-alt'),
          body: t('[data-hook="review-body"], .review-text-content'),
          dateText: t('[data-hook="review-date"], .review-date'),
          verified: !!el.querySelector('[data-hook="avp-badge"], [data-hook="avp-badge-linkless"]') || /verified purchase/i.test(el.textContent || ''),
          vine: !!el.querySelector('[data-hook*="vine"]')
        });
      });
      return JSON.stringify({ blocked: blocked, reviews: out, title: document.title, url: location.href });
    })()
    """

    private func read() async -> (blocked: Bool, reviews: String, count: Int, info: String) {
        await withCheckedContinuation { (c: CheckedContinuation<(blocked: Bool, reviews: String, count: Int, info: String), Never>) in
            web.evaluateJavaScript(Self.extractJS) { result, _ in
                guard let s = result as? String, let data = s.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    c.resume(returning: (false, "[]", 0, "page could not be read")); return
                }
                let blocked = obj["blocked"] as? Bool ?? false
                let arr = obj["reviews"] as? [Any] ?? []
                let json = (try? JSONSerialization.data(withJSONObject: arr)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                let info = "page title: \(obj["title"] as? String ?? "?") | address: \((obj["url"] as? String ?? "?").prefix(90))"
                c.resume(returning: (blocked, json, arr.count, info))
            }
        }
    }

    private static let diagJS = """
    (function () {
      window.scrollTo(0, document.body.scrollHeight);
      var hooks = {};
      document.querySelectorAll('[data-hook]').forEach(function (e) { var h = e.getAttribute('data-hook'); hooks[h] = (hooks[h] || 0) + 1; });
      var names = Object.keys(hooks).slice(0, 14).map(function (k) { return k + ':' + hooks[k]; }).join(', ');
      var txt = (document.body ? document.body.innerText : '').replace(/\\s+/g, ' ').trim().slice(0, 160);
      return 'hooks[' + names + '] text[' + txt + ']';
    })()
    """

    private func peek() async -> String {
        await withCheckedContinuation { (c: CheckedContinuation<String, Never>) in
            web.evaluateJavaScript(Self.diagJS) { result, _ in c.resume(returning: (result as? String) ?? "no details") }
        }
    }

    private func jsString(_ s: String) -> String {
        (try? JSONEncoder().encode(s)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    private func report(_ page: WKWebView, reviews: String, status: String, note: String) {
        let js = "window.__mbIngest && window.__mbIngest(\(reviews), \(jsString(status)), \(jsString(note)))"
        page.evaluateJavaScript(js, in: nil, in: ReviewChecker.world) { _ in }
    }

    func run(asin: String, origin: String, report page: WKWebView) async {
        defer { closeWindow() }
        // Amazon only lets anyone page through about 100 reviews per view, and sometimes repeats the same
        // page. So read several different views (sort order x star rating) and stop each one as soon as a
        // page brings nothing new.
        struct View { let sort: String; let star: String; let maxPages: Int }
        var views: [View] = [View(sort: "recent", star: "all_stars", maxPages: 10),
                             View(sort: "helpful", star: "all_stars", maxPages: 10)]
        for star in ["five_star", "one_star", "four_star", "two_star", "three_star"] {
            views.append(View(sort: "recent", star: star, maxPages: 5))
        }
        let loadCap = 45
        var loads = 0
        var seen = Set<String>()
        var viewReport: [String] = []
        var failedNote = ""

        outer: for v in views {
            var newInView = 0
            for p in 1...v.maxPages {
                if loads >= loadCap { break outer }
                loads += 1
                report(page, reviews: "[]", status: "Reading reviews… \(seen.count) found (page \(loads))", note: "")
                guard let url = URL(string: "\(origin)/product-reviews/\(asin)/?ie=UTF8&reviewerType=all_reviews&sortBy=\(v.sort)&filterByStar=\(v.star)&pageNumber=\(p)") else { break }
                let ok = await load(url)
                if !ok { failedNote = "A reviews page did not finish loading, so reading stopped early."; break outer }
                try? await Task.sleep(nanoseconds: 700_000_000)
                var r = await read()
                var tries = 0
                while r.count == 0 && !r.blocked && tries < 5 {
                    tries += 1
                    _ = await peek()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    r = await read()
                }
                if r.blocked {
                    failedNote = seen.isEmpty
                        ? "Amazon asked for a sign-in or a robot check on its reviews page (\(r.info)). Sign in to Amazon in this browser, then try again."
                        : "Amazon asked for a sign-in or a check part-way, so reading stopped with \(seen.count) reviews."
                    break outer
                }
                if r.count == 0 {
                    if seen.isEmpty {
                        let details = await peek()
                        failedNote = "Found no reviews on Amazon's reviews page (\(r.info)) \(details)"
                        break outer
                    }
                    break // this view has no more pages
                }
                // count how many of this page's reviews are new
                var fresh = 0
                if let data = r.reviews.data(using: .utf8),
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    for item in arr {
                        let id = (item["id"] as? String) ?? ""
                        let body = String(((item["body"] as? String) ?? "").prefix(80))
                        let key = id.isEmpty ? body : id
                        if !key.isEmpty, seen.insert(key).inserted { fresh += 1 }
                    }
                }
                newInView += fresh
                report(page, reviews: r.reviews, status: "Reading reviews… \(seen.count) found (page \(loads))", note: "")
                try? await Task.sleep(nanoseconds: UInt64.random(in: 800_000_000...1_500_000_000))
                if fresh == 0 { break } // Amazon repeated itself: move on to the next view
            }
            viewReport.append("\(v.star.replacingOccurrences(of: "_star", with: "").replacingOccurrences(of: "_stars", with: ""))/\(v.sort):\(newInView)")
        }
        let summary = "Read \(seen.count) different reviews from \(loads) pages (" + viewReport.joined(separator: ", ") + ")."
        report(page, reviews: "[]", status: "", note: failedNote.isEmpty ? summary : failedNote + " " + summary)
    }
}
