import SwiftUI
import WebKit
import Security

/// A saved website login.
struct SavedLogin: Codable, Identifiable, Hashable {
    var host: String
    var username: String
    var password: String
    var id: String { host + "\u{0}" + username }
}

/// Saved logins, kept in the macOS Keychain as one encrypted item (so macOS asks for permission
/// once, not once per site). Nothing is stored in plain files and nothing leaves this Mac.
final class PasswordStore: ObservableObject {
    static let shared = PasswordStore()
    private static let service = "MyBrowser Saved Logins"
    private static let account = "logins"
    private static let neverKey = "neverSavePasswordHosts"

    @Published private(set) var logins: [SavedLogin] = []
    private(set) var loaded = false
    /// If macOS refused access to the Keychain, we never write, so existing logins can't be overwritten.
    private var readFailed = false

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: Self.account]
    }

    private let keychainQueue = DispatchQueue(label: "MyBrowser.keychain")
    private var loading = false
    private var waiting: [() -> Void] = []

    /// Reads the Keychain off the main thread, so a permission prompt from macOS can never freeze the
    /// browser. `done` runs on the main thread afterwards; check `isLoaded` if it matters.
    func whenLoaded(_ done: @escaping () -> Void) {
        if loaded { done(); return }
        waiting.append(done)
        guard !loading else { return }
        loading = true
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        keychainQueue.async {
            var out: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &out)
            let decoded = (out as? Data).flatMap { try? JSONDecoder().decode([SavedLogin].self, from: $0) }
            DispatchQueue.main.async {
                self.loading = false
                if status == errSecSuccess, let decoded {
                    self.logins = decoded
                    self.loaded = true
                    self.readFailed = false
                } else if status == errSecItemNotFound {
                    self.loaded = true
                    self.readFailed = false
                } else {
                    self.readFailed = true // denied or unreadable: try again next time, never overwrite
                }
                let callbacks = self.waiting
                self.waiting = []
                callbacks.forEach { $0() }
            }
        }
    }

    private func persist() {
        guard loaded, !readFailed, let data = try? JSONEncoder().encode(logins) else { return }
        let base = query
        keychainQueue.async {
            let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                var add = base
                add[kSecValueData as String] = data
                SecItemAdd(add as CFDictionary, nil)
            }
        }
    }

    /// Saved logins for a site (only meaningful once `whenLoaded` has finished).
    func matches(host: String) -> [SavedLogin] {
        logins.filter { $0.host == host }
    }

    /// Adds or updates a login; the newest goes first so it is the one filled in.
    func save(host: String, username: String, password: String) {
        whenLoaded {
            guard self.loaded else { return }
            self.logins.removeAll { $0.host == host && $0.username == username }
            self.logins.insert(SavedLogin(host: host, username: username, password: password), at: 0)
            self.persist()
        }
    }

    func remove(_ login: SavedLogin) {
        whenLoaded {
            self.logins.removeAll { $0 == login }
            self.persist()
        }
    }

    // Sites you chose "Never Save" for.
    var neverSaveHosts: [String] {
        UserDefaults.standard.stringArray(forKey: Self.neverKey) ?? []
    }
    func neverSave(_ host: String) {
        var hosts = neverSaveHosts
        if !hosts.contains(host) { hosts.append(host) }
        UserDefaults.standard.set(hosts, forKey: Self.neverKey)
        objectWillChange.send()
    }
    func allowSaving(_ host: String) {
        UserDefaults.standard.set(neverSaveHosts.filter { $0 != host }, forKey: Self.neverKey)
        objectWillChange.send()
    }
}

enum PasswordManager {
    static let defaultsKey = "savePasswords"
    static let handlerName = "mbPasswords"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    /// Runs in an isolated world, so the page's own scripts can't see or call into it.
    static func install(in controller: WKUserContentController) {
        guard isEnabled else { return }
        controller.add(PasswordHandler.shared, contentWorld: .defaultClient, name: handlerName)
        controller.addUserScript(WKUserScript(source: source,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true,
                                              in: .defaultClient))
    }

    static let source = #"""
    (function () {
      if (window.__mbPw) return;
      window.__mbPw = true;
      function post(m) { try { window.webkit.messageHandlers.mbPasswords.postMessage(m); } catch (e) {} }
      function visible(el) {
        var r = el.getBoundingClientRect(), s = getComputedStyle(el);
        return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none';
      }
      function passwordFields() {
        return Array.prototype.filter.call(document.querySelectorAll('input[type=password]'), visible);
      }
      function usernameFor(pw) {
        var scope = pw.form || document;
        var before = null;
        Array.prototype.forEach.call(scope.querySelectorAll('input'), function (i) {
          var t = (i.type || 'text').toLowerCase();
          if ((t === 'text' || t === 'email' || t === 'tel') && !i.disabled && !i.readOnly && visible(i) &&
              (i.compareDocumentPosition(pw) & Node.DOCUMENT_POSITION_FOLLOWING)) before = i;
        });
        return before;
      }
      function setValue(el, v) {
        var d = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
        d.set.call(el, v);
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      }

      // Remember what was typed when a sign-in is submitted.
      function capture() {
        var pws = passwordFields().filter(function (p) { return p.value; });
        if (!pws.length) return;
        var pw = pws[0], u = usernameFor(pw);
        post({ type: 'capture', username: u ? u.value : '', password: pw.value });
        var tries = 0;
        var iv = setInterval(function () {
          tries++;
          if (!document.contains(pw) || !visible(pw)) { clearInterval(iv); post({ type: 'gone' }); }
          else if (tries > 24) clearInterval(iv);
        }, 500);
      }
      document.addEventListener('submit', capture, true);
      document.addEventListener('click', function (e) {
        var t = e.target && e.target.closest && e.target.closest('button,input[type=submit],[role=button]');
        if (t) capture();
      }, true);
      document.addEventListener('keydown', function (e) {
        if (e.key === 'Enter' && e.target && e.target.tagName === 'INPUT') capture();
      }, true);

      // Ask the app for a saved login when a sign-in form shows up (once per field).
      var asked = new WeakSet(), timer = null;
      function askFill() {
        var pws = passwordFields();
        if (pws.length !== 1) return; // sign-up forms with "confirm password" are left alone
        var pw = pws[0];
        if (asked.has(pw) || pw.value || /new-password/i.test(pw.getAttribute('autocomplete') || '')) return;
        asked.add(pw);
        post({ type: 'fields' });
      }
      function schedule() { clearTimeout(timer); timer = setTimeout(askFill, 400); }
      new MutationObserver(schedule).observe(document.documentElement, { childList: true, subtree: true });
      schedule();

      window.__mbFill = function (u, p) {
        var pws = passwordFields();
        if (pws.length !== 1 || pws[0].value) return;
        var user = usernameFor(pws[0]);
        if (user && !user.value && u) setValue(user, u);
        setValue(pws[0], p);
      };
    })();
    """#
}

/// Receives messages from pages: remembers submitted sign-ins, offers to save them, and fills saved ones.
final class PasswordHandler: NSObject, WKScriptMessageHandler {
    static let shared = PasswordHandler()

    private struct Pending { let host: String; let username: String; let password: String; let time: Date }
    private var pending: [ObjectIdentifier: Pending] = [:]

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard PasswordManager.isEnabled, message.frameInfo.isMainFrame, let web = message.webView,
              let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        // Use the origin the browser reports, never one claimed by the page.
        let origin = message.frameInfo.securityOrigin
        guard origin.protocol == "https" || origin.host == "localhost" else { return }
        let host = origin.host.lowercased()
        let isPrivate = !web.configuration.websiteDataStore.isPersistent

        switch type {
        case "fields":
            fill(web, host: host)
        case "capture":
            guard !isPrivate, !PasswordStore.shared.neverSaveHosts.contains(host),
                  let password = body["password"] as? String, !password.isEmpty else { return }
            let username = (body["username"] as? String) ?? ""
            pending[ObjectIdentifier(web)] = Pending(host: host, username: username, password: password, time: Date())
        case "gone":
            offerSave(web)
        default:
            break
        }
    }

    /// After a page loads, a sign-in that was just submitted and whose form is no longer there succeeded.
    func pageFinished(_ web: WKWebView) {
        let key = ObjectIdentifier(web)
        guard let p = pending[key] else { return }
        guard Date().timeIntervalSince(p.time) < 30 else { pending[key] = nil; return }
        guard web.url?.host?.lowercased() == p.host else { return }
        web.evaluateJavaScript("!!document.querySelector('input[type=password]')", in: nil, in: .defaultClient) { [weak self, weak web] result in
            guard let self, let web else { return }
            if case .success(let value) = result, let stillThere = value as? Bool, !stillThere {
                self.offerSave(web)
            }
        }
    }

    private func fill(_ web: WKWebView, host: String) {
        PasswordStore.shared.whenLoaded { [weak self, weak web] in
            guard let self, let web,
                  let login = PasswordStore.shared.matches(host: host).first,
                  let u = self.jsString(login.username), let p = self.jsString(login.password) else { return }
            web.evaluateJavaScript("window.__mbFill && window.__mbFill(\(u), \(p))", in: nil, in: .defaultClient) { _ in }
        }
    }

    private func jsString(_ s: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: s, options: .fragmentsAllowed) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func offerSave(_ web: WKWebView) {
        let key = ObjectIdentifier(web)
        guard let p = pending.removeValue(forKey: key) else { return }
        let store = PasswordStore.shared
        store.whenLoaded { [weak self, weak web] in
            guard let self, let web, store.loaded else { return }
            self.showSaveAlert(web, p.host, p.username, p.password)
        }
    }

    private func showSaveAlert(_ web: WKWebView, _ host: String, _ username: String, _ password: String) {
        let store = PasswordStore.shared
        let existing = store.matches(host: host).first { $0.username == username }
        if existing?.password == password { return } // already saved, nothing to ask

        let alert = NSAlert()
        alert.messageText = existing == nil ? "Save password for \(host)?" : "Update saved password for \(host)?"
        alert.informativeText = username.isEmpty
            ? "MyBrowser can fill this in for you next time. It is stored in your Mac's Keychain."
            : "Username: \(username)\n\nMyBrowser can fill this in for you next time. It is stored in your Mac's Keychain."
        alert.addButton(withTitle: existing == nil ? "Save" : "Update")
        alert.addButton(withTitle: "Not Now")
        alert.addButton(withTitle: "Never for This Site")

        let handle: (NSApplication.ModalResponse) -> Void = { response in
            switch response {
            case .alertFirstButtonReturn:
                store.save(host: host, username: username, password: password)
            case .alertThirdButtonReturn:
                store.neverSave(host)
            default:
                break
            }
        }
        if let window = web.window {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }
}

/// Settings section: turn it on or off, review or remove saved logins.
struct PasswordSettingsSection: View {
    @AppStorage(PasswordManager.defaultsKey) private var enabled = true
    @ObservedObject private var store = PasswordStore.shared

    var body: some View {
        Section("Passwords") {
            Toggle("Offer to save and fill passwords", isOn: $enabled)
            Text("Saved in your Mac's Keychain, never sent anywhere. macOS may ask permission to use the Keychain after an update; choose Always Allow. Applies to tabs opened after you change it.")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(store.logins) { login in
                HStack {
                    VStack(alignment: .leading) {
                        Text(login.host)
                        if !login.username.isEmpty {
                            Text(login.username).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button { store.remove(login) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Delete this saved password")
                }
            }
            ForEach(store.neverSaveHosts, id: \.self) { host in
                HStack {
                    Text("Never save for \(host)").foregroundStyle(.secondary)
                    Spacer()
                    Button("Allow") { store.allowSaving(host) }
                        .buttonStyle(.borderless)
                }
            }
        }
        .onAppear { store.whenLoaded {} }
    }
}
