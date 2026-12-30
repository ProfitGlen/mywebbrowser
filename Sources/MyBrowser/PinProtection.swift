import AppKit
import CryptoKit

/// Makes it harder to close or unpin a pinned tab by accident: a confirmation, and optionally a password.
/// The password is stored only as a salted hash on this Mac. It stops accidental and casual closing, not
/// someone determined who knows how to edit the app's settings files.
enum PinProtection {
    static let askKey = "askBeforeClosingPinned"
    private static let hashKey = "pinnedPasswordHash"
    private static let saltKey = "pinnedPasswordSalt"
    private static var defaults: UserDefaults { .standard }

    static var askBeforeClosing: Bool { defaults.object(forKey: askKey) as? Bool ?? true }
    static var hasPassword: Bool { defaults.string(forKey: hashKey) != nil }

    private static func hash(_ password: String, salt: String) -> String {
        var data = Data((salt + password).utf8)
        for _ in 0..<50_000 { data = Data(SHA256.hash(data: data)) }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    private static func matches(_ password: String) -> Bool {
        guard let stored = defaults.string(forKey: hashKey), let salt = defaults.string(forKey: saltKey) else { return true }
        return hash(password, salt: salt) == stored
    }

    // MARK: Checks used by the browser

    /// Returns true if the pinned tab may be closed.
    static func authorizeClose(_ tab: Tab) -> Bool {
        let name = tab.title.isEmpty ? (tab.url?.host ?? "this tab") : tab.title
        if hasPassword {
            return askPassword(title: "Close pinned tab?", message: "Enter the password to close “\(name)”.")
        }
        guard askBeforeClosing else { return true }
        let alert = NSAlert()
        alert.messageText = "Close the pinned tab “\(name)”?"
        alert.informativeText = "You can pin it again later, but you may lose anything unsaved on the page."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Close Tab")
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Returns true if the tab may be unpinned.
    static func authorizeUnpin(_ tab: Tab) -> Bool {
        guard hasPassword else { return true }
        let name = tab.title.isEmpty ? (tab.url?.host ?? "this tab") : tab.title
        return askPassword(title: "Unpin tab?", message: "Enter the password to unpin “\(name)”.")
    }

    // MARK: Settings actions

    static func setPassword() {
        if hasPassword, !askPassword(title: "Change password", message: "Enter the current password first.") { return }
        let new = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        let again = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        new.placeholderString = "New password"
        again.placeholderString = "Type it again"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
        box.addSubview(new); box.addSubview(again)
        let alert = NSAlert()
        alert.messageText = "Set a password for pinned tabs"
        alert.informativeText = "You will need it to close or unpin a pinned tab. It is stored only on this Mac. If you forget it, you can remove it by deleting pinnedPasswordHash from the app's settings in Terminal."
        alert.accessoryView = box
        alert.addButton(withTitle: "Save Password")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = new
        while alert.runModal() == .alertFirstButtonReturn {
            if new.stringValue.isEmpty {
                alert.informativeText = "The password can't be empty."
            } else if new.stringValue != again.stringValue {
                alert.informativeText = "The two passwords don't match. Try again."
            } else {
                let salt = UUID().uuidString
                defaults.set(salt, forKey: saltKey)
                defaults.set(hash(new.stringValue, salt: salt), forKey: hashKey)
                return
            }
        }
    }

    static func removePassword() {
        guard hasPassword else { return }
        guard askPassword(title: "Remove password", message: "Enter the current password to remove it.") else { return }
        defaults.removeObject(forKey: hashKey)
        defaults.removeObject(forKey: saltKey)
    }

    // MARK: Prompt

    private static func askPassword(title: String, message: String) -> Bool {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.accessoryView = field
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        while alert.runModal() == .alertFirstButtonReturn {
            if matches(field.stringValue) { return true }
            field.stringValue = ""
            alert.informativeText = "That password is not right. Try again."
        }
        return false
    }
}
