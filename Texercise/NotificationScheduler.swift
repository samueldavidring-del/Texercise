import UserNotifications
import Foundation

struct NotificationScheduler {
    
    static let goalReminderID      = "daily_goal_reminder"
    static let blockingWarningID   = "blocking_warning"
    static let screenTimeWarningID = "screen_time_warning"
    static let reminderHour        = 17  // 5 PM
    static let reminderMinute      = 0
    static let goalThreshold       = 0.8 // 80%
    
    // MARK: - Goal Reminder
    
    /// How many days ahead a general reminder is set up, in case neither the
    /// app nor a background refresh runs on those days.
    private static let fallbackDays = 7
    private static func fallbackID(_ day: Int) -> String { "\(goalReminderID)_fallback_\(day)" }
    
    /// Rewrites the 5 PM reminder from today's progress. Called through
    /// GoalReminderRefresher, which reads the current numbers.
    ///
    /// Today's numbers are only ever used today. The following days get a
    /// general message, replaced by that day's numbers once they're known.
    static func updateGoalReminder(
        goals: GoalSettings,
        stepsToday: Int,
        pointsToday: Int,
        workoutMinutesToday: Int,
        exercisePointsToday: Int,
        completion: (() -> Void)? = nil
    ) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(
            withIdentifiers: [goalReminderID] + (1...fallbackDays).map(fallbackID))
        
        // If no goals are enabled, don't notify
        guard goals.anyGoalEnabled else {
            print("ℹ️ No goals enabled — skipping notification")
            completion?()
            return
        }
        
        let group = DispatchGroup()
        for day in 1...fallbackDays {
            scheduleGoalReminder(id: fallbackID(day), daysFromNow: day,
                                 body: "Open Texercise to see how you're doing on your goals today!",
                                 group: group)
        }
        
        // The 80% threshold only decides WHETHER to notify. Once we're notifying,
        // the message lists every enabled goal that isn't fully complete.
        var allMet = true
        var unmetGoals: [String] = []
        
        func check(enabled: Bool, current: Int, goal: Int, unit: String) {
            guard enabled, current < goal else { return }
            if Double(current) / Double(goal) < goalThreshold {
                allMet = false
            }
            unmetGoals.append("\((goal - current).formatted()) \(unit)")
        }
        
        check(enabled: goals.stepsGoalEnabled,
              current: stepsToday, goal: goals.dailyStepsGoal, unit: "steps")
        check(enabled: goals.pointsGoalEnabled,
              current: pointsToday, goal: goals.dailyPointsGoal, unit: "points")
        check(enabled: goals.workoutGoalEnabled,
              current: workoutMinutesToday, goal: goals.dailyWorkoutMinutesGoal, unit: "workout min")
        check(enabled: goals.exerciseGoalEnabled,
              current: exercisePointsToday, goal: goals.dailyExerciseRepsGoal, unit: "exercise points")
        
        if allMet {
            print("✅ All goals at least 80% met — no reminder today")
        } else {
            let body: String
            if unmetGoals.count == 1 {
                body = "You still need \(unmetGoals[0]) to hit your goal today. Time to move!"
            } else {
                let list = unmetGoals.dropLast().joined(separator: ", ") + " and " + unmetGoals.last!
                body = "You still need \(list) to hit your goals today. Let's go!"
            }
            scheduleGoalReminder(id: goalReminderID, daysFromNow: 0, body: body, group: group)
        }
        
        group.notify(queue: .main) { completion?() }
    }
    
    /// Schedules one reminder at 5 PM on a single day. Does nothing if that
    /// time has already passed.
    private static func scheduleGoalReminder(id: String, daysFromNow: Int, body: String, group: DispatchGroup) {
        let calendar = Calendar.current
        let now = Date()
        guard let day = calendar.date(byAdding: .day, value: daysFromNow, to: now),
              let fireDate = calendar.date(bySettingHour: reminderHour, minute: reminderMinute,
                                           second: 0, of: day),
              fireDate > now else { return }
        
        let content = UNMutableNotificationContent()
        content.title = "Goal Check-in 💪"
        content.body = body
        content.sound = .default
        
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        
        group.enter()
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("❌ Failed to schedule goal reminder: \(error.localizedDescription)")
            } else if daysFromNow == 0 {
                print("✅ Goal reminder for 5:00 PM today: \(body)")
            }
            group.leave()
        }
    }
    
    // MARK: - Screen Time Warning (5 minutes left before blocking)
    
    /// Schedule a screen time warning notification.
    /// - Parameters:
    ///   - minutesLeft: Points remaining to show in the message.
    ///   - fireAfterMinutes: Delay before firing. Pass 0 or omit to fire immediately.
    static func scheduleScreenTimeWarning(minutesLeft: Int, fireAfterMinutes: Int = 0) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [screenTimeWarningID])
        
        let content = UNMutableNotificationContent()
        content.title = "⏳ Screen Time Almost Up"
        content.body = "You have about \(minutesLeft) minute\(minutesLeft == 1 ? "" : "s") of screen time left before your apps are blocked. Time to earn some points!"
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        
        let interval = max(1, fireAfterMinutes * 60)
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(interval), repeats: false)
        let request = UNNotificationRequest(identifier: screenTimeWarningID, content: content, trigger: trigger)
        
        center.add(request) { error in
            if let error = error {
                print("❌ Failed to schedule screen time warning: \(error.localizedDescription)")
            } else {
                if fireAfterMinutes > 0 {
                    print("⏳ Screen time warning scheduled to fire in \(fireAfterMinutes) min (\(minutesLeft) min left message)")
                } else {
                    print("⏳ Screen time warning fired immediately — \(minutesLeft) min left")
                }
            }
        }
    }
    
    static func cancelScreenTimeWarning() {
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [screenTimeWarningID])
    }
    
    // MARK: - Blocking Warning (points-based, fired from main app)
    
    static func scheduleBlockingWarning(netPoints: Int, screenTimeMinutesPerPenalty: Int) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [blockingWarningID])
        
        guard netPoints > 0 && netPoints <= 5 else { return }
        
        let minutesLeft = netPoints * screenTimeMinutesPerPenalty
        
        let content = UNMutableNotificationContent()
        content.title = "⚠️ Apps About to Be Restricted"
        content.body = "You have about \(minutesLeft) minute\(minutesLeft == 1 ? "" : "s") of screen time left before your selected apps are blocked. Get moving!"
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let request = UNNotificationRequest(identifier: blockingWarningID, content: content, trigger: trigger)
        
        center.add(request) { error in
            if let error = error {
                print("❌ Failed to schedule blocking warning: \(error.localizedDescription)")
            } else {
                print("⚠️ Blocking warning sent - \(minutesLeft) minutes left")
            }
        }
    }
    
    static func cancelBlockingWarning() {
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [blockingWarningID])
    }
}
