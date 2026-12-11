import SwiftUI
import UserNotifications
import FamilyControls

struct MainTabView: View {
    @StateObject private var healthStore = HealthStore()
    @StateObject private var exerciseStore = ExerciseStore()
    @StateObject private var screenTimeStore = ScreenTimeStore()
    @StateObject private var pointSettings = PointSettingsStore()
    @StateObject private var goalSettings = GoalSettingsStore()
    @StateObject private var achievementStore = AchievementStore()
    @StateObject private var blockingManager = AppBlockingManager.shared
    @StateObject private var blockingEventStore = BlockingEventStore()
    @ObservedObject private var quickActionManager = QuickActionManager.shared

    @State private var showingSettings = false
    @State private var showingOnboarding = false
    @State private var selectedTab = 0
    @State private var screenTimePollTimer: Timer? = nil

    private let screenTimePollInterval: TimeInterval = 60
    private let hasOnboardedKey = "hasCompletedOnboarding"

    // MARK: - Feature Flags
    // Set back to `true` to restore the Achievements tab.
    // AchievementsView, AchievementStore and all achievement logic remain intact.
    private static let showAchievementsTab = false

    private var netPoints: Int {
        let workouts = healthStore.workouts(on: Date())
        let exercises = exerciseStore.exercises(for: Date())
        let screenMinutes = screenTimeStore.totalMinutes(on: Date())
        return Points.today(
            steps: healthStore.stepsToday,
            workouts: workouts,
            exercises: exercises,
            screenMinutes: screenMinutes,
            settings: pointSettings.settings
        )
    }

    private var earnedPoints: Int {
        let workouts = healthStore.workouts(on: Date())
        let exercises = exerciseStore.exercises(for: Date())
        return Points.today(
            steps: healthStore.stepsToday,
            workouts: workouts,
            exercises: exercises,
            screenMinutes: 0,
            settings: pointSettings.settings
        )
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            TodayView(showingSettings: $showingSettings)
                .tabItem { Label("Today", systemImage: "star.fill") }
                .tag(0)

            EarnView(selectedTab: $selectedTab)
                .tabItem { Label("Earn", systemImage: "plus.circle.fill") }
                .tag(1)

            HistoryView(showingSettings: $showingSettings)
                .tabItem { Label("History", systemImage: "chart.bar.fill") }
                .tag(2)

            if Self.showAchievementsTab {
                AchievementsView()
                    .tabItem { Label("Achievements", systemImage: "trophy.fill") }
                    .tag(3)
            }
        }
        .environmentObject(healthStore)
        .environmentObject(exerciseStore)
        .environmentObject(screenTimeStore)
        .environmentObject(pointSettings)
        .environmentObject(goalSettings)
        .environmentObject(achievementStore)
        .environmentObject(blockingEventStore)
        .sheet(isPresented: $showingSettings) {
            SettingsView()
                .environmentObject(pointSettings)
                .environmentObject(goalSettings)
        }
        .sheet(isPresented: $showingOnboarding) {
            OnboardingView()
                .environmentObject(healthStore)
                .interactiveDismissDisabled(true)
        }
        // The blocking banner now lives inline at the top of TodayView, where
        // it scrolls with the content instead of covering the Settings button.
        .onAppear {
            print("🚀 MainTabView appeared - fetching data")
            NotificationScheduler.cancelScreenTimeWarning()
            exerciseStore.fetchEntries()
            screenTimeStore.fetchEntries()

            if !UserDefaults.standard.bool(forKey: hasOnboardedKey) {
                showingOnboarding = true
            }

            // Wire the store into the singleton consumer once it's available.
            ScreenTimeConsumer.shared.screenTimeStore = screenTimeStore

            // Apply tracked-app changes that were waiting for a new day.
            ScreenTimeCategoryStore.shared.applyPendingChangesIfDue()

            ScreenTimeConsumer.shared.consume()
            expectFreshActivityData()
            AppBlockingManager.shared.update(
                netPoints: netPoints,
                earnedPoints: earnedPoints,
                screenTimeMinutesPerPenalty: pointSettings.settings.screenTimeMinutesPerPenalty
            )
            evaluateCoachNotifications()
            startScreenTimePollTimer()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            print("🔵 App entering foreground - checking pending screen time")
            stopScreenTimePollTimer()
            NotificationScheduler.cancelScreenTimeWarning()
            // Re-checks Screen Time access and restarts monitoring only if iOS
            // dropped the schedule (e.g. access was toggled in Settings).
            FamilyControlsManager.shared.checkAuthorization()
            ScreenTimeCategoryStore.shared.startMonitoringIfNeeded()
            ScreenTimeConsumer.shared.consume()
            blockingEventStore.refresh()
            AppBlockingManager.shared.syncFromExtension()
            expectFreshActivityData()
            AppBlockingManager.shared.update(
                netPoints: netPoints,
                earnedPoints: earnedPoints,
                screenTimeMinutesPerPenalty: pointSettings.settings.screenTimeMinutesPerPenalty
            )
            updateGoalNotification()
            evaluateCoachNotifications()
            startScreenTimePollTimer()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            stopScreenTimePollTimer()
        }
        .onReceive(healthStore.$stepsLoadedAt.compactMap { $0 }) { _ in
            // Today's steps have been re-read, so points are trustworthy again.
            AppBlockingManager.shared.markActivityDataFresh()
            AppBlockingManager.shared.update(netPoints: netPoints, earnedPoints: earnedPoints, screenTimeMinutesPerPenalty: pointSettings.settings.screenTimeMinutesPerPenalty)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openCoachInsights)) { _ in
            selectedTab = 0
        }
        .onReceive(NotificationCenter.default.publisher(for: .quickActionTriggered)) { _ in
            print("🚀 MainTabView: switching to Earn tab")
            selectedTab = 1
        }
        .onChange(of: healthStore.stepsToday) {
            AppBlockingManager.shared.update(netPoints: netPoints, earnedPoints: earnedPoints, screenTimeMinutesPerPenalty: pointSettings.settings.screenTimeMinutesPerPenalty)
        }
        .onChange(of: healthStore.recentWorkouts.count) {
            AppBlockingManager.shared.update(netPoints: netPoints, earnedPoints: earnedPoints, screenTimeMinutesPerPenalty: pointSettings.settings.screenTimeMinutesPerPenalty)
        }
        .onChange(of: exerciseStore.exercises(for: Date()).count) {
            AppBlockingManager.shared.update(netPoints: netPoints, earnedPoints: earnedPoints, screenTimeMinutesPerPenalty: pointSettings.settings.screenTimeMinutesPerPenalty)
        }
        .onChange(of: screenTimeStore.totalMinutes(on: Date())) {
            AppBlockingManager.shared.update(netPoints: netPoints, earnedPoints: earnedPoints, screenTimeMinutesPerPenalty: pointSettings.settings.screenTimeMinutesPerPenalty)
        }
    }

    // MARK: - Poll Timer

    private func startScreenTimePollTimer() {
        stopScreenTimePollTimer()
        let timer = Timer.scheduledTimer(withTimeInterval: screenTimePollInterval, repeats: true) { _ in
            ScreenTimeConsumer.shared.consume()
            if screenTimeStore.totalMinutes(on: Date()) > 0 {
                AppBlockingManager.shared.update(
                    netPoints: netPoints,
                    earnedPoints: earnedPoints,
                    screenTimeMinutesPerPenalty: pointSettings.settings.screenTimeMinutesPerPenalty
                )
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        screenTimePollTimer = timer
        print("⏱ Screen time poll timer started (every \(Int(screenTimePollInterval))s)")
    }

    private func stopScreenTimePollTimer() {
        screenTimePollTimer?.invalidate()
        screenTimePollTimer = nil
    }

    // MARK: - Goal Notification

    /// Points are computed from today's steps, which can be hours out of date
    /// when the app opens. Until HealthKit has re-read them (or 8 seconds have
    /// passed, e.g. if Health access is off), the app won't lock anything on
    /// its own — that was the lock-then-unlock flicker in the debug log.
    /// Blocks set by the extension are unaffected.
    private func expectFreshActivityData() {
        AppBlockingManager.shared.activityDataMayBeStale()
        healthStore.loadToday()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            guard !AppBlockingManager.shared.hasFreshActivityData else { return }
            AppBlockingManager.shared.markActivityDataFresh()
            AppBlockingManager.shared.update(netPoints: netPoints, earnedPoints: earnedPoints, screenTimeMinutesPerPenalty: pointSettings.settings.screenTimeMinutesPerPenalty)
        }
    }

    /// Checks the last couple of weeks and, at most weekly, schedules a
    /// note about how tracked screen time is trending, plus an occasional
    /// suggestion to raise the difficulty after a run of easy days.
    private func evaluateCoachNotifications() {
        CoachNotifications.evaluate(
            screenMinutesOn: { screenTimeStore.totalMinutes(on: $0) },
            earliestScreenTimeDate: screenTimeStore.entries.compactMap(\.date).min(),
            settings: pointSettings.settings
        )
    }

    private func updateGoalNotification() {
        let workoutMinutes = healthStore.workouts(on: Date()).reduce(0) { $0 + $1.durationMinutes }
        let exerciseReps = exerciseStore.exercises(for: Date()).reduce(0) { $0 + Int($1.count) }
        NotificationScheduler.updateGoalReminder(
            goals: goalSettings.goals,
            stepsToday: healthStore.stepsToday,
            pointsToday: netPoints,
            workoutMinutesToday: workoutMinutes,
            exerciseRepsToday: exerciseReps
        )
    }
}

#Preview {
    MainTabView()
}


// MARK: - Coaching notifications

/// Encouragement and suggestions based on recent history. Everything here is
/// throttled so it reads as an occasional nudge, never nagging:
/// - Trend: at most once a week, compares the last 7 days of tracked app time
///   with the 7 before. Praise when it's down 10%+, a concrete tip when it's
///   up 10%+, nothing when it's flat.
/// - Difficulty: at most every 2 weeks, after 5 days in a row that ended with
///   an hour or more of screen time unused, suggests asking more per point.
/// Can be switched off in Settings > Coaching.
enum CoachNotifications {

    static let enabledKey = "coachNotificationsEnabled"
    static let trendID = "coach_trend"
    static let difficultyID = "coach_difficulty"

    private static let lastTrendKey = "coachLastTrendScheduled"
    private static let messagesKey = "coachMessages"
    private static let messagesKept = 30

    /// Set when a coaching notification is tapped, so the Insights screen
    /// opens even if the app was launched by the tap.
    static let openInsightsKey = "coachOpenInsightsPending"

    // MARK: Saved messages
    //
    // Every coaching notification is also kept here, so it can be read again
    // in the app (Today > Insights) after the notification is gone.

    struct CoachMessage: Codable, Identifiable {
        let id: UUID
        let kind: String
        let title: String
        let body: String
        let deliverAt: Date
    }

    /// Messages whose notification time has passed, newest first.
    static func deliveredMessages(now: Date = Date()) -> [CoachMessage] {
        allMessages().filter { $0.deliverAt <= now }.sorted { $0.deliverAt > $1.deliverAt }
    }

    private static func allMessages() -> [CoachMessage] {
        guard let data = UserDefaults.standard.data(forKey: messagesKey),
              let decoded = try? JSONDecoder().decode([CoachMessage].self, from: data) else { return [] }
        return decoded
    }

    private static func saveMessage(_ message: CoachMessage) {
        // A not-yet-delivered message of the same kind is being rescheduled — replace it.
        var messages = allMessages().filter { !($0.kind == message.kind && $0.deliverAt > Date()) }
        messages.append(message)
        messages.sort { $0.deliverAt > $1.deliverAt }
        if let data = try? JSONEncoder().encode(Array(messages.prefix(messagesKept))) {
            UserDefaults.standard.set(data, forKey: messagesKey)
        }
    }

    // MARK: Weekly numbers (also shown live on the Insights screen)

    struct DayMinutes: Identifiable {
        let date: Date
        let minutes: Int
        var id: Date { date }
    }

    struct WeeklyTrend {
        /// The last 7 complete days, oldest first.
        let lastWeek: [DayMinutes]
        let lastAverage: Int
        let previousAverage: Int
    }

    static func weeklyTrend(screenMinutesOn: (Date) -> Int, now: Date = Date()) -> WeeklyTrend {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int) -> Date {
            calendar.date(byAdding: .day, value: -offset, to: today) ?? today
        }
        let lastWeek = (1...7).reversed().map { DayMinutes(date: day($0), minutes: screenMinutesOn(day($0))) }
        let previousTotal = (8...14).map { screenMinutesOn(day($0)) }.reduce(0, +)
        return WeeklyTrend(lastWeek: lastWeek,
                           lastAverage: lastWeek.map(\.minutes).reduce(0, +) / 7,
                           previousAverage: previousTotal / 7)
    }
    private static let lastDifficultyKey = "coachLastDifficultyScheduled"
    private static let appGroup = "group.com.samring.texercise"

    /// On unless the user has switched it off.
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    static func evaluate(screenMinutesOn: (Date) -> Int,
                         earliestScreenTimeDate: Date?,
                         settings: PointSettings) {
        guard isEnabled else {
            UNUserNotificationCenter.current()
                .removePendingNotificationRequests(withIdentifiers: [trendID, difficultyID])
            return
        }
        evaluateTrend(screenMinutesOn: screenMinutesOn,
                      earliestScreenTimeDate: earliestScreenTimeDate,
                      settings: settings)
        evaluateDifficulty(settings: settings)
    }

    // MARK: Trend

    private static func evaluateTrend(screenMinutesOn: (Date) -> Int,
                                      earliestScreenTimeDate: Date?,
                                      settings: PointSettings) {
        guard daysSince(lastTrendKey) >= 7 else { return }

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        // Need two full weeks of history to compare.
        guard let earliest = earliestScreenTimeDate,
              let twoWeeksAgo = calendar.date(byAdding: .day, value: -14, to: today),
              calendar.startOfDay(for: earliest) <= twoWeeksAgo else { return }

        let trend = weeklyTrend(screenMinutesOn: screenMinutesOn)
        let lastWeek = trend.lastWeek.map(\.date)
        let lastAverage = trend.lastAverage
        let previousAverage = trend.previousAverage

        // Too little use either way to say anything useful.
        guard max(lastAverage, previousAverage) >= 10 else { return }

        let change = Double(lastAverage - previousAverage) / Double(max(previousAverage, 1))
        let title: String
        let body: String

        if change <= -0.10 {
            title = "Screen time is down this week 📉"
            body = "You averaged \(lastAverage) min a day in tracked apps, down from \(previousAverage) the week before. Nice work — keep it going!"
        } else if change >= 0.10 {
            title = "Screen time crept up this week"
            body = "You averaged \(lastAverage) min a day in tracked apps, up from \(previousAverage). "
                + suggestion(lastWeek: lastWeek, lastAverage: lastAverage,
                             screenMinutesOn: screenMinutesOn, settings: settings)
        } else {
            return // Flat — nothing worth interrupting for.
        }

        schedule(id: trendID, title: title, body: body, hour: 19, minute: 30)
        UserDefaults.standard.set(Date(), forKey: lastTrendKey)
    }

    /// One concrete, doable tip, picked from what's actually set up.
    private static func suggestion(lastWeek: [Date],
                                   lastAverage: Int,
                                   screenMinutesOn: (Date) -> Int,
                                   settings: PointSettings) -> String {
        if settings.maxDailyScreenTimeMinutes == 0 {
            let target = max(15, Int((Double(lastAverage) * 0.8 / 15).rounded()) * 15)
            return "Try a daily limit of about \(target) min in Settings to bring it back down."
        }
        if Overdraft.active(in: UserDefaults(suiteName: appGroup)) > 0 {
            return "Try lowering your overdraft in Settings so your apps lock a little sooner."
        }
        if let heaviest = lastWeek.max(by: { screenMinutesOn($0) < screenMinutesOn($1) }) {
            let weekday = heaviest.formatted(.dateTime.weekday(.wide))
            return "\(weekday) was your heaviest day — try a quick set of push-ups or a walk before opening your apps that day."
        }
        return "Try a quick set of push-ups or a walk before opening your apps."
    }

    // MARK: Difficulty

    private static func evaluateDifficulty(settings: PointSettings) {
        guard daysSince(lastDifficultyKey) >= 14 else { return }

        let records = DailyRecord.load(from: UserDefaults(suiteName: appGroup))
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let minutesPerPoint = max(1, settings.screenTimeMinutesPerPenalty)
        let streakDays = 5
        let spareMinutesNeeded = 60

        // Each of the last 5 complete days must have ended with an hour spare.
        for offset in 1...streakDays {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today),
                  let record = records[SharedDate.todayString(date)],
                  record.netPoints * minutesPerPoint >= spareMinutesNeeded else { return }
        }

        let suggestedSteps = settings.stepsPerPoint + 50
        schedule(
            id: difficultyID,
            title: "Ready for more of a challenge? 💪",
            body: "You've ended \(streakDays) days in a row with an hour or more of screen time to spare. Try \(suggestedSteps) steps per point (or a few more reps per point) in Settings.",
            hour: 8, minute: 30
        )
        UserDefaults.standard.set(Date(), forKey: lastDifficultyKey)
    }

    // MARK: Helpers

    private static func daysSince(_ key: String) -> Int {
        guard let last = UserDefaults.standard.object(forKey: key) as? Date else { return .max }
        return Calendar.current.dateComponents([.day], from: last, to: Date()).day ?? .max
    }

    /// Schedules one notification for the next occurrence of hour:minute.
    private static func schedule(id: String, title: String, body: String, hour: Int, minute: Int) {
        let calendar = Calendar.current
        var components = DateComponents()
        components.hour = hour
        components.minute = minute
        guard let fireDate = calendar.nextDate(after: Date(), matching: components,
                                               matchingPolicy: .nextTime) else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let trigger = UNCalendarNotificationTrigger(
            dateMatching: calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate),
            repeats: false
        )
        saveMessage(CoachMessage(id: UUID(), kind: id, title: title, body: body, deliverAt: fireDate))

        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger)) { error in
            if let error {
                print("❌ Failed to schedule \(id): \(error.localizedDescription)")
            } else {
                print("✅ Scheduled \(id) for \(fireDate)")
            }
        }
    }
}


extension Notification.Name {
    /// Posted when a coaching notification is tapped.
    static let openCoachInsights = Notification.Name("openCoachInsights")
}

// MARK: - Insights screen

/// This week's tracked screen time against last week, plus every coaching
/// message so far — so a notification can be read again after it's gone.
struct CoachInsightsView: View {
    let screenMinutesOn: (Date) -> Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let trend = CoachNotifications.weeklyTrend(screenMinutesOn: screenMinutesOn)
        let messages = CoachNotifications.deliveredMessages()
        let maxMinutes = max(1, trend.lastWeek.map(\.minutes).max() ?? 1)

        NavigationView {
            List {
                Section {
                    HStack {
                        Text("Last 7 days")
                        Spacer()
                        Text("\(trend.lastAverage) min/day").bold()
                    }
                    HStack {
                        Text("Week before")
                        Spacer()
                        Text("\(trend.previousAverage) min/day")
                            .foregroundColor(.secondary)
                    }
                    if trend.previousAverage > 0 {
                        let change = trend.lastAverage - trend.previousAverage
                        Text(change == 0 ? "Same as the week before"
                             : change < 0 ? "Down \(-change) min a day 📉"
                             : "Up \(change) min a day")
                            .font(.subheadline)
                            .foregroundColor(change <= 0 ? .green : .orange)
                    }

                    ForEach(trend.lastWeek) { day in
                        HStack(spacing: 8) {
                            Text(day.date.formatted(.dateTime.weekday(.abbreviated)))
                                .frame(width: 36, alignment: .leading)
                                .font(.caption)
                                .foregroundColor(.secondary)
                            GeometryReader { geo in
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.blue.opacity(0.7))
                                    .frame(width: max(2, geo.size.width * CGFloat(day.minutes) / CGFloat(maxMinutes)))
                            }
                            .frame(height: 10)
                            Text("\(day.minutes) min")
                                .font(.caption)
                                .monospacedDigit()
                                .frame(width: 56, alignment: .trailing)
                        }
                    }
                } header: {
                    Text("Tracked screen time")
                } footer: {
                    Text("Averages over the last 7 full days, not counting today.")
                }

                Section("Messages") {
                    if messages.isEmpty {
                        Text("Your weekly updates and challenge suggestions will appear here.")
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(messages) { message in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(message.title).font(.headline)
                                Text(message.body).font(.subheadline)
                                Text(message.deliverAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .navigationTitle("Insights")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
