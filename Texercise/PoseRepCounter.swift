import Vision
import CoreGraphics
import AudioToolbox
import Foundation

final class PoseRepCounter {
    private var wasInPosition = false
    private var repCount = 0
    var lastPublished = 0
    
    // Plank-specific tracking
    private var plankStartTime: Date?
    private var plankTotalSeconds: Int = 0
    private var plankAccumulatedSeconds: Int = 0
    private var isInPlank = false
    var plankFeedback: PlankFormFeedback = .notDetected
    
    // Plank requires N consecutive valid frames before starting,
    // and N consecutive invalid frames before stopping
    private var consecutiveValidFrames = 0
    private var consecutiveInvalidFrames = 0
    private let plankEntryFrames = 8   // ~0.5s at 15fps — must hold position before counting starts
    private let plankExitFrames  = 30  // ~2s at 15fps — tolerates gaps between valid detections
    
    // Lunge tracking: hysteresis on the front knee, like squats. Counts on
    // the front knee passing LungeDetector.downAngle, then needs both legs
    // nearly straight (standing, > lungeUpAngle) before the next rep. The old
    // version needed a 2s gap between reps (missing quick ones — 18 of 20),
    // treated unreadable frames as standing, and required the back leg to
    // stay almost straight, which a deep lunge doesn't.
    static let lungeUpAngle: Double = 145
    private var lastLungeDetection = false
    private var lungeIsDown = false
    private var lungeCycleMinAngle: Double = 180
    private var lastLungeCountTime: Date?
    private let lungeDebounceDuration: TimeInterval = 0.6
    private var lungeMissingFrames = 0
    
    // Sit-up tracking: hysteresis between an "up" and a "down" torso angle
    // (shoulder → hip → knee). Lying flat reads ~160–180°.
    /// Torso angle at or below which a rep counts.
    /// Was 115 — counted reps peaked at 107–114°, right on the edge, so a
    /// quicker, shorter sit-up could fall just short.
    static let situpUpAngle: Double = 120
    /// Torso angle above which you're back down and the next rep can count.
    /// Was 145 — on a quick rep the flat position is only on screen briefly,
    /// and one missed re-arm cost the next rep (a 7s gap in the log).
    static let situpDownAngle: Double = 135
    /// Starts as if a rep was just counted, so the first rep needs you to
    /// lie back first. Before, sitting up to get into position (or the
    /// orientation switch at the start) counted a rep straight away.
    private var situpIsUp = true
    private var situpCycleMinAngle: Double = 180
    /// Highest angle seen since the last count, to log a missed re-arm.
    private var situpCycleMaxAngle: Double = 0
    private var situpMissingFrames = 0
    private let situpMissingLogFrames = 30   // ~2s at 15fps
    private var lastCrunchCountTime: Date?
    private let crunchDebounceDuration: TimeInterval = 0.5
    
    // Pushup tracking: hysteresis on nose-to-wrist height, like sit-ups.
    // Counts on reaching the bottom (diff < PushupDetector.downThreshold),
    // then needs a clear return to the top before the next rep can count.
    /// Nose-to-wrist height above which you're back up and re-armed.
    static let pushupUpThreshold: Double = 0.14
    private var pushupIsDown = false
    private var pushupCycleMin: Double = .greatestFiniteMagnitude
    /// Highest nose-to-wrist height since the last rep — the top of this
    /// rep — used to judge depth relative to the person's own range.
    private var pushupCyclePeak: Double = 0

    // Squat tracking: hysteresis on knee angle. Counts on reaching the bottom
    // (< SquatDetector.downAngle), then needs you clearly standing again
    // (> squatUpAngle) before the next rep. The old version flipped on every
    // frame at 120°, so knee-angle jitter at the bottom counted extra reps
    // (25 for 20).
    static let squatUpAngle: Double = 155
    private var squatIsDown = false
    private var squatCycleMinAngle: Double = 180
    private var lastSquatCountTime: Date?
    private let squatDebounceDuration: TimeInterval = 0.6
    private var squatMissingFrames = 0
    /// Lowest shoulder-above-wrist height this rep, for the log.
    private var pushupCycleShoulderMin: Double = .greatestFiniteMagnitude
    /// Lowest point since the last rep counted, and the highest since —
    /// used to re-arm on a clear rise from the actual bottom.
    private var pushupDownMin: Double = .greatestFiniteMagnitude
    private var pushupDownMax: Double = 0
    private var pushupDownSince: Date?
    private var pushupLoggedStuck = false
    /// Consecutive unreadable frames, and why, for the debug log.
    private var pushupRejectedFrames = 0
    private var pushupRejectReasons: [String: Int] = [:]
    private var lastPushupCountTime: Date?
    private let pushupDebounceDuration: TimeInterval = 0.4
    
    func reset() {
        wasInPosition = false
        repCount = 0
        lastPublished = 0
        plankStartTime = nil
        plankTotalSeconds = 0
        plankAccumulatedSeconds = 0
        isInPlank = false
        lastLungeDetection = false
        lungeIsDown = false
        lungeCycleMinAngle = 180
        lastLungeCountTime = nil
        lungeMissingFrames = 0
        lastCrunchCountTime = nil
        situpIsUp = true
        situpCycleMinAngle = 180
        situpCycleMaxAngle = 0
        situpMissingFrames = 0
        pushupIsDown = false
        pushupCycleMin = .greatestFiniteMagnitude
        pushupCyclePeak = 0
        pushupDownMin = .greatestFiniteMagnitude
        pushupDownMax = 0
        pushupDownSince = nil
        pushupLoggedStuck = false
        pushupRejectedFrames = 0
        pushupRejectReasons = [:]
        lastPushupCountTime = nil
        squatIsDown = false
        squatCycleMinAngle = 180
        lastSquatCountTime = nil
        squatMissingFrames = 0
        consecutiveValidFrames = 0
        consecutiveInvalidFrames = 0
    }
    
    func process(observation: VNHumanBodyPoseObservation, exerciseType: String) -> Int {
        let detected: Bool?
        
        switch exerciseType.lowercased() {
        case "pushups", "push-ups":
            return processPushup(observation: observation)
        case "squats":
            return processSquat(observation: observation)
        case "sit-ups", "situps":
            return processCrunch(observation: observation)
        case "lunges":
            return processLunge(observation: observation)
        case "plank":
            return processPlank(observation: observation)
        default:
            detected = nil
        }
        
        guard let isInPosition = detected else { return repCount }
        
        // Standard rep counting (transition from not in position -> in position)
        if isInPosition && !wasInPosition {
            repCount += 1
            AudioServicesPlaySystemSound(1520) // Haptic feedback
        }
        wasInPosition = isInPosition
        
        return repCount
    }
    
    /// Depth needed to count, from this rep's top position. Bars, handles or
    /// dumbbells raise the wrists, so the nose can't drop as far below them.
    /// Logged reps on a bar/dumbbells bottomed at 0.12–0.15 from tops of
    /// 0.26–0.33, so a rep now counts once the nose has come down 45% of the
    /// way from the top to the wrists: a 0.30 top needs under 0.165. Floor
    /// reps (bottoms 0.02–0.10) are well inside that. Never stricter than the
    /// old 0.10, never looser than 0.18.
    static func pushupDownThreshold(peak: Double) -> Double {
        min(0.18, max(PushupDetector.downThreshold, peak * 0.55))
    }

    private func processPushup(observation: VNHumanBodyPoseObservation) -> Int {
        // A frame that can't be read keeps the current state. Before, it
        // counted as "up", so at speed the brief bottom of a rep — when your
        // face is close and detection dips — often never registered.
        guard let diff = PushupDetector.measure(observation: observation) else {
            // Log long stretches of unreadable frames (~2s at 30fps) with the
            // reasons, so reps that leave no trace can be explained.
            pushupRejectedFrames += 1
            let reason = PushupDetector.lastRejectReason ?? "unknown"
            let key = reason.components(separatedBy: " (").first ?? reason
            pushupRejectReasons[key, default: 0] += 1
            if pushupRejectedFrames == 60 {
                let summary = pushupRejectReasons.sorted { $0.value > $1.value }
                    .map { "\($0.key) ×\($0.value)" }.joined(separator: ", ")
                logSitup("PUSHUP unreadable ~2s — \(summary); last: \(reason)")
            }
            return repCount
        }
        pushupRejectedFrames = 0
        pushupRejectReasons = [:]

        let downThreshold = Self.pushupDownThreshold(peak: pushupCyclePeak)
        // Back at the top: clearly above where this rep counted.
        let upThreshold = max(Self.pushupUpThreshold, downThreshold + 0.05)
        // After a rep, also accept a clear 0.08 rise from the actual bottom,
        // so a lower top later in a set (tired arms) can still re-arm.
        let rearmThreshold = max(downThreshold + 0.02, min(upThreshold, pushupDownMin + 0.08))

        if !pushupIsDown {
            pushupCyclePeak = max(pushupCyclePeak, diff)
            pushupCycleMin = min(pushupCycleMin, diff)
            if let shoulder = PushupDetector.lastShoulderToWrist {
                pushupCycleShoulderMin = min(pushupCycleShoulderMin, shoulder)
            }

            let now = Date()
            let canCount = lastPushupCountTime == nil || now.timeIntervalSince(lastPushupCountTime!) > pushupDebounceDuration

            if diff < downThreshold && canCount {
                repCount += 1
                pushupIsDown = true
                lastPushupCountTime = now
                pushupDownMin = diff
                pushupDownMax = diff
                pushupDownSince = now
                pushupLoggedStuck = false
                AudioServicesPlaySystemSound(1520)
                logSitup("PUSHUP rep=\(repCount) noseToWrist=\(String(format: "%.2f", diff)) top=\(String(format: "%.2f", pushupCyclePeak)) needed<\(String(format: "%.2f", downThreshold)) shoulder=\(String(format: "%.2f", pushupCycleShoulderMin))")
                pushupCycleShoulderMin = .greatestFiniteMagnitude
            } else if diff > upThreshold && pushupCycleMin < upThreshold - 0.02 {
                // Went part-way down and came back up without counting. Log
                // how close it came so the depth rule can be tuned.
                logSitup("PUSHUP near-miss minNoseToWrist=\(String(format: "%.2f", pushupCycleMin)) top=\(String(format: "%.2f", pushupCyclePeak)) needed<\(String(format: "%.2f", downThreshold)) shoulder=\(String(format: "%.2f", pushupCycleShoulderMin))")
                pushupCycleMin = .greatestFiniteMagnitude
                pushupCycleShoulderMin = .greatestFiniteMagnitude
                pushupCyclePeak = diff
            }
        } else {
            pushupDownMin = min(pushupDownMin, diff)
            pushupDownMax = max(pushupDownMax, diff)
            if diff > rearmThreshold {
                pushupIsDown = false
                pushupCycleMin = .greatestFiniteMagnitude
                pushupCyclePeak = diff
            } else if !pushupLoggedStuck, let since = pushupDownSince, Date().timeIntervalSince(since) > 4 {
                // Still waiting to see the top of the last rep.
                pushupLoggedStuck = true
                logSitup("PUSHUP waiting for top >4s — highest since rep=\(String(format: "%.2f", pushupDownMax)) needed>\(String(format: "%.2f", rearmThreshold))")
            }
        }

        return repCount
    }
    
    private func processSquat(observation: VNHumanBodyPoseObservation) -> Int {
        // An unreadable frame keeps the current state.
        guard let angle = SquatDetector.measure(observation: observation) else {
            squatMissingFrames += 1
            if squatMissingFrames == 60 {
                logSitup("SQUAT legs not visible for ~2s — hips, knees and ankles all need to be in frame")
            }
            return repCount
        }
        squatMissingFrames = 0

        if !squatIsDown {
            squatCycleMinAngle = min(squatCycleMinAngle, angle)
            let now = Date()
            let canCount = lastSquatCountTime.map { now.timeIntervalSince($0) > squatDebounceDuration } ?? true

            if angle < SquatDetector.downAngle && canCount {
                repCount += 1
                squatIsDown = true
                lastSquatCountTime = now
                AudioServicesPlaySystemSound(1520)
                logSitup("SQUAT rep=\(repCount) knee=\(Int(angle))°")
            } else if angle > Self.squatUpAngle {
                if squatCycleMinAngle < Self.squatUpAngle - 15 {
                    logSitup("SQUAT near-miss minKnee=\(Int(squatCycleMinAngle))° needed<\(Int(SquatDetector.downAngle))°")
                }
                squatCycleMinAngle = 180
            }
        } else if angle > Self.squatUpAngle {
            squatIsDown = false
            squatCycleMinAngle = 180
        }

        return repCount
    }

    private func processCrunch(observation: VNHumanBodyPoseObservation) -> Int {
        guard let reading = SitupDetector.measure(observation: observation) else {
            // Body not visible this frame. Keep the current up/down state —
            // a dropped frame mid-rep shouldn't count or cancel anything.
            situpMissingFrames += 1
            if situpMissingFrames == situpMissingLogFrames {
                logSitup("SITUP no shoulder-hip-knee chain for ~2s — conf \(SitupDetector.jointSummary(observation: observation))")
            }
            return repCount
        }
        situpMissingFrames = 0
        let angle = reading.torsoAngle

        // Hysteresis: count once on reaching "up", then require a clear
        // return to "down" before the next rep can count. The old version
        // flipped state on every frame, so one noisy frame could cost a rep.
        if !situpIsUp {
            situpCycleMinAngle = min(situpCycleMinAngle, angle)

            let now = Date()
            let canCount = lastCrunchCountTime == nil || now.timeIntervalSince(lastCrunchCountTime!) > crunchDebounceDuration

            if angle < Self.situpUpAngle && canCount {
                repCount += 1
                situpIsUp = true
                situpCycleMaxAngle = angle
                lastCrunchCountTime = now
                AudioServicesPlaySystemSound(1520)
                logSitup("SITUP rep=\(repCount) angle=\(Int(angle)) side=\(reading.side) conf=\(String(format: "%.2f", reading.confidence))")
                print("🏋️ Sit-up counted! Total: \(repCount)")
            } else if angle > Self.situpDownAngle {
                // Back flat without counting. If they got part-way, record how
                // close they came so thresholds can be tuned from real data.
                if situpCycleMinAngle < Self.situpDownAngle - 10 {
                    logSitup("SITUP near-miss minAngle=\(Int(situpCycleMinAngle)) needed<\(Int(Self.situpUpAngle)) side=\(reading.side)")
                }
                situpCycleMinAngle = 180
            }
        } else if angle > Self.situpDownAngle {
            situpIsUp = false
            situpCycleMinAngle = 180
        } else {
            // Still waiting to see you lie back. If you lay back part-way and
            // are now sitting up again, that rep can't count — log how far
            // back you got so the down threshold can be tuned.
            let previousMax = situpCycleMaxAngle
            situpCycleMaxAngle = max(situpCycleMaxAngle, angle)
            if angle < Self.situpUpAngle && previousMax > Self.situpUpAngle + 10 {
                logSitup("SITUP missed re-arm maxAngle=\(Int(previousMax)) needed>\(Int(Self.situpDownAngle))")
                situpCycleMaxAngle = angle
            }
        }

        return repCount
    }

    func logSitup(_ message: String) {
        let defaults = UserDefaults(suiteName: "group.com.samring.texercise")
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
    
    private func processLunge(observation: VNHumanBodyPoseObservation) -> Int {
        // An unreadable frame keeps the current state.
        guard let reading = LungeDetector.measure(observation: observation) else {
            lungeMissingFrames += 1
            if lungeMissingFrames == 60 {
                logSitup("LUNGE legs not visible for ~2s — hips, knees and ankles all need to be in frame")
            }
            return repCount
        }
        lungeMissingFrames = 0
        let front = reading.frontKnee

        if !lungeIsDown {
            lungeCycleMinAngle = min(lungeCycleMinAngle, front)
            let now = Date()
            let canCount = lastLungeCountTime.map { now.timeIntervalSince($0) > lungeDebounceDuration } ?? true

            if front < LungeDetector.downAngle && canCount {
                repCount += 1
                lungeIsDown = true
                lastLungeCountTime = now
                AudioServicesPlaySystemSound(1520)
                logSitup("LUNGE rep=\(repCount) frontKnee=\(Int(front))° backKnee=\(Int(reading.backKnee))°")
            } else if front > Self.lungeUpAngle {
                if lungeCycleMinAngle < Self.lungeUpAngle - 15 {
                    logSitup("LUNGE near-miss minFrontKnee=\(Int(lungeCycleMinAngle))° needed<\(Int(LungeDetector.downAngle))°")
                }
                lungeCycleMinAngle = 180
            }
        } else if front > Self.lungeUpAngle {
            // Both knees nearly straight: standing again.
            lungeIsDown = false
            lungeCycleMinAngle = 180
        }

        return repCount
    }
    
    private func processPlank(observation: VNHumanBodyPoseObservation) -> Int {
        let result = PlankDetector.detectPlankWithFeedback(observation: observation)
        plankFeedback = result.feedback
        let isValidFrame = result.isPlank ?? false
        
        if isValidFrame {
            consecutiveValidFrames += 1
            consecutiveInvalidFrames = 0
        } else {
            consecutiveInvalidFrames += 1
            consecutiveValidFrames = 0
        }
        
        if !isInPlank {
            // Enter plank only after holding valid position for N frames
            if consecutiveValidFrames >= plankEntryFrames {
                plankStartTime = Date()
                isInPlank = true
                consecutiveValidFrames = 0
                AudioServicesPlaySystemSound(1520)
                print("🏋️ Plank started!")
            }
        } else {
            // Update timer while in plank
            if let startTime = plankStartTime {
                let elapsed = Date().timeIntervalSince(startTime)
                plankTotalSeconds = plankAccumulatedSeconds + Int(elapsed)
            }
            
            // Exit plank only after N consecutive invalid frames
            if consecutiveInvalidFrames >= plankExitFrames {
                if let startTime = plankStartTime {
                    let elapsed = Date().timeIntervalSince(startTime)
                    plankAccumulatedSeconds += Int(elapsed)
                    plankTotalSeconds = plankAccumulatedSeconds
                }
                isInPlank = false
                plankStartTime = nil
                consecutiveInvalidFrames = 0
                AudioServicesPlaySystemSound(1521)
                print("🏋️ Plank paused at \(plankTotalSeconds) seconds")
            }
        }
        
        return plankTotalSeconds
    }
}
