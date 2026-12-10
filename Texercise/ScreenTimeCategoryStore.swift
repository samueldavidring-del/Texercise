import Foundation
import FamilyControls
import ManagedSettings

final class ScreenTimeCategoryStore: ObservableObject {

    static let shared = ScreenTimeCategoryStore()

    @Published var activitySelection: FamilyActivitySelection {
        didSet {
            guard activitySelection != oldValue else { return }
            save()
            // Restarting DeviceActivity makes it count usage from zero again,
            // and today's already-logged minute events then look like
            // repeats and are ignored — so a mid-day restart handed out free
            // minutes until usage caught up with today's total. Once usage
            // is logged today, keep today's tracking running unchanged:
            // locking uses the new selection straight away, and counting
            // picks it up tomorrow (ensureMonitoring sees the new selection
            // and restarts on the first launch of the day).
            if isTrackingEnabled && usageLoggedToday {
                StoredActivitySelection.save(activitySelection, to: UserDefaults(suiteName: appGroup))
                UserDefaults.standard.set(SharedDate.todayString(), forKey: Keys.countingChangeDate)
                appendDebugLog("MAIN_MONITOR selection changed after use today — locking updated now, counting from tomorrow (no restart)")
            } else {
                forceRestartMonitoring()
            }
        }
    }

    @Published var isTrackingEnabled: Bool {
        didSet {
            guard isTrackingEnabled != oldValue else { return }
            UserDefaults.standard.set(isTrackingEnabled, forKey: Keys.trackingEnabled)
            if isTrackingEnabled {
                forceRestartMonitoring()
            } else {
                ScreenTimeMonitor.shared.stopMonitoring()
            }
        }
    }

    /// A selection change that removes apps, made after tracked apps were
    /// used today. It's applied on the next day instead of now, so
    /// deselecting an app can't be used to unlock it mid-day.
    @Published private(set) var pendingSelection: FamilyActivitySelection?

    /// True when the user turned tracking off after using tracked apps
    /// today. Tracking stays on until tomorrow.
    @Published private(set) var trackingOffPending: Bool = false

    private enum Keys {
        static let activitySelection     = "screenTimeActivitySelection"
        static let trackingEnabled       = "screenTimeTrackingEnabled"
        static let hasSetTrackingDefault = "hasSetTrackingDefault"
        static let pendingSelection      = "screenTimePendingSelection"
        static let trackingOffPending    = "screenTimeTrackingOffPending"
        /// Day the pending changes were requested (yyyy-MM-dd).
        static let pendingDate           = "screenTimePendingDate"
        /// Day a selection change was saved without restarting counting.
        static let countingChangeDate    = "screenTimeCountingChangeDate"
    }

    private let appGroup = "group.com.samring.texercise"

    private init() {
        let hasSetDefault = UserDefaults.standard.bool(forKey: Keys.hasSetTrackingDefault)
        if hasSetDefault {
            self.isTrackingEnabled = UserDefaults.standard.bool(forKey: Keys.trackingEnabled)
        } else {
            self.isTrackingEnabled = true
            UserDefaults.standard.set(true, forKey: Keys.trackingEnabled)
            UserDefaults.standard.set(true, forKey: Keys.hasSetTrackingDefault)
        }

        if let data = UserDefaults.standard.data(forKey: Keys.activitySelection),
           let decoded = try? JSONDecoder().decode(FamilyActivitySelection.self, from: data) {
            self.activitySelection = decoded
        } else {
            self.activitySelection = FamilyActivitySelection()
        }

        if let data = UserDefaults.standard.data(forKey: Keys.pendingSelection),
           let decoded = try? JSONDecoder().decode(FamilyActivitySelection.self, from: data) {
            self.pendingSelection = decoded
        }
        self.trackingOffPending = UserDefaults.standard.bool(forKey: Keys.trackingOffPending)
        // Waiting changes are applied from startMonitoringIfNeeded() (every
        // foreground), not here — applying them restarts monitoring, which
        // shouldn't happen while the shared instance is still being created.

        // On launch: only starts monitoring if not already started today with
        // this selection. Skipping prevents the re-fire burst that resets
        // DeviceActivity's cumulative threshold counters.
        if isTrackingEnabled && hasSelection {
            ensureMonitoring()
        }
    }

    private func save() {
        if let encoded = try? JSONEncoder().encode(activitySelection) {
            UserDefaults.standard.set(encoded, forKey: Keys.activitySelection)
        }
    }

    private func ensureMonitoring() {
        guard isTrackingEnabled && hasSelection else { return }
        ScreenTimeMonitor.shared.ensureMonitoring(
            selection: activitySelection,
            minutesPerPenalty: loadMinutesPerPenalty()
        )
    }

    private func forceRestartMonitoring() {
        guard isTrackingEnabled && hasSelection else { return }
        ScreenTimeMonitor.shared.forceRestartMonitoring(
            selection: activitySelection,
            minutesPerPenalty: loadMinutesPerPenalty()
        )
    }

    func startMonitoringIfNeeded() {
        applyPendingChangesIfDue()
        guard isTrackingEnabled && hasSelection else { return }
        ScreenTimeMonitor.shared.ensureMonitoring(
            selection: activitySelection,
            minutesPerPenalty: loadMinutesPerPenalty()
        )
    }

    private func loadMinutesPerPenalty() -> Int {
        guard let data = UserDefaults.standard.data(forKey: "pointSettings"),
              let settings = try? JSONDecoder().decode(PointSettings.self, from: data) else {
            return 1
        }
        return max(1, settings.screenTimeMinutesPerPenalty)
    }

    // MARK: - Changes that would loosen tracking mid-day

    /// True once DeviceActivity has recorded tracked app use today.
    var usageLoggedToday: Bool {
        let log = (UserDefaults(suiteName: appGroup)?.array(forKey: SharedKeys.screenTimeEventLog) as? [String]) ?? []
        return !log.isEmpty
    }

    /// The selection to show in the picker: the waiting change if there is
    /// one, otherwise what's being tracked now.
    var selectionForPicker: FamilyActivitySelection {
        pendingSelection ?? activitySelection
    }

    /// Use this instead of setting `activitySelection` directly from the UI.
    /// Adding apps always applies at once. A change that removes anything
    /// applies at once only if tracked apps haven't been used yet today;
    /// otherwise the whole change waits until tomorrow.
    func requestSelection(_ newSelection: FamilyActivitySelection) {
        let current = activitySelection
        let onlyAdds = newSelection.applicationTokens.isSuperset(of: current.applicationTokens)
            && newSelection.categoryTokens.isSuperset(of: current.categoryTokens)
            && newSelection.webDomainTokens.isSuperset(of: current.webDomainTokens)

        if onlyAdds || !usageLoggedToday {
            clearPendingSelection()
            activitySelection = newSelection
            return
        }

        pendingSelection = newSelection
        if let encoded = try? JSONEncoder().encode(newSelection) {
            UserDefaults.standard.set(encoded, forKey: Keys.pendingSelection)
        }
        UserDefaults.standard.set(SharedDate.todayString(), forKey: Keys.pendingDate)
        print("⏳ Selection change removes apps after use today — applying tomorrow")
    }

    /// Use this instead of setting `isTrackingEnabled` directly from the UI.
    /// Turning tracking off after using tracked apps today waits until tomorrow.
    func requestTrackingEnabled(_ enabled: Bool) {
        if enabled {
            setTrackingOffPending(false)
            isTrackingEnabled = true
            return
        }
        if usageLoggedToday {
            setTrackingOffPending(true)
            UserDefaults.standard.set(SharedDate.todayString(), forKey: Keys.pendingDate)
            print("⏳ Tracking turned off after use today — applying tomorrow")
        } else {
            setTrackingOffPending(false)
            isTrackingEnabled = false
        }
    }

    /// Applies waiting changes once the day they were requested has passed.
    func applyPendingChangesIfDue() {
        guard pendingSelection != nil || trackingOffPending else { return }
        let requestedOn = UserDefaults.standard.string(forKey: Keys.pendingDate) ?? ""
        guard requestedOn != SharedDate.todayString() else { return }

        if let pending = pendingSelection {
            clearPendingSelection()
            activitySelection = pending
            print("🌅 Applied yesterday's tracked-app change")
        }
        if trackingOffPending {
            setTrackingOffPending(false)
            isTrackingEnabled = false
            print("🌅 Applied yesterday's request to turn tracking off")
        }
    }

    /// True when apps were added today after use, so their minutes start
    /// counting tomorrow (they're already locked along with the rest).
    var addedAppsCountFromTomorrow: Bool {
        UserDefaults.standard.string(forKey: Keys.countingChangeDate) == SharedDate.todayString()
    }

    private func appendDebugLog(_ message: String) {
        let defaults = UserDefaults(suiteName: appGroup)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        var log = defaults?.string(forKey: SharedKeys.debugLog) ?? ""
        log += "[\(formatter.string(from: Date()))] \(message)\n"
        if log.count > 20_000 {
            let trimmed = String(log.suffix(15_000))
            log = String(trimmed.drop(while: { $0 != "\n" }).dropFirst())
        }
        defaults?.set(log, forKey: SharedKeys.debugLog)
    }

    private func clearPendingSelection() {
        pendingSelection = nil
        UserDefaults.standard.removeObject(forKey: Keys.pendingSelection)
    }

    private func setTrackingOffPending(_ value: Bool) {
        trackingOffPending = value
        UserDefaults.standard.set(value, forKey: Keys.trackingOffPending)
    }

    var hasSelection: Bool {
        !activitySelection.applications.isEmpty
            || !activitySelection.categories.isEmpty
            || !activitySelection.webDomains.isEmpty
    }

    var selectionSummary: String {
        let appCount = activitySelection.applications.count
        let catCount = activitySelection.categories.count
        let siteCount = activitySelection.webDomains.count
        if appCount == 0 && catCount == 0 && siteCount == 0 { return "Nothing selected" }
        var parts: [String] = []
        if appCount > 0 { parts.append("\(appCount) app\(appCount == 1 ? "" : "s")") }
        if catCount > 0 { parts.append("\(catCount) categor\(catCount == 1 ? "y" : "ies")") }
        if siteCount > 0 { parts.append("\(siteCount) website\(siteCount == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }
}
