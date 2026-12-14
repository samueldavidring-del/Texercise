import Vision
import CoreGraphics
import Foundation

struct PushupDetector {
    
    /// Head-on detection (phone propped facing user in portrait).
    ///
    /// Requirements for a valid pushup frame:
    /// 1. Both shoulders visible and wide apart (confirms head-on, not side view)
    /// 2. Both wrists visible at roughly shoulder height (body is horizontal)
    /// 3. Down = nose Y is at or below wrist Y level
    /// 4. Up  = nose Y is clearly above wrist Y level
    ///
    /// Returns true when down, false when up, nil when the frame can't be read.
    static func detectPushup(observation: VNHumanBodyPoseObservation) -> Bool? {
        guard let noseToWristDiff = measure(observation: observation) else { return nil }
        return noseToWristDiff < downThreshold
    }

    /// Nose-to-wrist height below which you're at the bottom of a rep.
    static let downThreshold: Double = 0.10

    /// Minimum joint confidence. Was 0.4; at the bottom of a fast rep your
    /// face is close to the camera and confidence dips, so 0.4 threw away
    /// exactly the frames that show the rep.
    static let minConfidence: Float = 0.3

    /// Nose height above the wrists (normalised, + = nose higher), or nil
    /// when this frame doesn't show a head-on push-up position.
    /// Shoulder height above the wrists in the last frame measure() accepted.
    /// Logged alongside each rep to see whether it tells full-depth reps on
    /// bars/dumbbells apart from shallow floor reps better than the nose does.
    /// Only touched from the camera queue.
    private(set) static var lastShoulderToWrist: Double?

    /// Why the last frame was rejected (nil when it was accepted), for the
    /// debug log. Only touched from the camera queue.
    private(set) static var lastRejectReason: String?

    static func measure(observation: VNHumanBodyPoseObservation) -> Double? {
        lastRejectReason = nil
        guard let points = try? observation.recognizedPoints(.all) else {
            lastRejectReason = "no points"
            return nil
        }
        
        guard let leftShoulder  = getPoint(points, .leftShoulder,  minConfidence: minConfidence),
              let rightShoulder = getPoint(points, .rightShoulder, minConfidence: minConfidence),
              let leftWrist     = getPoint(points, .leftWrist,     minConfidence: minConfidence),
              let rightWrist    = getPoint(points, .rightWrist,    minConfidence: minConfidence),
              let nose          = getPoint(points, .nose,          minConfidence: minConfidence) else {
            lastRejectReason = "joint not visible"
            return nil
        }
        
        // 1. Shoulders must be wide — confirms head-on view
        let shoulderWidth = abs(Double(leftShoulder.x) - Double(rightShoulder.x))
        guard shoulderWidth > 0.30 else {
            lastRejectReason = "shoulders too narrow (\(String(format: "%.2f", shoulderWidth)))"
            return nil
        }
        
        let shoulderCenterY = (Double(leftShoulder.y) + Double(rightShoulder.y)) / 2
        let wristCenterY    = (Double(leftWrist.y)    + Double(rightWrist.y))    / 2
        let noseY           = Double(nose.y)
        
        // 2. Wrists must be close to shoulder height — confirms body is horizontal.
        // If shoulders are much higher than wrists, user is upright (not in pushup).
        // Was 0.25, but with arms straight on a bar or dumbbells the top of a
        // rep can exceed that, so the top was never seen and the next rep
        // couldn't count. Standing up is still ruled out by the nose, which
        // can't get near wrist level.
        let shoulderWristDiff = shoulderCenterY - wristCenterY
        guard shoulderWristDiff < 0.35 else {
            lastRejectReason = "shoulders far above wrists (\(String(format: "%.2f", shoulderWristDiff)))"
            return nil
        }
        
        // 3. Wrists must be in the lower portion of the frame (rules out arms raised while standing)
        guard wristCenterY < 0.65 else {
            lastRejectReason = "wrists high in frame (\(String(format: "%.2f", wristCenterY)))"
            return nil
        }
        
        lastShoulderToWrist = shoulderWristDiff

        // 4. Down = nose at or below wrist level (diff < downThreshold)
        //    Up   = nose clearly above wrists
        return noseY - wristCenterY
    }
    
    private static func getPoint(_ points: [VNHumanBodyPoseObservation.JointName: VNRecognizedPoint],
                                 _ joint: VNHumanBodyPoseObservation.JointName,
                                 minConfidence: Float = 0.4) -> CGPoint? {
        guard let point = points[joint], point.confidence > minConfidence else { return nil }
        return CGPoint(x: point.location.x, y: point.location.y)
    }
}
