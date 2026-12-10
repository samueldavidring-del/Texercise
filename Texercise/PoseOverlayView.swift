import SwiftUI
import Vision

/// One frame of detected joints, already converted into the camera
/// preview's on-screen coordinates (points, origin top-left) by
/// PoseCameraRepCounterController, so the overlay just draws them.
struct PoseFrame {
    struct Joint {
        let point: CGPoint
        let confidence: Float
    }

    let joints: [VNHumanBodyPoseObservation.JointName: Joint]
}

struct PoseOverlayView: View {
    let frame: PoseFrame?

    private static let minimumConfidence: Float = 0.2

    // Skeleton connections
    private static let connections: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName)] = [
        // Head to shoulders
        (.nose, .neck),
        (.neck, .leftShoulder),
        (.neck, .rightShoulder),

        // Left arm
        (.leftShoulder, .leftElbow),
        (.leftElbow, .leftWrist),

        // Right arm
        (.rightShoulder, .rightElbow),
        (.rightElbow, .rightWrist),

        // Torso
        (.leftShoulder, .leftHip),
        (.rightShoulder, .rightHip),
        (.leftHip, .rightHip),

        // Left leg
        (.leftHip, .leftKnee),
        (.leftKnee, .leftAnkle),

        // Right leg
        (.rightHip, .rightKnee),
        (.rightKnee, .rightAnkle)
    ]

    var body: some View {
        Canvas { context, _ in
            guard let joints = frame?.joints else { return }

            // Draw connections
            for (start, end) in Self.connections {
                guard let startJoint = joints[start],
                      let endJoint = joints[end],
                      startJoint.confidence > Self.minimumConfidence,
                      endJoint.confidence > Self.minimumConfidence else {
                    continue
                }

                var path = Path()
                path.move(to: startJoint.point)
                path.addLine(to: endJoint.point)

                context.stroke(path, with: .color(.green), lineWidth: 3)
            }

            // Draw joints
            for (_, joint) in joints {
                guard joint.confidence > Self.minimumConfidence else { continue }
                let pos = joint.point
                context.fill(
                    Circle().path(in: CGRect(x: pos.x - 5, y: pos.y - 5, width: 10, height: 10)),
                    with: .color(.white)
                )
            }
        }
        .allowsHitTesting(false)
    }
}
