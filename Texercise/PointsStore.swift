import Foundation

struct PointsStore {
    static func pointsForDay(
        date: Date,
        healthStore: HealthStore,
        exerciseStore: ExerciseStore,
        screenTimeStore: ScreenTimeStore,
        settings: PointSettings = .default
    ) -> DailyPoints {
        let dayStart = Calendar.current.startOfDay(for: date)

        return dailyPoints(
            // Use the historicalSteps dictionary keyed by startOfDay
            steps: healthStore.historicalSteps[dayStart] ?? 0,
            workouts: healthStore.workouts(on: date),
            exercises: exerciseStore.exercises(for: date),
            screenMinutes: screenTimeStore.totalMinutes(on: date),
            settings: settings
        )
    }

    /// Points for many days at once, keyed by start of day. Each store is read
    /// in a single pass, so a 90-day chart doesn't re-scan every entry per day.
    static func pointsByDay(
        days: [Date],
        healthStore: HealthStore,
        exerciseStore: ExerciseStore,
        screenTimeStore: ScreenTimeStore,
        settings: PointSettings = .default
    ) -> [Date: DailyPoints] {
        let calendar = Calendar.current
        let dayStarts = Set(days.map { calendar.startOfDay(for: $0) })
        guard let firstDay = dayStarts.min() else { return [:] }

        var exercisesByDay: [Date: [ExerciseEntry]] = [:]
        for entry in exerciseStore.entries {
            guard let timestamp = entry.timestamp, timestamp >= firstDay else { continue }
            exercisesByDay[calendar.startOfDay(for: timestamp), default: []].append(entry)
        }

        var screenMinutesByDay: [Date: Int] = [:]
        for entry in screenTimeStore.entries {
            guard let date = entry.date, date >= firstDay else { continue }
            screenMinutesByDay[calendar.startOfDay(for: date), default: 0] += Int(entry.minutes)
        }

        // recentWorkouts only reaches back 30 days. Use it where it's complete,
        // so totals match the Recent Days list, and allWorkouts before that.
        let today = calendar.startOfDay(for: Date())
        let recentStart = calendar.date(byAdding: .day, value: -29, to: today) ?? today
        var workoutsByDay: [Date: [WorkoutSummary]] = [:]
        for workout in healthStore.recentWorkouts where workout.startDate >= recentStart {
            workoutsByDay[calendar.startOfDay(for: workout.startDate), default: []].append(workout)
        }
        for workout in healthStore.allWorkouts
        where workout.startDate >= firstDay && workout.startDate < recentStart {
            workoutsByDay[calendar.startOfDay(for: workout.startDate), default: []].append(workout)
        }

        var result: [Date: DailyPoints] = [:]
        for day in dayStarts {
            result[day] = dailyPoints(
                steps: healthStore.historicalSteps[day] ?? 0,
                workouts: workoutsByDay[day] ?? [],
                exercises: exercisesByDay[day] ?? [],
                screenMinutes: screenMinutesByDay[day] ?? 0,
                settings: settings
            )
        }
        return result
    }

    private static func dailyPoints(
        steps: Int,
        workouts: [WorkoutSummary],
        exercises: [ExerciseEntry],
        screenMinutes: Int,
        settings: PointSettings
    ) -> DailyPoints {
        let stepsPoints = settings.stepsPerPoint > 0 ? steps / settings.stepsPerPoint : 0
        let workoutPoints = settings.workoutMinutesPerPoint > 0
            ? workouts.reduce(0) { $0 + $1.durationMinutes } / settings.workoutMinutesPerPoint
            : 0
        let screenPenalty = settings.screenTimeMinutesPerPenalty > 0
            ? screenMinutes / settings.screenTimeMinutesPerPenalty
            : 0

        return DailyPoints(
            steps: stepsPoints,
            workout: workoutPoints,
            exercise: Points.exercise(exercises, settings: settings),
            screen: screenPenalty
        )
    }
}
