import SwiftUI
import WebKit

/// One browser tab: owns a WKWebView and publishes its state to the UI.
final class Tab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate {
    let id = UUID()
    let webView: WKWebView

    /// Which space this tab belongs to.
    var spaceID: UUID
    /// A restored pinned tab in a space you haven't opened yet isn't loaded until you switch to it.
    private var pendingURL: URL?

    @Published var title = "New Tab"
    @Published var url: URL?
    @Published var isLoading = false
    @Published var progress = 0.0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isPinned = false
    /// Set false for private windows so their icons aren't saved to disk.
    var persistFavicons = true

    /// The address a pinned tab was pinned at (what gets restored on launch).
    var pinnedURL: URL?

    /// Called when a page asks to open a new tab (target=_blank, window.open, Cmd+click).
    var onOpenInNewTab: ((URLRequest) -> Void)?
    /// Called after every successful page load (used for history).
    var onVisit: ((String, URL) -> Void)?
    /// Called when a navigation turns into a file download.
    var onDownload: ((WKDownload) -> Void)?

    private var observations: [NSKeyValueObservation] = []

    /// When you last looked at this tab (drives the memory saver).
    var lastActive = Date()
    /// True after the memory saver emptied the page; the tab keeps its title and icon and reloads when opened.
    private(set) var isDiscarded = false

    /// True if the page has a video or audio element that is playing right now.
    func isPlayingMedia(_ done: @escaping (Bool) -> Void) {
        let js = "Array.from(document.querySelectorAll('video,audio')).some(function(m){return !m.paused && !m.ended;})"
        webView.evaluateJavaScript(js) { result, _ in done((result as? Bool) ?? false) }
    }

    /// Frees the page's memory and web process, keeping the tab (title, icon, address) in place.
    /// Leaves the tab alone if it is loading or playing audio/video.
    func discard() {
        guard !isDiscarded, pendingURL == nil, !webView.isLoading,
              let current = webView.url, current.scheme == "http" || current.scheme == "https" else { return }
        let js = "Array.from(document.querySelectorAll('video,audio')).some(function(m){return !m.paused && !m.ended;})"
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self, !self.isDiscarded, self.pendingURL == nil,
                  Date().timeIntervalSince(self.lastActive) > 5 else { return }
            if let playing = result as? Bool, playing { return }
            self.pendingURL = current
            self.isDiscarded = true
            // Empty page on the SAME site (not about:blank) so the site's per-tab login data
            // (sessionStorage) survives and you stay signed in when the tab wakes up.
            self.webView.loadHTMLString("<html><body></body></html>", baseURL: current)
        }
    }

    /// Called when a page opens a popup (window.open). Must return a tab built from the given configuration.
    var onCreatePopup: ((WKWebViewConfiguration) -> Tab?)?
    /// Called when the page closes itself (window.close), e.g. after a sign-in popup finishes.
    var onClose: (() -> Void)?

    /// The version of the Safari installed on this Mac (major.minor, as Safari reports it in its
    /// user agent), so MyBrowser stays current as macOS updates Safari. Falls back to a guess from
    /// the macOS version if Safari can't be read.
    static let safariVersion: String = {
        let paths = ["/Applications/Safari.app",
                     "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app",
                     "/System/Applications/Safari.app"]
        for path in paths {
            if let version = Bundle(path: path)?.infoDictionary?["CFBundleShortVersionString"] as? String {
                let parts = version.split(separator: ".").prefix(2)
                if parts.count >= 1, parts.allSatisfy({ Int($0) != nil }) { return parts.joined(separator: ".") }
            }
        }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.majorVersion >= 26 ? "\(v.majorVersion).\(v.minorVersion)" : "18.6"
    }()

    /// Safari-like identity, because sites such as Google refuse sign-in from unknown embedded browsers.
    static func makeConfiguration(dataStore: WKWebsiteDataStore) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore // .default() persists, .nonPersistent() is private
        config.preferences.isElementFullscreenEnabled = true // YouTube / video full screen button
        config.applicationNameForUserAgent = "Version/\(safariVersion) Safari/605.1.15"
        YouTubeAdBlocker.install(in: config.userContentController)
        SponsorBlock.install(in: config.userContentController)
        AdBlocker.apply(to: config.userContentController)
        PasswordManager.install(in: config.userContentController)
        ReviewChecker.install(in: config.userContentController)
        return config
    }

    convenience init(url: URL? = nil, dataStore: WKWebsiteDataStore = .default(), spaceID: UUID, loadNow: Bool = true) {
        self.init(configuration: Tab.makeConfiguration(dataStore: dataStore), spaceID: spaceID)
        if let url {
            if loadNow {
                webView.load(URLRequest(url: url))
            } else {
                pendingURL = url
                self.url = url
                title = url.host ?? "New Tab"
            }
        }
    }

    init(configuration config: WKWebViewConfiguration, spaceID: UUID) {
        let web = MBWebView(frame: .zero, configuration: config)
        webView = web
        self.spaceID = spaceID
        super.init()
        web.onStartDownload = { [weak self] download in self?.onDownload?(download) }

        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = self
        webView.uiDelegate = self

        observations = [
            webView.observe(\.title) { [weak self] web, _ in
                guard let self, !self.isDiscarded else { return }
                if let t = web.title, !t.isEmpty { self.title = t }
                else { self.title = web.url?.host ?? "New Tab" }
            },
            webView.observe(\.url) { [weak self] web, _ in
                guard let self, !self.isDiscarded else { return }
                self.url = web.url
            },
            webView.observe(\.isLoading) { [weak self] web, _ in self?.isLoading = web.isLoading },
            webView.observe(\.estimatedProgress) { [weak self] web, _ in self?.progress = web.estimatedProgress },
            webView.observe(\.canGoBack) { [weak self] web, _ in self?.canGoBack = web.canGoBack },
            webView.observe(\.canGoForward) { [weak self] web, _ in self?.canGoForward = web.canGoForward },
        ]

        // Pick up the ad blocker when it finishes compiling or the setting changes.
        adBlockObserver = NotificationCenter.default.addObserver(
            forName: .adBlockerUpdate, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            AdBlocker.apply(to: self.webView.configuration.userContentController)
        }
    }

    private var adBlockObserver: NSObjectProtocol?

    deinit {
        if let adBlockObserver { NotificationCenter.default.removeObserver(adBlockObserver) }
    }

    func load(_ url: URL) {
        pendingURL = nil
        isDiscarded = false
        webView.load(URLRequest(url: url))
    }

    /// Loads a deferred (restored but not yet opened) or memory-saved tab.
    func ensureLoaded() {
        lastActive = Date()
        guard let url = pendingURL else { return }
        pendingURL = nil
        isDiscarded = false
        webView.load(URLRequest(url: url))
    }

    /// Loads a restored tab that has never been opened, but leaves memory-saved tabs asleep.
    func ensureLoadedIfNeverOpened() {
        guard !isDiscarded else { return }
        ensureLoaded()
    }

    // MARK: Zoom (remembered for each site)

    private static let zoomKey = "zoomByHost"
    private static let zoomSteps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    private var zoomHost: String? { webView.url?.host?.lowercased() }

    func setZoom(_ value: Double) {
        let zoom = min(max(value, 0.3), 5.0)
        webView.pageZoom = zoom
        guard let host = zoomHost else { return }
        var saved = UserDefaults.standard.dictionary(forKey: Tab.zoomKey) as? [String: Double] ?? [:]
        if abs(zoom - 1.0) < 0.001 { saved.removeValue(forKey: host) } else { saved[host] = zoom }
        UserDefaults.standard.set(saved, forKey: Tab.zoomKey)
    }

    func zoomIn() {
        let current = Double(webView.pageZoom)
        setZoom(Tab.zoomSteps.first { $0 > current + 0.001 } ?? current)
    }

    func zoomOut() {
        let current = Double(webView.pageZoom)
        setZoom(Tab.zoomSteps.last { $0 < current - 0.001 } ?? current)
    }

    func resetZoom() { setZoom(1.0) }

    private func applySavedZoom() {
        guard let host = zoomHost else { return }
        let saved = (UserDefaults.standard.dictionary(forKey: Tab.zoomKey) as? [String: Double])?[host] ?? 1.0
        if abs(Double(webView.pageZoom) - saved) > 0.001 { webView.pageZoom = saved }
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }
    func stop() { webView.stopLoading() }

    // MARK: Find in page

    func find(_ text: String, backwards: Bool = false, completion: @escaping (Bool) -> Void) {
        guard !text.isEmpty else {
            clearFind()
            completion(true)
            return
        }
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.wraps = true
        config.caseSensitive = false
        webView.find(text, configuration: config) { result in
            completion(result.matchFound)
        }
    }

    func clearFind() {
        webView.evaluateJavaScript("window.getSelection().removeAllRanges()", completionHandler: nil)
    }

    // MARK: WKUIDelegate

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Return a web view built from WebKit's configuration so window.opener keeps working
        // (needed by "Sign in with Google" and other OAuth popups). WebKit loads the request itself.
        return onCreatePopup?(configuration)?.webView
    }

    /// File pickers (photo uploads on Facebook, attachments, etc.). WKWebView shows nothing unless we do.
    func webView(_ webView: WKWebView,
                 runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        if let window = webView.window {
            panel.beginSheetModal(for: window) { response in
                completionHandler(response == .OK ? panel.urls : nil)
            }
        } else {
            completionHandler(panel.runModal() == .OK ? panel.urls : nil)
        }
    }

    func webViewDidClose(_ webView: WKWebView) {
        onClose?()
    }

    // MARK: WKNavigationDelegate

    private var lastCrashReload = Date.distantPast

    /// The page's web process crashed or macOS stopped it (often low memory). Without this the page
    /// just freezes or goes blank and menus stop responding, so reload it (at most every 10 seconds).
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !isDiscarded, Date().timeIntervalSince(lastCrashReload) > 10 else { return }
        lastCrashReload = Date()
        if let target = webView.url ?? url, target.scheme == "http" || target.scheme == "https" {
            webView.load(URLRequest(url: target))
        } else {
            webView.reload()
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        applySavedZoom()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isDiscarded, webView.url?.absoluteString != "about:blank" else { return }
        if let url = webView.url { onVisit?(webView.title ?? "", url) }
        loadFavicon()
        PasswordHandler.shared.pageFinished(webView)
    }

    /// Finds the page's best icon (apple-touch-icon / PNG / ICO) and hands it to the shared store.
    private func loadFavicon() {
        guard let pageURL = webView.url, let host = pageURL.host,
              pageURL.scheme == "http" || pageURL.scheme == "https" else { return }
        let js = """
        (function(){
          var best='', bestSize=-1;
          document.querySelectorAll('link[rel*="icon"]').forEach(function(e){
            var h=e.href; if(!h) return;
            if(/\\.svg(\\?|$)/i.test(h) || (e.type||'').indexOf('svg')>=0) return;
            var m=((e.getAttribute('sizes')||'')).match(/(\\d+)x/);
            var size = m ? parseInt(m[1]) : (/apple-touch/.test(e.rel) ? 180 : 16);
            if(size>192) size=1;
            if(size>bestSize){bestSize=size;best=h;}
          });
          return best;
        })()
        """
        let persist = persistFavicons
        webView.evaluateJavaScript(js) { result, _ in
            var iconURL: URL?
            if let string = result as? String, !string.isEmpty { iconURL = URL(string: string) }
            if iconURL == nil { iconURL = URL(string: "\(pageURL.scheme ?? "https")://\(host)/favicon.ico") }
            if let iconURL { FaviconStore.shared.fetch(iconURL: iconURL, host: host, persist: persist) }
        }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        // Cmd+click opens in a new tab.
        if navigationAction.navigationType == .linkActivated,
           navigationAction.modifierFlags.contains(.command) {
            onOpenInNewTab?(navigationAction.request)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        // Anything WebKit can't display (zip, dmg, ...) becomes a download.
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
    }

    func webView(_ webView: WKWebView,
                 navigationAction: WKNavigationAction,
                 didBecome download: WKDownload) {
        onDownload?(download)
    }

    func webView(_ webView: WKWebView,
                 navigationResponse: WKNavigationResponse,
                 didBecome download: WKDownload) {
        onDownload?(download)
    }
}
