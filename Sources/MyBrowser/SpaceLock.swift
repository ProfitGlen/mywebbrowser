import SwiftUI
import AppKit

/// An optional PIN for any Space. Entering a locked Space (or deleting it) asks for the PIN. The PIN is stored
/// only as a salted hash on this Mac. It keeps casual visitors out of a Space; it is not strong security, and the
/// browser's History and Downloads are shared by all Spaces.
enum SpaceLock {
    private static let key = "spaceLocks"   // [spaceID: [salt, hash]]
    private static var defaults: UserDefaults { .standard }

    private static var table: [String: [String]] {
        get { defaults.dictionary(forKey: key) as? [String: [String]] ?? [:] }
        set { defaults.set(newValue, forKey: key) }
    }

    static func isLocked(_ id: UUID) -> Bool { table[id.uuidString] != nil }

    static func forget(_ id: UUID) {
        var t = table
        t.removeValue(forKey: id.uuidString)
        table = t
    }

    private static func matches(_ pin: String, for id: UUID) -> Bool {
        guard let pair = table[id.uuidString], pair.count == 2 else { return true }
        return PinProtection.hash(pin, salt: pair[0]) == pair[1]
    }

    /// Asks for the Space's PIN. Returns true if it is right (or the Space has no PIN).
    static func authorize(_ space: Space, title: String? = nil) -> Bool {
        guard isLocked(space.id) else { return true }
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "PIN"
        let alert = NSAlert()
        alert.messageText = title ?? "“\(space.name)” is locked"
        alert.informativeText = "Enter the PIN to open this Space."
        alert.accessoryView = field
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        while alert.runModal() == .alertFirstButtonReturn {
            if matches(field.stringValue, for: space.id) { return true }
            field.stringValue = ""
            alert.informativeText = "That PIN is not right. Try again."
        }
        return false
    }

    static func setPIN(for space: Space) {
        if isLocked(space.id), !authorize(space, title: "Change PIN for “\(space.name)”") { return }
        let new = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 220, height: 24))
        let again = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        new.placeholderString = "New PIN (4 to 12 digits)"
        again.placeholderString = "Type it again"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 56))
        box.addSubview(new); box.addSubview(again)
        let alert = NSAlert()
        alert.messageText = "Set a PIN for “\(space.name)”"
        alert.informativeText = "You'll need it each time you open this Space. If you forget it, you can clear all Space PINs by running this in Terminal: defaults delete com.local.MyBrowser spaceLocks"
        alert.accessoryView = box
        alert.addButton(withTitle: "Save PIN")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = new
        while alert.runModal() == .alertFirstButtonReturn {
            let pin = new.stringValue
            if pin.count < 4 || pin.count > 12 || !pin.allSatisfy({ $0.isNumber }) {
                alert.informativeText = "The PIN must be 4 to 12 digits."
            } else if pin != again.stringValue {
                alert.informativeText = "The two PINs don't match. Try again."
            } else {
                let salt = UUID().uuidString
                var t = table
                t[space.id.uuidString] = [salt, PinProtection.hash(pin, salt: salt)]
                table = t
                return
            }
        }
    }

    static func removePIN(for space: Space) {
        guard isLocked(space.id), authorize(space, title: "Remove PIN from “\(space.name)”") else { return }
        forget(space.id)
    }
}

/// A small padlock on a Space's icon when it has a PIN.
struct SpaceLockBadge: View {
    let id: UUID
    var body: some View {
        if SpaceLock.isLocked(id) {
            Image(systemName: "lock.fill")
                .font(.system(size: 7, weight: .bold))
                .foregroundStyle(.white)
                .padding(2)
                .background(Circle().fill(Color.black.opacity(0.65)))
                .offset(x: 2, y: 2)
        }
    }
}
