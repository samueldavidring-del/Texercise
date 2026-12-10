import Foundation
import DeviceActivity
import FamilyControls

final class ScreenTimeMonitor {

    static let shared = ScreenTimeMonitor()
    private let center = DeviceActivityCenter()
    private let appGroup = "group.com.samring.texercise"

    /// How far to keep counting when no daily limit is configured.
    /// Replaces the old fixed 200, which caused tracking to stop dead after
    /// 200 minutes of usage because no further threshold events existed.
    static let defaultTrackedMinutes = 480

    /// Safety ceiling on the number of threshold events registered in one
    /// call. There is no documented upper bound in DeviceActivity and large
    /// sets are slow to install, so this stays deliberately conservative.
    static let maxEventCount = 500

    // Session guard stored in STANDARD UserDefaults (main app only).
    // The app group UserDefaults is shared with the extension and can be
    // affected by extension writes — using standard avoids any cross-process
    // interference with the session guard.
    private let sessionDefaults = UserDefaults.standard
    private let sessionDateKey = "monitoringSessionDate"
    private let sessionHashKey = "monitoringSessionHash"
    private let lastMissingRestartKey = "screenTimeLastMissingScheduleRestart"

    private var defaults: UserDefaults? {
        UserDefaults(suiteName: appGroup)
    }

    private var schedule: DeviceActivitySchedule {
        DeviceActivitySchedule(
            intervalStart: DateComponents(hour: 0, minute: 0),
            intervalEnd: DateComponents(hour: 23, minute: 59),
            repeats: true,
            warningTime: DateComponents(minute: 1)
        )
    }

    private init() {}

    /// Call on every app launch. Skips startMonitoring if already started today
    /// with the same selection — preserving DeviceActivity's cumulative counters.
    ///
    /// - Parameter maxDailyMinutes: hard ceiling in minutes, 0 for none.
    ///   Pass nil to reuse whatever is already stored in the App Group.
    func ensureMonitoring(selection: FamilyActivitySelection,
                          minutesPerPenalty: Int,
                          maxDailyMinutes: Int? = nil) {

        let limit = resolvedLimit(maxDailyMinutes)

        StoredActivitySelection.save(selection, to: defaults)
        defaults?.set(max(1, minutesPerPenalty), forKey: SharedKeys.minutesPerPenalty)
        defaults?.set(limit, forKey: SharedKeys.maxDailyScreenTimeMinutes)

        // A lockout from a previous day must not survive into today.
        if HardBlock.clearIfStale(in: defaults) {
            print("🌅 Cleared stale daily-limit lockout from a previous day")
        }

        let todayString = SharedDate.todayString()

        let lastStartDate = sessionDefaults.string(forKey: sessionDateKey) ?? ""
        let lastHash = sessionDefaults.integer(forKey: sessionHashKey)
        let currentHash = selectionHash(selection,
                                        minutesPerPenalty: minutesPerPenalty,
                                        maxDailyMinutes: limit)

        // iOS deletes every DeviceActivity schedule when Screen Time access is
        // revoked (including toggling it off and on in Settings), so check
        // whether the schedule is actually registered.
        let isRegistered = center.activities.contains(.daily)
        let sameSettings = lastHash == currentHash

        // The schedule repeats every day (00:00–23:59) and the extension
        // resets the day's counters in intervalDidStart at midnight. So a new
        // day is NOT a reason to restart. Restarting a running schedule resets
        // DeviceActivity's counters, and the debug log showed tracking going
        // silent all day after one of these routine morning restarts.
        if isRegistered && sameSettings {
            if lastStartDate != todayString {
                sessionDefaults.set(todayString, forKey: sessionDateKey)
                appendDebugLog("MAIN_MONITOR new day — schedule already running, no restart")
                print("✅ New day — repeating schedule already running, leaving it alone")
            } else {
                print("✅ DeviceActivity monitoring already running — skipping to preserve counters")
            }
            return
        }

        // A missing schedule is the one case that needs a restart without a
        // settings change. The schedule list can read empty while this process
        // isn't yet recognised as authorized, so only trust it when access is
        // confirmed, and never restart for this more than once per 30 minutes.
        if !isRegistered {
            let status = AuthorizationCenter.shared.authorizationStatus
            guard FamilyControlsManager.isApproved(status) else {
                appendDebugLog("MAIN_MONITOR missing-schedule check skipped — status=\(status)")
                return
            }
            let lastRestart = sessionDefaults.double(forKey: lastMissingRestartKey)
            guard Date().timeIntervalSince1970 - lastRestart > 30 * 60 else {
                appendDebugLog("MAIN_MONITOR missing-schedule restart throttled")
                return
            }
            sessionDefaults.set(Date().timeIntervalSince1970, forKey: lastMissingRestartKey)
        }

        // Settings changes made after usage was logged today are meant to wait
        // until tomorrow (the Settings screen says so). Honour that here too —
        // otherwise the next foreground would restart mid-day anyway.
        if isRegistered && !sameSettings && lastStartDate == todayString {
            let log = (defaults?.array(forKey: SharedKeys.screenTimeEventLog) as? [String]) ?? []
            if !log.isEmpty {
                print("⏳ Settings changed but usage already logged today — applying tomorrow")
                return
            }
        }

        let reason = isRegistered ? "settings changed" : "schedule missing"
        appendDebugLog("MAIN_MONITOR start reason=\(reason)")
        print("⚡️ Starting DeviceActivity monitoring (\(reason)) hash=\(currentHash) storedHash=\(lastHash) date=\(lastStartDate)")
        startMonitoringInternal(selection: selection,
                                minutesPerPenalty: minutesPerPenalty,
                                maxDailyMinutes: limit,
                                todayString: todayString,
                                hash: currentHash)
    }

    /// Force full stop+restart. Call when the user explicitly changes the app
    /// selection, the penalty rate, or the daily limit.
    func forceRestartMonitoring(selection: FamilyActivitySelection,
                                minutesPerPenalty: Int,
                                maxDailyMinutes: Int? = nil) {

        let limit = resolvedLimit(maxDailyMinutes)

        StoredActivitySelection.save(selection, to: defaults)
        defaults?.set(max(1, minutesPerPenalty), forKey: SharedKeys.minutesPerPenalty)
        defaults?.set(limit, forKey: SharedKeys.maxDailyScreenTimeMinutes)

        let todayString = SharedDate.todayString()
        let hash = selectionHash(selection,
                                 minutesPerPenalty: minutesPerPenalty,
                                 maxDailyMinutes: limit)

        print("⚡️ Force-restarting DeviceActivity monitoring (user changed settings)")
        startMonitoringInternal(selection: selection,
                                minutesPerPenalty: minutesPerPenalty,
                                maxDailyMinutes: limit,
                                todayString: todayString,
                                hash: hash)
    }

    func stopMonitoring() {
        center.stopMonitoring([.daily])
        sessionDefaults.removeObject(forKey: sessionDateKey)
        sessionDefaults.removeObject(forKey: sessionHashKey)
        print("🛑 DeviceActivity monitoring stopped")
    }

    func syncNetPoints(_ points: Int) {
        defaults?.set(points, forKey: SharedKeys.netPoints)
        defaults?.synchronize()
        print("🔵 Synced net points to App Group: \(points)")
    }

    func syncEarnedPoints(_ points: Int) {
        defaults?.set(points, forKey: SharedKeys.earnedPoints)
        defaults?.synchronize()
        print("🔵 Synced earned points to App Group: \(points)")
    }

    /// Writes the limit through without touching monitoring. Use when you only
    /// need the extension to see a new value; use forceRestartMonitoring when
    /// the registered threshold events themselves need to change.
    func syncMaxDailyLimit(_ minutes: Int) {
        defaults?.set(max(0, minutes), forKey: SharedKeys.maxDailyScreenTimeMinutes)
        defaults?.synchronize()
        print("🔵 Synced max daily screen time limit: \(max(0, minutes)) min")
    }

    var maxDailyLimitMinutes: Int {
        HardBlock.limit(in: defaults)
    }

    func isBlocking() -> Bool {
        defaults?.bool(forKey: SharedKeys.isBlocking) ?? false
    }

    /// True if today's hard daily limit has been reached.
    func isHardBlockedToday() -> Bool {
        HardBlock.isActive(in: defaults)
    }

    // MARK: - Internals

    private func resolvedLimit(_ explicit: Int?) -> Int {
        if let explicit { return max(0, explicit) }
        return HardBlock.limit(in: defaults)
    }

    private func startMonitoringInternal(selection: FamilyActivitySelection,
                                         minutesPerPenalty: Int,
                                         maxDailyMinutes: Int,
                                         todayString: String,
                                         hash: Int) {

        // Minutes already logged today. The restarted count begins at zero,
        // so this session's events are named after it (see MonitorSession).
        let step = max(1, minutesPerPenalty)
        let startOfToday = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        let todaysLog = ((defaults?.array(forKey: SharedKeys.screenTimeEventLog) as? [String]) ?? []).filter { entry in
            guard let tsStr = entry.split(separator: "|").last, let ts = Double(tsStr) else { return false }
            return ts >= startOfToday
        }
        let base = todaysLog.count * step

        let events = buildEvents(selection: selection,
                                 minutesPerPenalty: minutesPerPenalty,
                                 maxDailyMinutes: maxDailyMinutes,
                                 base: base)
        do {
            center.stopMonitoring([.daily])
            try center.startMonitoring(.daily, during: schedule, events: events)
            defaults?.set(base, forKey: MonitorSession.baseKey)
            defaults?.set(Date().timeIntervalSince1970, forKey: MonitorSession.startKey)
            sessionDefaults.set(todayString, forKey: sessionDateKey)
            sessionDefaults.set(hash, forKey: sessionHashKey)

            appendDebugLog("MAIN_MONITOR started apps=\(selection.applicationTokens.count) cats=\(selection.categoryTokens.count) sites=\(selection.webDomainTokens.count) events=\(events.count) base=\(base)min")
            let limitDescription = maxDailyMinutes > 0 ? "\(maxDailyMinutes) min" : "none"
            print("✅ DeviceActivity monitoring started — \(events.count) events, every \(minutesPerPenalty) min, daily limit: \(limitDescription)")
        } catch {
            appendDebugLog("MAIN_MONITOR start FAILED: \(error.localizedDescription)")
            print("❌ Failed to start monitoring: \(error)")
        }
    }

    private func buildEvents(selection: FamilyActivitySelection,
                             minutesPerPenalty: Int,
                             maxDailyMinutes: Int,
                             base: Int) -> [DeviceActivityEvent.Name: DeviceActivityEvent] {

        var events: [DeviceActivityEvent.Name: DeviceActivityEvent] = [:]
        let step = max(1, minutesPerPenalty)

        // Register per-minute counting events all the way to the ceiling.
        // When a limit is set, running out of events and hitting the lockout
        // now coincide, so counting can no longer stop early while usage
        // continues unrecorded.
        let trackedMinutes = maxDailyMinutes > 0 ? maxDailyMinutes : ScreenTimeMonitor.defaultTrackedMinutes
        let eventCount = min(ScreenTimeMonitor.maxEventCount,
                             max(1, Int(ceil(Double(trackedMinutes) / Double(step)))))

        for i in 1...eventCount {
            let minuteMark = i * step
            let name = DeviceActivityEvent.Name(MonitorSession.eventName(base: base, minuteMark: minuteMark))
            events[name] = DeviceActivityEvent(
                applications: selection.applicationTokens,
                categories: selection.categoryTokens,
                webDomains: selection.webDomainTokens,
                threshold: DateComponents(minute: minuteMark)
            )
        }

        // A dedicated lockout event. Kept separate from the screenUsage_ series
        // on purpose: the counting path depends on sequential ordering and is
        // vulnerable to re-fire bursts, whereas this one only has to fire once
        // to be correct.
        // Only for a session that starts from zero: its threshold counts from
        // the restart, so after a mid-day restart it would fire late. The
        // extension also checks the limit against today's logged minutes,
        // which covers every session.
        if maxDailyMinutes > 0 && base == 0 {
            let name = DeviceActivityEvent.Name(SharedEventNames.dailyLimitReached)
            events[name] = DeviceActivityEvent(
                applications: selection.applicationTokens,
                categories: selection.categoryTokens,
                webDomains: selection.webDomainTokens,
                threshold: DateComponents(minute: maxDailyMinutes)
            )
        }

        return events
    }

    /// Deterministic hash — must not use Swift.Hasher (randomized per launch).
    /// Includes the daily limit so changing it restarts monitoring and
    /// re-registers the threshold events.
    private func selectionHash(_ selection: FamilyActivitySelection,
                               minutesPerPenalty: Int,
                               maxDailyMinutes: Int) -> Int {
        let appCount = selection.applicationTokens.count
        let catCount = selection.categoryTokens.count
        let webCount = selection.webDomainTokens.count
        var hash = appCount * 31 + catCount
        hash = hash * 31 + webCount
        hash = hash * 31 + minutesPerPenalty
        hash = hash * 31 + maxDailyMinutes
        return hash
    }

    // MARK: - Debug Log

    private func appendDebugLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        var log = defaults?.string(forKey: SharedKeys.debugLog) ?? ""
        log += line
        if log.count > 20_000 {
            let trimmed = String(log.suffix(15_000))
            log = String(trimmed.drop(while: { $0 != "\n" }).dropFirst())
        }
        defaults?.set(log, forKey: SharedKeys.debugLog)
    }
}
