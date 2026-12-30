import SwiftUI
import AppKit
import Combine

extension Notification.Name {
    static let mbSystemWoke = Notification.Name("mbSystemWoke")
}

/// Remembers when you last used the browser (keys, clicks, scrolling) in any window, and tells windows
/// when the Mac wakes up or the screen unlocks, so they can go back to the Home Space after you've been away.
final class ActivityTracker {
    static let shared = ActivityTracker()
    static let persistedKey = "lastActivityAt"

    private(set) var last = Date()
    private var monitor: Any?
    private var wakeObservers: [NSObjectProtocol] = []
    private var lastPersist = Date.distantPast

    func start() {
        guard monitor == nil else { return }
        mark()
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] event in
            self?.mark()
            return event
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            wakeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                NotificationCenter.default.post(name: .mbSystemWoke, object: nil)
            })
        }
    }

    func mark() {
        last = Date()
        if last.timeIntervalSince(lastPersist) > 30 {   // keep the saved time reasonably fresh without constant writes
            lastPersist = last
            UserDefaults.standard.set(last.timeIntervalSince1970, forKey: ActivityTracker.persistedKey)
        }
    }
}

enum HomeSpace {
    static let minutesKey = "homeSpaceMinutes"

    /// 0 = never. Default 15 minutes.
    static var minutes: Int {
        UserDefaults.standard.object(forKey: minutesKey) as? Int ?? 15
    }

    /// The Space called "Home" if there is one, otherwise the first Space.
    static var id: UUID {
        let spaces = SpaceStore.shared.spaces
        return (spaces.first { $0.name.trimmingCharacters(in: .whitespaces).lowercased() == "home" } ?? spaces[0]).id
    }

    // Daily schedule ("go back to Home every day at 7:00")
    static let dailyOnKey = "homeSpaceDailyOn"
    static let dailyMinuteKey = "homeSpaceDailyMinute"
    static let dailyLastKey = "homeSpaceDailyLast"

    static var dailyOn: Bool { UserDefaults.standard.bool(forKey: dailyOnKey) }
    static var dailyMinute: Int { UserDefaults.standard.object(forKey: dailyMinuteKey) as? Int ?? 420 }

    /// The most recent scheduled moment that is not in the future (nil if the schedule is off).
    static func lastScheduledMoment(now: Date = Date()) -> Date? {
        guard dailyOn else { return nil }
        let cal = Calendar.current
        guard let today = cal.date(bySettingHour: dailyMinute / 60, minute: dailyMinute % 60, second: 0, of: now) else { return nil }
        return today <= now ? today : cal.date(byAdding: .day, value: -1, to: today)
    }

    static func markDailyDone() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: dailyLastKey)
    }

    /// At launch: a scheduled time has passed since the browser last handled one (e.g. it was closed overnight).
    static func dailyCatchUpDue() -> Bool {
        guard let moment = lastScheduledMoment(),
              let last = UserDefaults.standard.object(forKey: dailyLastKey) as? Double else { return false }
        if last < moment.timeIntervalSince1970 { markDailyDone(); return true }
        return false
    }

    /// True when the browser was last used longer ago than the chosen time (e.g. it was quit overnight).
    static func shouldStartAtHome() -> Bool {
        guard minutes > 0,
              let t = UserDefaults.standard.object(forKey: ActivityTracker.persistedKey) as? Double else { return false }
        return Date().timeIntervalSince1970 - t > Double(minutes) * 60
    }
}

extension BrowserState {
    /// Called every minute and when the Mac wakes: after you've been away for the chosen time,
    /// go back to the Home Space. A tab that is playing audio or video counts as being in use.
    func runHomeReturn() {
        guard !isPrivate, HomeSpace.minutes > 0 else { return }
        let home = HomeSpace.id
        guard currentSpaceID != home,
              Date().timeIntervalSince(ActivityTracker.shared.last) > Double(HomeSpace.minutes) * 60 else { return }
        let go: () -> Void = { [weak self] in
            guard let self, self.currentSpaceID != home else { return }
            self.switchSpace(home, bypassLock: true)
        }
        if let tab = selected {
            tab.isPlayingMedia { playing in
                if !playing { DispatchQueue.main.async(execute: go) }
            }
        } else {
            go()
        }
    }
}

extension BrowserState {
    /// At the scheduled time each day (or when the Mac wakes after it), go back to the Home Space.
    func runDailyReturn() {
        guard !isPrivate, let moment = HomeSpace.lastScheduledMoment(),
              moment.timeIntervalSince1970 > dailyHandled else { return }
        let home = HomeSpace.id
        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            self.dailyHandled = moment.timeIntervalSince1970
            HomeSpace.markDailyDone()
            if self.currentSpaceID != home { self.switchSpace(home, bypassLock: true) }
        }
        if currentSpaceID != home, let tab = selected {
            tab.isPlayingMedia { playing in
                if !playing { DispatchQueue.main.async(execute: finish) }   // otherwise try again next minute
            }
        } else {
            finish()
        }
    }
}
