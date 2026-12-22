import Foundation
import HealthKit

/// What goes on a share card, worked out separately from how it looks.
///
/// The card celebrates earning screen time and not using all of it, so the
/// main style leads with the minutes left over. The other style shows only
/// what was earned, for days that went over, or for anyone who would rather
/// not post how much screen time they used.
struct ShareCardData: Equatable, Identifiable {
    struct Line: Identifiable, Equatable {
        let id: String
        let label: String
        let minutes: Int
    }

    let date: Date
    var id: Date { date }
    /// Everything that earned points today, largest first.
    let lines: [Line]
    let earnedMinutes: Int
    let usedMinutes: Int
    /// False when nothing measures screen time, so "used 0" would mislead.
    let knowsUsage: Bool

    var leftOverMinutes: Int { earnedMinutes - usedMinutes }

    /// "I earned more than I used" has to be true before it's offered.
    var canShowLeftOver: Bool { knowsUsage && leftOverMinutes > 0 }

    static let maxLines = 4
    private static let otherID = "other"

    /// The lines to print once some are hidden. Hidden lines are folded into
    /// "Other activity", so the list still adds up to the total.
    func visibleLines(hiding hidden: Set<String>) -> [Line] {
        var shown = lines.filter { !hidden.contains($0.id) }
        var folded = lines.filter { hidden.contains($0.id) }.reduce(0) { $0 + $1.minutes }

        let room = folded > 0 || shown.count > Self.maxLines ? Self.maxLines - 1 : Self.maxLines
        while shown.count > room {
            folded += shown.removeLast().minutes
        }
        if folded > 0 {
            let label = shown.isEmpty ? "Activity" : "Other activity"
            shown.append(Line(id: Self.otherID, label: label, minutes: folded))
        }
        return shown
    }

    static func today(
        steps: Int,
        workouts: [WorkoutSummary],
        exercises: [ExerciseEntry],
        screenMinutes: Int,
        isTrackingEnabled: Bool,
        settings: PointSettings,
        date: Date = Date()
    ) -> ShareCardData {
        let minutesPerPoint = max(1, settings.screenTimeMinutesPerPenalty)
        var lines: [Line] = []

        func add(_ id: String, _ label: String, points: Int) {
            guard points > 0 else { return }
            lines.append(Line(id: id, label: label, minutes: points * minutesPerPoint))
        }

        if settings.stepsPerPoint > 0 {
            add("steps", counted(steps, "step", "steps"), points: steps / settings.stepsPerPoint)
        }

        // Workout points come from the day's combined minutes, so split that
        // total between the types. The last one takes the rounding.
        if settings.workoutMinutesPerPoint > 0 {
            var minutesByName: [String: Int] = [:]
            for workout in workouts {
                minutesByName[workoutName(workout), default: 0] += workout.durationMinutes
            }
            let sorted = minutesByName.sorted {
                $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
            }
            var minutesSoFar = 0
            var pointsSoFar = 0
            for (name, minutes) in sorted {
                minutesSoFar += minutes
                let points = minutesSoFar / settings.workoutMinutesPerPoint - pointsSoFar
                pointsSoFar += points
                add("workout-\(name)", "\(minutes)-minute \(name)", points: points)
            }
        }

        // Exercise points round per entry, so let Points add them up.
        for (type, entries) in Dictionary(grouping: exercises, by: { ($0.type ?? "").lowercased() }) {
            let count = entries.reduce(0) { $0 + Int($1.count) }
            add("exercise-\(type)",
                exerciseLabel(type, count: count),
                points: Points.exercise(entries, settings: settings))
        }

        lines.sort { $0.minutes == $1.minutes ? $0.id < $1.id : $0.minutes > $1.minutes }

        return ShareCardData(
            date: date,
            lines: lines,
            earnedMinutes: lines.reduce(0) { $0 + $1.minutes },
            usedMinutes: screenMinutes,
            knowsUsage: isTrackingEnabled || screenMinutes > 0
        )
    }

    // MARK: - Wording

    private static func counted(_ count: Int, _ one: String, _ many: String) -> String {
        "\(count.formatted()) \(count == 1 ? one : many)"
    }

    private static func workoutName(_ workout: WorkoutSummary) -> String {
        switch HKWorkoutActivityType(rawValue: workout.activityType) {
        case .running:  return "run"
        case .walking:  return "walk"
        case .cycling:  return "ride"
        case .swimming: return "swim"
        case .hiking:   return "hike"
        default:        return workout.activityName.lowercased()
        }
    }

    private static func exerciseLabel(_ type: String, count: Int) -> String {
        if type.contains("plank") { return "\(count.formatted())-second plank" }
        if type.contains("push") { return counted(count, "push-up", "push-ups") }
        if type.contains("squat") { return counted(count, "squat", "squats") }
        if type.contains("sit") { return counted(count, "sit-up", "sit-ups") }
        if type.contains("lunge") { return counted(count, "lunge", "lunges") }
        return type.isEmpty ? counted(count, "rep", "reps") : "\(count.formatted()) \(type)"
    }
}
