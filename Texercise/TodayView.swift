import SwiftUI
import HealthKit

struct TodayView: View {
    @EnvironmentObject var healthStore: HealthStore
    @EnvironmentObject var screenTimeStore: ScreenTimeStore
    @EnvironmentObject var exerciseStore: ExerciseStore
    @EnvironmentObject var pointSettings: PointSettingsStore
    @EnvironmentObject var goalSettings: GoalSettingsStore
    @EnvironmentObject var blockingEventStore: BlockingEventStore
    
    @Binding var showingSettings: Bool

    @ObservedObject private var blockingManager = AppBlockingManager.shared

    /// Hides the banner for the current block only. Reset whenever a new
    /// block starts, so a fresh lockout is always announced.
    @State private var bannerDismissed = false
    
    @State private var showingExerciseOptions = false
    @State private var showingAddWorkout = false
    @State private var showingAddScreenTime = false
    @State private var showingInsights = false
    @AppStorage("coachDismissedMessageID") private var dismissedCoachMessageID = ""
    
    private var todayPoints: Int {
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
    
    // MARK: - Coaching messages

    private func openInsightsIfRequested() {
        guard UserDefaults.standard.bool(forKey: CoachNotifications.openInsightsKey) else { return }
        UserDefaults.standard.set(false, forKey: CoachNotifications.openInsightsKey)
        showingInsights = true
    }

    /// The newest coaching message from the last 7 days, until dismissed.
    @ViewBuilder
    private var latestCoachMessageCard: some View {
        if let message = CoachNotifications.deliveredMessages().first,
           message.deliverAt > Date().addingTimeInterval(-7 * 24 * 3600),
           message.id.uuidString != dismissedCoachMessageID {
            Button {
                showingInsights = true
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "lightbulb.fill")
                        .foregroundColor(.yellow)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(message.title)
                            .font(.subheadline.bold())
                            .foregroundColor(.primary)
                        Text(message.body)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                        Text("See insights")
                            .font(.caption.bold())
                            .foregroundColor(.accentColor)
                    }
                    Spacer(minLength: 0)
                    Button {
                        dismissedCoachMessageID = message.id.uuidString
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding()
                .background(Color(.secondarySystemBackground))
                .cornerRadius(12)
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }

    // MARK: - Screen time left
    //
    // Testers found net points hard to translate into "how long can I keep
    // using my apps?", so the headline is minutes left and points sit
    // underneath. Minutes left is the smaller of what your points buy and
    // what's left under the daily limit (if one is set).

    /// Points you may borrow below zero today before apps lock.
    private var overdraftToday: Int {
        Overdraft.active(in: UserDefaults(suiteName: "group.com.samring.texercise"))
    }

    /// Points currently borrowed (how far below zero you are).
    private var pointsBorrowed: Int {
        max(0, -todayPoints)
    }

    /// Overdraft still available today. It's a daily allowance: what's been
    /// borrowed stays used even after earning points back.
    private var overdraftLeftToday: Int {
        Overdraft.remainingToday(netPoints: todayPoints,
                                 in: UserDefaults(suiteName: "group.com.samring.texercise"))
    }

    /// Minutes of tracked app time your net points (plus any overdraft left) pay for.
    private var minutesLeftFromPoints: Int {
        (max(0, todayPoints) + overdraftLeftToday) * max(1, pointSettings.settings.screenTimeMinutesPerPenalty)
    }

    /// Minutes left under the hard daily limit, or nil when no limit is set.
    private var minutesLeftUnderDailyLimit: Int? {
        let limit = pointSettings.settings.maxDailyScreenTimeMinutes
        guard limit > 0 else { return nil }
        return max(0, limit - screenTimeStore.totalMinutes(on: Date()))
    }

    private var screenTimeMinutesLeft: Int {
        min(minutesLeftFromPoints, minutesLeftUnderDailyLimit ?? Int.max)
    }

    /// True when the daily limit, not points, is what's holding you back.
    private var isLimitedByDailyLimit: Bool {
        guard let underLimit = minutesLeftUnderDailyLimit else { return false }
        return underLimit < minutesLeftFromPoints
    }

    private var isDailyLimitReached: Bool {
        blockingManager.isHardBlocked || minutesLeftUnderDailyLimit == 0
    }

    /// Headline for the centre of the rings / the no-goals card.
    @ViewBuilder
    private func screenTimeLeftSummary(numberSize: CGFloat) -> some View {
        VStack(spacing: 4) {
            if isDailyLimitReached {
                Text("Locked")
                    .font(.system(size: numberSize * 0.75, weight: .bold))
                    .foregroundColor(.red)
                Text("Daily limit reached")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else if screenTimeMinutesLeft == 0 {
                Text("0 min")
                    .font(.system(size: numberSize, weight: .bold))
                    .foregroundColor(.red)
                Text("Apps locked · earn more")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                Text("\(screenTimeMinutesLeft) min")
                    .font(.system(size: numberSize, weight: .bold))
                    .foregroundColor(pointsBorrowed > 0 ? .orange : .green)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                Text(isLimitedByDailyLimit ? "left · daily limit"
                     : pointsBorrowed > 0 ? "left · \(pointsBorrowed) borrowed"
                     : "screen time left")
                    .font(.caption)
                    .foregroundColor(pointsBorrowed > 0 && !isLimitedByDailyLimit ? .orange : .secondary)
            }

            Text("\(todayPoints) net points")
                .font(.caption2)
                .foregroundColor(todayPoints >= 0 ? .secondary : .red)
        }
        .multilineTextAlignment(.center)
    }

    /// One-line status shown under the rings (the rings' centre only has
    /// room for the number).
    private var screenTimeStatusLine: String {
        if isDailyLimitReached {
            return "Daily limit reached"
        } else if screenTimeMinutesLeft == 0 {
            return overdraftToday > 0 && todayPoints <= 0
                ? "Overdraft used up for today · earn more to unlock"
                : "Apps locked · earn more"
        } else if isLimitedByDailyLimit {
            return "Screen time left · capped by your daily limit"
        } else if pointsBorrowed > 0 {
            return "Borrowing · \(overdraftLeftToday) of \(overdraftToday) overdraft points left today"
        } else if overdraftToday > 0 && overdraftLeftToday < overdraftToday {
            return "Screen time left · \(overdraftLeftToday) of \(overdraftToday) overdraft points left today"
        } else {
            return "Screen time left"
        }
    }

    /// The sum behind "N min left", so it's clear where the number comes
    /// from — e.g. "-3 net points + 5 overdraft = 2 min".
    private var screenTimeMathLine: String {
        let minutesPerPoint = max(1, pointSettings.settings.screenTimeMinutesPerPenalty)
        var points = "\(todayPoints) net point\(abs(todayPoints) == 1 ? "" : "s")"
        if overdraftToday > 0 {
            if todayPoints < 0 {
                // Below zero: only the overdraft that's left counts.
                points += " · \(overdraftLeftToday) overdraft left"
            } else {
                points += " + \(overdraftLeftToday) overdraft left"
            }
        }
        var math = overdraftToday > 0 || minutesPerPoint > 1
            ? (minutesPerPoint > 1 ? "(\(points)) × \(minutesPerPoint) min" : points)
            : points
        if overdraftToday > 0 || minutesPerPoint > 1 {
            math += " = \(minutesLeftFromPoints) min"
        }
        if let underLimit = minutesLeftUnderDailyLimit {
            math += " · \(underLimit) min left under daily limit"
        }
        return math
    }

    private var screenTimeColor: Color {
        if isDailyLimitReached || screenTimeMinutesLeft == 0 { return .red }
        return pointsBorrowed > 0 ? .orange : .green
    }

    private var enabledGoalCount: Int {
        let g = goalSettings.goals
        return [g.stepsGoalEnabled, g.pointsGoalEnabled, g.workoutGoalEnabled, g.exerciseGoalEnabled]
            .filter { $0 }.count
    }

    /// Number-only version for the middle of the rings, sized to the
    /// innermost ring so it always fits (down to the 80pt ring with four
    /// goals on a small phone).
    private var screenTimeLeftCompact: some View {
        let diameter = MultiRingView.innerDiameter(enabledCount: enabledGoalCount)
        return VStack(spacing: 0) {
            if isDailyLimitReached {
                Image(systemName: "lock.fill")
                    .font(.system(size: diameter * 0.32, weight: .bold))
                    .foregroundColor(.red)
            } else {
                Text("\(screenTimeMinutesLeft)")
                    .font(.system(size: diameter * 0.4, weight: .bold, design: .rounded))
                    .foregroundColor(screenTimeColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.3)
            }
            Text(isDailyLimitReached ? "locked" : "min left")
                .font(.system(size: max(9, diameter * 0.13)))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
        // A square inscribed in the circle is ~70% of its diameter.
        .frame(width: diameter * 0.7, height: diameter * 0.7)
    }

    private var todaysWorkouts: [WorkoutSummary] {
        healthStore.workouts(on: Date())
    }
    
    private var todayWorkoutMinutes: Int {
        todaysWorkouts.reduce(0) { $0 + $1.durationMinutes }
    }
    
    // Exercise ring counts points (not raw reps/seconds)
    private var todayExercisePoints: Int {
        exerciseStore.exercises(for: Date()).reduce(0) { total, entry in
            total + pointsForExerciseEntry(entry)
        }
    }
    
    // Progress calculations
    private var stepsProgress: Double {
        Double(healthStore.stepsToday) / Double(goalSettings.goals.dailyStepsGoal)
    }
    
    private var pointsProgress: Double {
        Double(todayPoints) / Double(goalSettings.goals.dailyPointsGoal)
    }
    
    private var workoutProgress: Double {
        Double(todayWorkoutMinutes) / Double(goalSettings.goals.dailyWorkoutMinutesGoal)
    }
    
    private var exerciseProgress: Double {
        Double(todayExercisePoints) / Double(goalSettings.goals.dailyExerciseRepsGoal)
    }
    
    /// Points for a single ExerciseEntry — uses per-exercise settings
    private func pointsForExerciseEntry(_ entry: ExerciseEntry) -> Int {
        let type = entry.type?.lowercased() ?? ""
        let count = Int(entry.count)
        let s = pointSettings.settings
        if type.contains("plank") {
            return s.plankSecondsPerPoint > 0 ? count / s.plankSecondsPerPoint : 0
        } else if type.contains("push") {
            return s.pushupsPerPoint > 0 ? count / s.pushupsPerPoint : 0
        } else if type.contains("squat") {
            return s.squatsPerPoint > 0 ? count / s.squatsPerPoint : 0
        } else if type.contains("sit") {
            return s.situpsPerPoint > 0 ? count / s.situpsPerPoint : 0
        } else if type.contains("lunge") {
            return s.lungeRepsPerPoint > 0 ? count / s.lungeRepsPerPoint : 0
        } else {
            return count
        }
    }

    /// Points for a grouped exercise type + total count (used in summary rows)
    private func pointsForExerciseType(_ type: String, count: Int) -> Int {
        let t = type.lowercased()
        let s = pointSettings.settings
        if t.contains("plank") {
            return s.plankSecondsPerPoint > 0 ? count / s.plankSecondsPerPoint : 0
        } else if t.contains("push") {
            return s.pushupsPerPoint > 0 ? count / s.pushupsPerPoint : 0
        } else if t.contains("squat") {
            return s.squatsPerPoint > 0 ? count / s.squatsPerPoint : 0
        } else if t.contains("sit") {
            return s.situpsPerPoint > 0 ? count / s.situpsPerPoint : 0
        } else if t.contains("lunge") {
            return s.lungeRepsPerPoint > 0 ? count / s.lungeRepsPerPoint : 0
        } else {
            return count
        }
    }
    
    private func checkAndCancelNotification() {
        NotificationScheduler.updateGoalReminder(
            goals: goalSettings.goals,
            stepsToday: healthStore.stepsToday,
            pointsToday: todayPoints,
            workoutMinutesToday: todayWorkoutMinutes,
            exerciseRepsToday: todayExercisePoints
        )
    }
    
    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 20) {

                    // MARK: - Blocking Banner (inline, dismissible)
                    if blockingManager.isBlocking && !bannerDismissed {
                        BlockingBannerView(isHardBlocked: blockingManager.isHardBlocked) {
                            withAnimation(.easeInOut) { bannerDismissed = true }
                        }
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    
                    // MARK: - Progress Rings with Net Points (Only if goals enabled)
                    if goalSettings.goals.anyGoalEnabled {
                        ZStack {
                            MultiRingView(
                                stepsProgress: stepsProgress,
                                pointsProgress: pointsProgress,
                                workoutProgress: workoutProgress,
                                exerciseProgress: exerciseProgress,
                                stepsEnabled: goalSettings.goals.stepsGoalEnabled,
                                pointsEnabled: goalSettings.goals.pointsGoalEnabled,
                                workoutEnabled: goalSettings.goals.workoutGoalEnabled,
                                exerciseEnabled: goalSettings.goals.exerciseGoalEnabled
                            )
                            
                            // Minutes left in the center of the rings
                            screenTimeLeftCompact
                        }
                        .padding(.top)
                        .padding(.horizontal)

                        VStack(spacing: 2) {
                            Text(screenTimeStatusLine)
                                .font(.caption)
                                .foregroundColor(screenTimeColor == .green ? .secondary : screenTimeColor)
                            Text(screenTimeMathLine)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                        .padding(.bottom, 8)

                        latestCoachMessageCard
                        
                        // Legend (only show enabled goals)
                        HStack(spacing: 20) {
                            if goalSettings.goals.stepsGoalEnabled {
                                VStack(spacing: 4) {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(Color.green)
                                            .frame(width: 8, height: 8)
                                        Text("Steps")
                                            .font(.caption2)
                                    }
                                    Text("\(healthStore.stepsToday)/\(goalSettings.goals.dailyStepsGoal)")
                                        .font(.caption2.bold())
                                        .foregroundColor(.secondary)
                                }
                            }
                            
                            if goalSettings.goals.pointsGoalEnabled {
                                VStack(spacing: 4) {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(Color.blue)
                                            .frame(width: 8, height: 8)
                                        Text("Points")
                                            .font(.caption2)
                                    }
                                    Text("\(todayPoints)/\(goalSettings.goals.dailyPointsGoal)")
                                        .font(.caption2.bold())
                                        .foregroundColor(.secondary)
                                }
                            }
                            
                            if goalSettings.goals.workoutGoalEnabled {
                                VStack(spacing: 4) {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(Color.orange)
                                            .frame(width: 8, height: 8)
                                        Text("Workout")
                                            .font(.caption2)
                                    }
                                    Text("\(todayWorkoutMinutes)/\(goalSettings.goals.dailyWorkoutMinutesGoal)")
                                        .font(.caption2.bold())
                                        .foregroundColor(.secondary)
                                }
                            }
                            
                            if goalSettings.goals.exerciseGoalEnabled {
                                VStack(spacing: 4) {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(Color.purple)
                                            .frame(width: 8, height: 8)
                                        Text("Exercise")
                                            .font(.caption2)
                                    }
                                    Text("\(todayExercisePoints)/\(goalSettings.goals.dailyExerciseRepsGoal)")
                                        .font(.caption2.bold())
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .padding(.bottom)
                        .padding(.horizontal)
                    } else {
                        // Show screen time left card if no goals enabled
                        VStack(spacing: 8) {
                            Text("Screen Time Left Today")
                                .font(.headline)
                                .foregroundColor(.secondary)
                            
                            screenTimeLeftSummary(numberSize: 64)
                        }
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color(.systemBackground))
                        .cornerRadius(16)
                        .shadow(color: .black.opacity(0.1), radius: 10)
                        .padding(.horizontal)
                    }
                    
                    // MARK: - Health Stats
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Health")
                            .font(.title2.bold())
                            .padding(.horizontal)
                        
                        VStack(spacing: 12) {
                            HStack {
                                Image(systemName: "figure.walk")
                                    .foregroundColor(.green)
                                    .frame(width: 30)
                                Text("Steps")
                                Spacer()
                                Text("\(healthStore.stepsToday)")
                                    .bold()
                            }
                            .padding()
                            .background(Color(.secondarySystemBackground))
                            .cornerRadius(12)
                            
                            HStack {
                                Image(systemName: "figure.run")
                                    .foregroundColor(.orange)
                                    .frame(width: 30)
                                Text("Distance")
                                Spacer()
                                Text(String(format: "%.1f mi", healthStore.distanceTodayMiles))
                                    .bold()
                            }
                            .padding()
                            .background(Color(.secondarySystemBackground))
                            .cornerRadius(12)
                        }
                        .padding(.horizontal)
                    }
                    
                    // MARK: - Workouts Section
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Workouts")
                                .font(.title2.bold())
                            Spacer()
                            Button {
                                showingAddWorkout = true
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.title2)
                            }
                        }
                        .padding(.horizontal)
                        
                        if todaysWorkouts.isEmpty {
                            Text("No workouts yet today")
                                .foregroundColor(.secondary)
                                .padding(.horizontal)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(todaysWorkouts) { workout in
                                    NavigationLink {
                                        WorkoutDetailView(workout: workout)
                                            .environmentObject(healthStore)
                                    } label: {
                                        WorkoutRowView(workout: workout)
                                    }
                                    .buttonStyle(PlainButtonStyle())
                                }
                            }
                            .padding(.horizontal)
                        }
                    }
                    
                    // MARK: - Exercises (Pushups, Squats, Sit-ups, Lunges, Plank)
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Exercises")
                                .font(.title2.bold())
                            Spacer()
                            Button {
                                showingExerciseOptions = true
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.title2)
                            }
                        }
                        .padding(.horizontal)
                        
                        let todaysExercises = exerciseStore.exercises(for: Date())
                        
                        if todaysExercises.isEmpty {
                            Text("No exercises logged yet")
                                .foregroundColor(.secondary)
                                .padding(.horizontal)
                        } else {
                            let exerciseSummary = Dictionary(grouping: todaysExercises) { entry -> String in
                                let type = entry.type ?? "Other"
                                if type.lowercased().contains("push") {
                                    return "Pushups"
                                } else if type.lowercased().contains("squat") {
                                    return "Squats"
                                } else if type.lowercased().contains("sit") {
                                    return "Sit-ups"
                                } else if type.lowercased().contains("lunge") {
                                    return "Lunges"
                                } else if type.lowercased().contains("plank") {
                                    return "Plank"
                                } else {
                                    return "Other"
                                }
                            }
                            .mapValues { exercises in
                                exercises.reduce(0) { $0 + Int($1.count) }
                            }
                            .sorted { $0.key < $1.key }
                            
                            VStack(spacing: 8) {
                                ForEach(exerciseSummary, id: \.key) { type, total in
                                    NavigationLink {
                                        DayDetailView(date: Date())
                                            .environmentObject(healthStore)
                                            .environmentObject(exerciseStore)
                                            .environmentObject(screenTimeStore)
                                            .environmentObject(pointSettings)
                                            .environmentObject(blockingEventStore)
                                    } label: {
                                        HStack {
                                            Image(systemName: iconForExerciseType(type))
                                                .foregroundColor(.purple)
                                                .frame(width: 30)
                                            
                                            Text(type)
                                                .font(.headline)
                                            
                                            Spacer()
                                            
                                            if type.lowercased().contains("plank") {
                                                Text("\(total) sec")
                                                    .font(.subheadline)
                                                    .foregroundColor(.secondary)
                                            } else {
                                                Text("\(total) reps")
                                                    .font(.subheadline)
                                                    .foregroundColor(.secondary)
                                            }
                                            
                                            Text("+\(pointsForExerciseType(type, count: total)) pts")
                                                .font(.headline)
                                                .foregroundColor(.green)
                                        }
                                        .padding()
                                        .background(Color(.secondarySystemBackground))
                                        .cornerRadius(12)
                                    }
                                    .buttonStyle(PlainButtonStyle())
                                }
                            }
                            .padding(.horizontal)
                        }
                    }
                    
                    // MARK: - Screen Time (summary only — detail in History)
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Screen Time")
                                .font(.title2.bold())
                            Spacer()
                            Button {
                                showingAddScreenTime = true
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.title2)
                            }
                        }
                        .padding(.horizontal)
                        
                        let totalMinutes = screenTimeStore.totalMinutes(on: Date())
                        let penaltyPoints = totalMinutes / max(1, pointSettings.settings.screenTimeMinutesPerPenalty)
                        
                        NavigationLink {
                            DayDetailView(date: Date())
                                .environmentObject(healthStore)
                                .environmentObject(exerciseStore)
                                .environmentObject(screenTimeStore)
                                .environmentObject(pointSettings)
                                .environmentObject(blockingEventStore)
                        } label: {
                            HStack {
                                Image(systemName: "iphone")
                                    .foregroundColor(.red)
                                    .frame(width: 30)
                                Text("Total Today")
                                    .font(.headline)
                                Spacer()
                                Text("\(totalMinutes) min")
                                    .foregroundColor(.secondary)
                                Text("-\(penaltyPoints) pts")
                                    .font(.headline)
                                    .foregroundColor(.red)
                            }
                            .padding()
                            .background(Color(.secondarySystemBackground))
                            .cornerRadius(12)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .padding(.horizontal)
                        
                        if blockingEventStore.todayCount > 0 {
                            NavigationLink {
                                DayDetailView(date: Date())
                                    .environmentObject(healthStore)
                                    .environmentObject(exerciseStore)
                                    .environmentObject(screenTimeStore)
                                    .environmentObject(pointSettings)
                                    .environmentObject(blockingEventStore)
                            } label: {
                                HStack {
                                    Image(systemName: "lock.fill")
                                        .foregroundColor(.red)
                                        .frame(width: 30)
                                    Text("Blocked Today")
                                        .font(.headline)
                                    Spacer()
                                    Text("\(blockingEventStore.todayCount) time\(blockingEventStore.todayCount == 1 ? "" : "s")")
                                        .font(.headline)
                                        .foregroundColor(.red)
                                }
                                .padding()
                                .background(Color(.secondarySystemBackground))
                                .cornerRadius(12)
                            }
                            .buttonStyle(PlainButtonStyle())
                            .padding(.horizontal)
                        }
                        
                    }
                }
                .padding(.vertical)
            }
            .navigationTitle("Today")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingInsights = true
                    } label: {
                        Image(systemName: "chart.line.uptrend.xyaxis")
                    }
                    .accessibilityLabel("Insights")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                    }
                }
            }
            .onAppear {
                checkAndCancelNotification()
                openInsightsIfRequested()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openCoachInsights)) { _ in
                openInsightsIfRequested()
            }
            .sheet(isPresented: $showingInsights) {
                CoachInsightsView(screenMinutesOn: { screenTimeStore.totalMinutes(on: $0) })
            }
            .onChange(of: todayPoints) {
                checkAndCancelNotification()
            }
            .onChange(of: blockingManager.isBlocking) { _, isBlocking in
                // A new block (or an unblock) re-arms the banner.
                if isBlocking { bannerDismissed = false }
            }
            .animation(.easeInOut, value: blockingManager.isBlocking)
            .sheet(isPresented: $showingExerciseOptions) {
                ExerciseOptionsView()
                    .environmentObject(exerciseStore)
            }
            .sheet(isPresented: $showingAddWorkout) {
                AddWorkoutView()
                    .environmentObject(healthStore)
            }
            .sheet(isPresented: $showingAddScreenTime) {
                ScreenTimeLogView()
                    .environmentObject(screenTimeStore)
                    .environmentObject(pointSettings)
            }
        }
    }
    
    private func iconForExerciseType(_ type: String) -> String {
        let t = type.lowercased()
        if t.contains("push") {
            return "figure.strengthtraining.traditional"
        } else if t.contains("squat") {
            return "figure.strengthtraining.functional"
        } else if t.contains("sit") {
            return "figure.core.training"
        } else if t.contains("lunge") {
            return "figure.walk"
        } else if t.contains("plank") {
            return "figure.core.training"
        } else {
            return "figure.strengthtraining.traditional"
        }
    }
}

// MARK: - Workout Row View
struct WorkoutRowView: View {
    let workout: WorkoutSummary
    
    var body: some View {
        HStack {
            Image(systemName: iconForWorkoutType(workout.activityType))
                .foregroundColor(.orange)
                .frame(width: 30)
            
            VStack(alignment: .leading, spacing: 4) {
                Text(workout.activityName)
                    .font(.headline)
                
                HStack {
                    Text("\(workout.durationMinutes) min")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    
                    if let distance = workout.distanceMiles, distance > 0 {
                        Text("•")
                            .foregroundColor(.secondary)
                        Text(String(format: "%.2f mi", distance))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            
            Spacer()
            
            Text("+\(workout.durationMinutes)")
                .font(.headline)
                .foregroundColor(.green)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }
    
    private func iconForWorkoutType(_ type: UInt) -> String {
        switch type {
        case HKWorkoutActivityType.running.rawValue: return "figure.run"
        case HKWorkoutActivityType.cycling.rawValue: return "bicycle"
        case HKWorkoutActivityType.swimming.rawValue: return "figure.pool.swim"
        case HKWorkoutActivityType.walking.rawValue: return "figure.walk"
        case HKWorkoutActivityType.hiking.rawValue: return "figure.hiking"
        default: return "figure.mixed.cardio"
        }
    }
}

#Preview {
    MainTabView()
}
