import Foundation
import ManagedSettings
import FamilyControls
import DeviceActivity

enum SharedKeys {
    static let netPoints = "sharedNetPoints"
    static let earnedPoints = "sharedEarnedPoints"
    static let lastUpdated = "sharedLastUpdated"
    static let isBlocking = "sharedIsBlocking"
    static let activitySelection = "sharedActivitySelection"
    static let minutesPerPenalty = "sharedMinutesPerPenalty"

    // MARK: - Screen Time Event Log
    // Extension appends "eventName|timestamp" for every threshold fired.
    // Main app compares log count against Core Data total to find the delta.
    static let screenTimeEventLog = "sharedScreenTimeEventLog"     // [String]

    // MARK: - Max Daily Screen Time Limit
    /// Hard ceiling in minutes. 0 = no limit.
    static let maxDailyScreenTimeMinutes = "sharedMaxDailyScreenTimeMinutes"
    /// Set true once the ceiling is hit. Date-stamped so it self-expires.
    static let isHardBlocked = "sharedIsHardBlocked"
    static let hardBlockDate = "sharedHardBlockDate"

    // MARK: - Legacy keys (no longer written, kept so old data isn't orphaned)
    static let lastConsumedTimestamp    = "sharedLastConsumedTimestamp"
    static let lastConsumedDate         = "sharedLastConsumedDate"
    static let highWaterMark            = "sharedHighWaterMark"
    static let highWaterMarkDate        = "sharedHighWaterMarkDate"
    static let minuteWatermark          = "sharedMinuteWatermark"
    static let minuteWatermarkDate      = "sharedMinuteWatermarkDate"
    static let consumedEventNames       = "sharedConsumedEventNames"
    static let consumedEventNamesDate   = "sharedConsumedEventNamesDate"
    static let pendingScreenTimeMinutes = "sharedPendingScreenTimeMinutes"
    static let pendingScreenTimeDate    = "sharedPendingScreenTimeDate"

    // MARK: - Overdraft (borrowing below zero)
    /// Points you may go below zero today before apps lock.
    static let overdraftActive      = "sharedOverdraftActive"
    /// A raised overdraft waiting to take effect, and the day it starts.
    static let overdraftPending     = "sharedOverdraftPending"
    static let overdraftPendingDate = "sharedOverdraftPendingDate"

    // MARK: - Daily history for coaching notifications
    /// JSON of [yyyy-MM-dd: DailyRecord.Day], last ~60 days.
    static let dailyRecords = "sharedDailyRecords"

    // MARK: - Blocking
    static let blockingEvents = "sharedBlockingEvents"

    // MARK: - Daily counters (extension)
    static let screenTimeEventsTodayCount = "sharedScreenTimeEventsTodayCount"
    static let screenTimeEventsTodayDate  = "sharedScreenTimeEventsTodayDate"
    static let lastIntervalStartDate      = "lastIntervalStartDate"

    // MARK: - Debug log
    static let debugLog = "sharedDebugLog"
}

/// Event names shared between the main app (which registers them) and the
/// monitor extension (which receives them). Defined once so the two processes
/// can never drift apart on a string literal.
enum SharedEventNames {
    static let screenUsagePrefix = "screenUsage_"
    static let dailyLimitReached = "dailyLimitReached"
}

/// Single source of truth for the "yyyy-MM-dd" day key used across processes.
///
/// Pinned to en_US_POSIX and the Gregorian calendar: a device set to a
/// non-Gregorian calendar would otherwise produce a different string in the
/// app than in the extension, and every day comparison would silently fail.
enum SharedDate {
    static func todayString(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

/// The hard daily-limit lockout, readable and writable from every target.
///
/// Deliberately date-stamped rather than reset on a lifecycle callback:
/// `intervalDidStart` fires on *every* `startMonitoring` call, not only at
/// midnight, so anything cleared there can be wiped mid-day. Comparing a
/// stored date against today is immune to that.
enum HardBlock {

    /// True only if the lockout was set today.
    static func isActive(in defaults: UserDefaults?) -> Bool {
        guard let defaults else { return false }
        guard defaults.bool(forKey: SharedKeys.isHardBlocked) else { return false }
        return defaults.string(forKey: SharedKeys.hardBlockDate) == SharedDate.todayString()
    }

    static func activate(in defaults: UserDefaults?) {
        defaults?.set(true, forKey: SharedKeys.isHardBlocked)
        defaults?.set(SharedDate.todayString(), forKey: SharedKeys.hardBlockDate)
    }

    static func clear(in defaults: UserDefaults?) {
        defaults?.set(false, forKey: SharedKeys.isHardBlocked)
        defaults?.set("", forKey: SharedKeys.hardBlockDate)
    }

    /// Clears a lockout left over from a previous day. Safe to call often.
    /// Returns true if something was actually cleared.
    @discardableResult
    static func clearIfStale(in defaults: UserDefaults?) -> Bool {
        guard let defaults else { return false }
        guard defaults.bool(forKey: SharedKeys.isHardBlocked) else { return false }
        guard defaults.string(forKey: SharedKeys.hardBlockDate) != SharedDate.todayString() else {
            return false
        }
        clear(in: defaults)
        return true
    }

    /// The configured ceiling in minutes. 0 means no limit.
    static func limit(in defaults: UserDefaults?) -> Int {
        max(0, defaults?.integer(forKey: SharedKeys.maxDailyScreenTimeMinutes) ?? 0)
    }
}

/// How far below zero points can go before apps lock, readable from every
/// target. Apps lock when net points reach -active(in:).
///
/// Lowering the overdraft (stricter) applies at once. Raising it after
/// tracked apps have been used today waits until tomorrow, so it can't be
/// used to unlock apps mid-binge.
enum Overdraft {

    /// Most points anyone can borrow.
    static let maximum = 30

    /// Today's overdraft. Promotes a pending raise once its day arrives.
    static func active(in defaults: UserDefaults?) -> Int {
        guard let defaults else { return 0 }
        promoteIfDue(in: defaults)
        return clamp(defaults.integer(forKey: SharedKeys.overdraftActive))
    }

    /// A raise waiting for tomorrow, if there is one.
    static func pending(in defaults: UserDefaults?) -> Int? {
        guard let defaults else { return nil }
        promoteIfDue(in: defaults)
        guard let date = defaults.string(forKey: SharedKeys.overdraftPendingDate), !date.isEmpty else {
            return nil
        }
        return clamp(defaults.integer(forKey: SharedKeys.overdraftPending))
    }

    /// Records the overdraft the user chose in Settings.
    /// - Parameter usageLoggedToday: true once tracked apps have been used today.
    static func request(_ value: Int, in defaults: UserDefaults?, usageLoggedToday: Bool) {
        guard let defaults else { return }
        let requested = clamp(value)
        let current = active(in: defaults)

        if requested <= current || !usageLoggedToday {
            defaults.set(requested, forKey: SharedKeys.overdraftActive)
            clearPending(in: defaults)
            return
        }

        // Raising mid-day: leave an existing identical request alone so its
        // start date isn't pushed back every time settings are saved.
        if pending(in: defaults) == requested { return }
        defaults.set(requested, forKey: SharedKeys.overdraftPending)
        defaults.set(tomorrowString(), forKey: SharedKeys.overdraftPendingDate)
    }

    private static func promoteIfDue(in defaults: UserDefaults) {
        guard let date = defaults.string(forKey: SharedKeys.overdraftPendingDate),
              !date.isEmpty,
              date <= SharedDate.todayString() else { return }
        defaults.set(clamp(defaults.integer(forKey: SharedKeys.overdraftPending)),
                     forKey: SharedKeys.overdraftActive)
        clearPending(in: defaults)
    }

    private static func clearPending(in defaults: UserDefaults) {
        defaults.removeObject(forKey: SharedKeys.overdraftPending)
        defaults.set("", forKey: SharedKeys.overdraftPendingDate)
    }

    private static func clamp(_ value: Int) -> Int {
        min(max(0, value), maximum)
    }

    private static func tomorrowString() -> String {
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        return SharedDate.todayString(tomorrow)
    }
}

/// The latest known net points for each day, written by the app on every
/// update and by the extension on every screen time minute. The last write
/// of a day is its end-of-day balance (or close to it). Used by the
/// coaching notifications to spot streaks.
enum DailyRecord {

    struct Day: Codable {
        var netPoints: Int
        var earnedPoints: Int
    }

    private static let daysKept = 60

    static func record(netPoints: Int, earnedPoints: Int?, in defaults: UserDefaults?) {
        guard let defaults else { return }
        var all = load(from: defaults)
        let key = SharedDate.todayString()
        var day = all[key] ?? Day(netPoints: netPoints, earnedPoints: earnedPoints ?? 0)
        day.netPoints = netPoints
        if let earnedPoints { day.earnedPoints = earnedPoints }
        all[key] = day

        if all.count > daysKept {
            for oldKey in all.keys.sorted().prefix(all.count - daysKept) {
                all[oldKey] = nil
            }
        }
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: SharedKeys.dailyRecords)
        }
    }

    static func load(from defaults: UserDefaults?) -> [String: Day] {
        guard let data = defaults?.data(forKey: SharedKeys.dailyRecords),
              let decoded = try? JSONDecoder().decode([String: Day].self, from: data) else {
            return [:]
        }
        return decoded
    }
}

/// Names and timing for the per-minute screenUsage events.
///
/// Every startMonitoring makes DeviceActivity count usage from zero again
/// (seen in the debug log: screenUsage_1 fired again 30 minutes after a
/// mid-day restart). With fixed names, today's already-logged events then
/// looked like repeats and were ignored, so a mid-day restart — e.g. adding
/// an app — handed out free minutes until usage caught up.
///
/// So each restart names its events after the minutes already logged today
/// (its "base"): the first session of a day keeps "screenUsage_N"; a session
/// started with 58 minutes logged uses "screenUsage_b58_mN". New names mean
/// new minutes count straight away, while true repeats within a session are
/// still caught by name.
enum MonitorSession {

    static let baseKey  = "sharedMonitorSessionBase"   // minutes logged at start
    static let startKey = "sharedMonitorSessionStart"  // epoch seconds

    static func eventName(base: Int, minuteMark: Int) -> String {
        base == 0
            ? "\(SharedEventNames.screenUsagePrefix)\(minuteMark)"
            : "\(SharedEventNames.screenUsagePrefix)b\(base)_m\(minuteMark)"
    }

    /// Minutes of usage since counting (re)started that the event marks.
    static func minuteMark(of name: String) -> Int? {
        guard name.hasPrefix(SharedEventNames.screenUsagePrefix) else { return nil }
        let rest = name.dropFirst(SharedEventNames.screenUsagePrefix.count)
        if let marker = rest.range(of: "_m") {
            return Int(rest[marker.upperBound...])
        }
        return Int(rest)
    }

    /// When the current count started: the last restart if it was today,
    /// otherwise midnight (the daily schedule restarts counting then).
    static func countingStart(in defaults: UserDefaults?, now: Date = Date()) -> Date {
        let startOfToday = Calendar.current.startOfDay(for: now)
        let stored = Date(timeIntervalSince1970: defaults?.double(forKey: startKey) ?? 0)
        return stored > startOfToday ? stored : startOfToday
    }
}

extension DeviceActivityName {
    static let daily = Self("daily")
}

struct StoredActivitySelection {
    static func save(_ selection: FamilyActivitySelection, to defaults: UserDefaults?) {
        if let data = try? JSONEncoder().encode(selection) {
            defaults?.set(data, forKey: SharedKeys.activitySelection)
        }
    }
    static func load(from defaults: UserDefaults?) -> FamilyActivitySelection? {
        guard let data = defaults?.data(forKey: SharedKeys.activitySelection) else { return nil }
        return try? JSONDecoder().decode(FamilyActivitySelection.self, from: data)
    }
}
