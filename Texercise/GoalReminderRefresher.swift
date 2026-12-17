import Foundation
import BackgroundTasks
import CoreData
import HealthKit
import UIKit

/// Keeps the 5 PM goal check-in up to date, including while the app is closed.
///
/// iOS can't run an app at an exact time, and a scheduled notification's text
/// is fixed in advance. So the text is rewritten from fresh data whenever iOS
/// lets the app run before 5 PM:
/// - when HealthKit has new steps (about hourly at most) or a new workout
/// - in a background refresh requested for shortly before 5 PM
/// - whenever the app is opened, used or closed
///
/// Everything is read directly from HealthKit, Core Data and UserDefaults,
/// because the SwiftUI stores don't exist when iOS launches the app in the
/// background. This is the only place the reminder's numbers are worked out.
final class GoalReminderRefresher {

    static let shared = GoalReminderRefresher()

    /// Must match BGTaskSchedulerPermittedIdentifiers in Info.plist.
    private static let taskID = "com.samuelring.texercise.goalReminderRefresh"
    private static let appGroup = "group.com.samring.texercise"

    private let healthStore = HKHealthStore()
    private var observers: [HKObserverQuery] = []   // main thread only

    private init() {}

    // MARK: - Setup

    /// Call from didFinishLaunching — iOS requires both the task handler and
    /// the HealthKit observers to be in place before launch finishes.
    func configureAtLaunch() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskID, using: .main) { task in
            self.handle(task)
        }
        if UserDefaults.standard.bool(forKey: "hasRequestedHealthAuthorization") {
            startObserving()
        }
    }

    /// Watches for new steps and workouts. Safe to call repeatedly.
    func startObserving() {
        guard observers.isEmpty, HKHealthStore.isHealthDataAvailable(),
              let stepType = HKQuantityType.quantityType(forIdentifier: .stepCount) else { return }

        let types: [HKSampleType] = [stepType, HKObjectType.workoutType()]
        for type in types {
            let observer = HKObserverQuery(sampleType: type, predicate: nil) { [weak self] _, done, error in
                guard let self else { done(); return }
                if let error {
                    print("❌ Goal reminder observer error: \(error.localizedDescription)")
                    // Usually Health access not granted yet; allow a later retry.
                    DispatchQueue.main.async { self.observers.removeAll() }
                    done()
                    return
                }
                // Only tell HealthKit we're done once the reminder is saved,
                // otherwise iOS can suspend the app halfway through.
                self.refresh(logAs: "health") { done() }
            }
            observers.append(observer)
            healthStore.execute(observer)
            healthStore.enableBackgroundDelivery(for: type, frequency: .immediate) { success, error in
                if !success {
                    print("⚠️ Goal reminder background delivery failed: \(error?.localizedDescription ?? "unknown")")
                }
            }
        }
    }

    // MARK: - Background refresh

    /// Call when the app goes to the background: saves the latest numbers and
    /// asks iOS for a refresh shortly before the reminder.
    @MainActor func appDidEnterBackground() {
        scheduleBackgroundRefresh()

        var taskID = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard taskID != .invalid else { return }
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
        taskID = UIApplication.shared.beginBackgroundTask(withName: "goalReminder", expirationHandler: end)
        refresh { DispatchQueue.main.async { end() } }
    }

    private func scheduleBackgroundRefresh() {
        // 20 minutes of slack: iOS picks the moment, this is only the earliest.
        let target = DateComponents(hour: NotificationScheduler.reminderHour - 1, minute: 40)
        let request = BGAppRefreshTaskRequest(identifier: Self.taskID)
        request.earliestBeginDate = Calendar.current.nextDate(after: Date(), matching: target,
                                                              matchingPolicy: .nextTime)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("⚠️ Couldn't request goal reminder refresh: \(error.localizedDescription)")
        }
    }

    private func handle(_ task: BGTask) {
        scheduleBackgroundRefresh()   // tomorrow's

        var finished = false          // main thread only
        let finish: (Bool) -> Void = { success in
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true
                task.setTaskCompleted(success: success)
            }
        }
        task.expirationHandler = { finish(false) }
        refresh(logAs: "bgtask") { finish(true) }
    }

    // MARK: - Refresh

    /// Reads today's numbers and rewrites the reminder.
    /// - Parameter logAs: adds a line to the debug log, to show in "Copy Debug
    ///   Log" when the background updates actually ran.
    func refresh(logAs source: String? = nil, completion: (() -> Void)? = nil) {
        let group = DispatchGroup()
        var steps: Int?
        var workouts: [WorkoutSummary]?

        group.enter()
        readStepsToday { steps = $0; group.leave() }
        group.enter()
        readWorkoutsToday { workouts = $0; group.leave() }

        group.notify(queue: .global(qos: .utility)) {
            // Health data can't be read while the phone is locked. Keep the
            // reminder we already have rather than writing wrong numbers.
            guard let steps, let workouts else {
                if let source { self.appendDebugLog("GOAL_REFRESH \(source) skipped — Health data unreadable (locked?)") }
                completion?()
                return
            }

            let settings = Self.load(PointSettings.self, key: "pointSettings") ?? .default
            let goals = Self.load(GoalSettings.self, key: "goalSettings") ?? .default
            let screenMinutes = self.screenMinutesToday(settings: settings)
            let (allPoints, exercisePoints) = self.pointsToday(steps: steps, workouts: workouts,
                                                               screenMinutes: screenMinutes, settings: settings)
            if let source {
                self.appendDebugLog("GOAL_REFRESH \(source) steps=\(steps) points=\(allPoints) exercise=\(exercisePoints)")
            }

            NotificationScheduler.updateGoalReminder(
                goals: goals,
                stepsToday: steps,
                pointsToday: allPoints,
                workoutMinutesToday: workouts.reduce(0) { $0 + $1.durationMinutes },
                exercisePointsToday: exercisePoints,
                completion: completion
            )
        }
    }

    // MARK: - Reading today's data

    private var todayPredicate: NSPredicate {
        let start = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? Date()
        return HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
    }

    /// No data, or no Health access, counts as zero. Anything else (above all
    /// a locked phone) means we don't know.
    private static func countsAsZero(_ error: Error) -> Bool {
        guard let code = (error as? HKError)?.code else { return false }
        switch code {
        case .errorNoData, .errorAuthorizationDenied,
             .errorAuthorizationNotDetermined, .errorHealthDataUnavailable:
            return true
        default:
            return false
        }
    }

    private func readStepsToday(_ completion: @escaping (Int?) -> Void) {
        guard let type = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
            completion(0)
            return
        }
        let query = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: todayPredicate,
                                      options: .cumulativeSum) { _, result, error in
            if let error {
                completion(Self.countsAsZero(error) ? 0 : nil)
                return
            }
            completion(Int(result?.sumQuantity()?.doubleValue(for: .count()) ?? 0))
        }
        healthStore.execute(query)
    }

    private func readWorkoutsToday(_ completion: @escaping ([WorkoutSummary]?) -> Void) {
        let query = HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: todayPredicate,
                                  limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, error in
            if let error {
                completion(Self.countsAsZero(error) ? [] : nil)
                return
            }
            completion((samples as? [HKWorkout] ?? []).map { WorkoutSummary(workout: $0) })
        }
        healthStore.execute(query)
    }

    /// Net points and exercise-only points, worked out as on the Today screen.
    private func pointsToday(steps: Int, workouts: [WorkoutSummary], screenMinutes: Int,
                             settings: PointSettings) -> (all: Int, exercise: Int) {
        let context = PersistenceController.shared.container.newBackgroundContext()
        var all = 0
        var exercise = 0
        context.performAndWait {
            let request = NSFetchRequest<ExerciseEntry>(entityName: "ExerciseEntry")
            request.predicate = Self.todayPredicate(for: "timestamp")
            let entries = (try? context.fetch(request)) ?? []
            all = Points.today(steps: steps, workouts: workouts, exercises: entries,
                               screenMinutes: screenMinutes, settings: settings)
            exercise = Points.exercise(entries, settings: settings)
        }
        return (all, exercise)
    }

    /// Minutes saved in the app, or the monitor extension's count when it is
    /// ahead (minutes used since the app was last open). Same rule as
    /// ScreenTimeConsumer, without saving anything.
    private func screenMinutesToday(settings: PointSettings) -> Int {
        let context = PersistenceController.shared.container.newBackgroundContext()
        var saved = 0
        context.performAndWait {
            let request = NSFetchRequest<ScreenTimeEntry>(entityName: "ScreenTimeEntry")
            request.predicate = Self.todayPredicate(for: "date")
            saved = ((try? context.fetch(request)) ?? []).reduce(0) { $0 + Int($1.minutes) }
        }

        let startOfToday = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        let log = UserDefaults(suiteName: Self.appGroup)?
            .array(forKey: SharedKeys.screenTimeEventLog) as? [String] ?? []
        let eventNames = Set(log.compactMap { entry -> String? in
            let parts = entry.split(separator: "|")
            guard let name = parts.first, let stamp = parts.last.flatMap({ Double(String($0)) }),
                  stamp >= startOfToday else { return nil }
            return String(name)
        })
        return max(saved, eventNames.count * max(1, settings.screenTimeMinutesPerPenalty))
    }

    private static func todayPredicate(for key: String) -> NSPredicate {
        let start = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? Date()
        return NSPredicate(format: "%K >= %@ AND %K < %@", key, start as NSDate, key, end as NSDate)
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    // MARK: - Debug log

    private func appendDebugLog(_ message: String) {
        let defaults = UserDefaults(suiteName: Self.appGroup)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        var log = defaults?.string(forKey: SharedKeys.debugLog) ?? ""
        log += "[\(formatter.string(from: Date()))] \(message)\n"
        if log.count > 20_000 {
            log = String(log.suffix(15_000).drop(while: { $0 != "\n" }).dropFirst())
        }
        defaults?.set(log, forKey: SharedKeys.debugLog)
    }
}
