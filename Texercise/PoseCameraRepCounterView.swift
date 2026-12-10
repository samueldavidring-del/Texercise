import SwiftUI
import AVFoundation
import Vision

struct PoseCameraRepCounterView: UIViewControllerRepresentable {
    let exerciseType: String
    @Binding var isRunning: Bool
    @Binding var reps: Int
    @Binding var currentPose: PoseFrame?
    var onPlankFeedbackUpdate: ((PlankFormFeedback) -> Void)? = nil

    func makeUIViewController(context: Context) -> PoseCameraRepCounterController {
        let vc = PoseCameraRepCounterController()
        vc.onRepCount = { count in
            DispatchQueue.main.async { self.reps = count }
        }
        // The controller already calls this on the main thread.
        vc.onPoseUpdate = { frame in
            self.currentPose = frame
        }
        vc.onPlankFeedback = { feedback in
            DispatchQueue.main.async { self.onPlankFeedbackUpdate?(feedback) }
        }
        vc.exerciseType = exerciseType
        return vc
    }

    func updateUIViewController(_ uiViewController: PoseCameraRepCounterController, context: Context) {
        if uiViewController.exerciseType != exerciseType {
            uiViewController.exerciseType = exerciseType
            uiViewController.repCounter.reset()
        }
        uiViewController.shouldProcess = isRunning
    }
}

final class PoseCameraRepCounterController: UIViewController, AVCaptureVideoDataOutputSampleBufferDelegate {

    var onRepCount: ((Int) -> Void)?
    /// Called on the main thread with joints already converted into this
    /// view's on-screen coordinates, ready for PoseOverlayView to draw.
    var onPoseUpdate: ((PoseFrame?) -> Void)?
    var onPlankFeedback: ((PlankFormFeedback) -> Void)?
    var exerciseType: String = "Pushups"
    var shouldProcess: Bool = false

    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "pose.camera.queue", qos: .userInitiated)
    private var previewLayer: AVCaptureVideoPreviewLayer?
    let repCounter = PoseRepCounter()
    private let request = VNDetectHumanBodyPoseRequest()
    var cachedIsLandscape: Bool = false

    /// Rotation applied to the frames Vision analyses. Fixed so Vision
    /// always gets a portrait buffer; the overlay maths reads it from here.
    private let outputRotationAngle: CGFloat = 90

    /// Last overlay geometry written to the debug log (main thread only),
    /// so it's logged once per change instead of every frame.
    private var lastOverlayGeometryLog: String?

    /// Frames analysed since the last frame-rate log (camera queue only).
    private var analysedFrameCount = 0
    private var frameRateWindowStart: Date?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configureSession()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        let isLandscape = view.bounds.width > view.bounds.height
        if isLandscape != cachedIsLandscape {
            cachedIsLandscape = isLandscape
            updatePreviewRotation()
        }
    }

    /// Only rotates the preview layer for display.
    /// Output connection stays fixed at 90° so Vision always gets a
    /// consistently portrait-oriented pixel buffer regardless of device orientation.
    func updatePreviewRotation() {
        previewLayer?.connection?.videoRotationAngle = cachedIsLandscape ? 180 : 90
    }

    func updateVideoRotation() { updatePreviewRotation() }

    deinit {
        session.stopRunning()
        print("🛑 Camera session stopped")
    }

    private func configureSession() {
        session.beginConfiguration()
        // 720p is plenty for Vision's body pose model (it scales frames down
        // internally) and is less work per frame than .high (1080p), which
        // leaves more room to keep up with fast reps.
        session.sessionPreset = session.canSetSessionPreset(.hd1280x720) ? .hd1280x720 : .high

        guard
            let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
            let input = try? AVCaptureDeviceInput(device: device),
            session.canAddInput(input)
        else {
            print("❌ Failed to configure camera")
            session.commitConfiguration()
            return
        }

        session.addInput(input)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: queue)
        output.alwaysDiscardsLateVideoFrames = true

        guard session.canAddOutput(output) else {
            print("❌ Failed to add output")
            session.commitConfiguration()
            return
        }
        session.addOutput(output)

        // Fix output at 90° always — Vision receives portrait pixel buffer consistently
        if let conn = output.connection(with: .video) {
            conn.videoRotationAngle = outputRotationAngle
        }

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview

        session.commitConfiguration()
        print("✅ Camera session configured")
        
        DispatchQueue.global(qos: .userInitiated).async {
            self.session.startRunning()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard shouldProcess else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        logFrameRateIfDue()

        guard let detection = detectPose(in: pixelBuffer) else { return }
        let (obs, visionOrientation) = detection

        // Work out the joints in buffer space here on the camera queue, then
        // finish the conversion to screen space on the main thread, where
        // the preview layer's size and rotation can be read safely.
        let bufferJoints = Self.bufferJoints(from: obs, visionOrientation: visionOrientation)
        let bufferSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer),
                                height: CVPixelBufferGetHeight(pixelBuffer))
        let outputMirrored = connection.isVideoMirrored
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let frame = self.displayFrame(bufferJoints: bufferJoints,
                                          bufferSize: bufferSize,
                                          outputMirrored: outputMirrored)
            self.onPoseUpdate?(frame)
        }
        let count = repCounter.process(observation: obs, exerciseType: exerciseType)
        let isPlank = exerciseType.lowercased() == "plank"
        if isPlank || count != repCounter.lastPublished {
            repCounter.lastPublished = count
            onRepCount?(count)
        }
        onPlankFeedback?(repCounter.plankFeedback)
    }

    // MARK: - Pose detection

    private var isSitups: Bool {
        let t = exerciseType.lowercased()
        return t.contains("sit-up") || t.contains("situp")
    }

    /// Which way up to hand the frame to Vision for sit-ups. Remembered
    /// between frames so the second attempt is rarely needed.
    private var situpOrientation: CGImagePropertyOrientation = .up
    private var lastOrientationLog: Date = .distantPast

    /// The output connection is fixed at 90°, so Vision always gets a
    /// portrait buffer (.up). For sit-ups the phone is in landscape, so you
    /// appear rotated in that buffer — and depending on which way your head
    /// points and which way the phone is turned, you can appear UPSIDE DOWN.
    /// Vision's body pose model barely finds joints on upside-down people,
    /// which is what the debug log showed (repeated "no chain" lines). So for
    /// sit-ups, if the current orientation can't find a shoulder-hip-knee
    /// chain, try the frame rotated 180° and keep whichever works.
    ///
    /// Returns the orientation Vision was given too: Vision's coordinates
    /// are relative to that orientation, so the overlay needs it to draw
    /// the skeleton the right way up.
    private func detectPose(in pixelBuffer: CVPixelBuffer) -> (VNHumanBodyPoseObservation, CGImagePropertyOrientation)? {
        guard isSitups else {
            guard let obs = performPose(pixelBuffer, orientation: .up) else { return nil }
            return (obs, .up)
        }

        let primary = situpOrientation
        let alternate: CGImagePropertyOrientation = (primary == .up) ? .down : .up

        let first = performPose(pixelBuffer, orientation: primary)
        if let first, SitupDetector.measure(observation: first) != nil {
            return (first, primary)
        }

        let second = performPose(pixelBuffer, orientation: alternate)
        if let second, SitupDetector.measure(observation: second) != nil {
            situpOrientation = alternate
            if Date().timeIntervalSince(lastOrientationLog) > 5 {
                lastOrientationLog = Date()
                repCounter.logSitup("SITUP switched Vision orientation to \(alternate == .up ? "up" : "down (180°)")")
            }
            return (second, alternate)
        }

        // Neither found a chain — return whatever was seen so the overlay
        // and the "no chain" logging still work.
        if let first { return (first, primary) }
        if let second { return (second, alternate) }
        return nil
    }

    private func performPose(_ pixelBuffer: CVPixelBuffer,
                             orientation: CGImagePropertyOrientation) -> VNHumanBodyPoseObservation? {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])
        do {
            try handler.perform([request])
            return request.results?.first as? VNHumanBodyPoseObservation
        } catch {
            return nil
        }
    }

    // MARK: - Overlay geometry

    /// Vision's points are normalised (0–1) with the origin at the BOTTOM-left
    /// of the image *as oriented for Vision*. Convert them to the buffer as
    /// delivered by the camera, with the origin at the TOP-left.
    private static func bufferJoints(from observation: VNHumanBodyPoseObservation,
                                     visionOrientation: CGImagePropertyOrientation)
        -> [VNHumanBodyPoseObservation.JointName: PoseFrame.Joint] {
        guard let points = try? observation.recognizedPoints(.all) else { return [:] }
        var result: [VNHumanBodyPoseObservation.JointName: PoseFrame.Joint] = [:]
        for (name, point) in points {
            let x = CGFloat(point.x)
            let y = CGFloat(point.y)
            let bufferPoint: CGPoint
            switch visionOrientation {
            case .down:
                // Vision saw the frame turned 180°, so undo that turn.
                bufferPoint = CGPoint(x: 1 - x, y: y)
            default:
                bufferPoint = CGPoint(x: x, y: 1 - y)
            }
            result[name] = PoseFrame.Joint(point: bufferPoint, confidence: point.confidence)
        }
        return result
    }

    /// Maps buffer-space joints onto the preview exactly as the video is shown:
    /// 1. undo any mirroring on the analysed buffer,
    /// 2. rotate by the difference between the preview's rotation and the
    ///    buffer's (0° in portrait, 90° in landscape),
    /// 3. mirror if the preview is mirrored (front camera),
    /// 4. apply the preview's aspect-fill scale and crop.
    /// Because it reads the preview's own rotation and mirroring, the skeleton
    /// follows the video whichever way the phone is turned.
    private func displayFrame(bufferJoints: [VNHumanBodyPoseObservation.JointName: PoseFrame.Joint],
                              bufferSize: CGSize,
                              outputMirrored: Bool) -> PoseFrame? {
        guard let preview = previewLayer, let previewConnection = preview.connection else { return nil }
        let layerSize = preview.bounds.size
        guard layerSize.width > 0, layerSize.height > 0,
              bufferSize.width > 0, bufferSize.height > 0 else { return nil }

        var delta = Int((previewConnection.videoRotationAngle - outputRotationAngle).rounded()) % 360
        if delta < 0 { delta += 360 }
        let previewMirrored = previewConnection.isVideoMirrored

        let imageSize = (delta == 90 || delta == 270)
            ? CGSize(width: bufferSize.height, height: bufferSize.width)
            : bufferSize
        let scale = max(layerSize.width / imageSize.width, layerSize.height / imageSize.height)
        let drawnWidth = imageSize.width * scale
        let drawnHeight = imageSize.height * scale
        let offsetX = (layerSize.width - drawnWidth) / 2
        let offsetY = (layerSize.height - drawnHeight) / 2

        logOverlayGeometryIfChanged(delta: delta, outputMirrored: outputMirrored,
                                    previewMirrored: previewMirrored,
                                    bufferSize: bufferSize, layerSize: layerSize)

        var joints: [VNHumanBodyPoseObservation.JointName: PoseFrame.Joint] = [:]
        for (name, joint) in bufferJoints {
            var p = joint.point
            if outputMirrored { p.x = 1 - p.x }
            p = Self.rotateClockwise(p, degrees: delta)
            if previewMirrored { p.x = 1 - p.x }
            let screenPoint = CGPoint(x: offsetX + p.x * drawnWidth,
                                      y: offsetY + p.y * drawnHeight)
            joints[name] = PoseFrame.Joint(point: screenPoint, confidence: joint.confidence)
        }
        return PoseFrame(joints: joints)
    }

    /// Rotates a normalised top-left-origin point the way the capture
    /// connection rotates the picture (clockwise).
    private static func rotateClockwise(_ p: CGPoint, degrees: Int) -> CGPoint {
        switch degrees {
        case 90:  return CGPoint(x: 1 - p.y, y: p.x)
        case 180: return CGPoint(x: 1 - p.x, y: 1 - p.y)
        case 270: return CGPoint(x: p.y, y: 1 - p.x)
        default:  return p
        }
    }

    /// Logs how many frames per second are being analysed, every 10s while
    /// counting, so we can see whether processing keeps up with fast reps.
    private func logFrameRateIfDue() {
        let now = Date()
        guard let start = frameRateWindowStart else {
            frameRateWindowStart = now
            analysedFrameCount = 0
            return
        }
        analysedFrameCount += 1
        let elapsed = now.timeIntervalSince(start)
        guard elapsed >= 10 else { return }
        let fps = Double(analysedFrameCount) / elapsed
        repCounter.logSitup("POSE \(exerciseType) analysing \(String(format: "%.1f", fps)) frames/sec")
        frameRateWindowStart = now
        analysedFrameCount = 0
    }

    private func logOverlayGeometryIfChanged(delta: Int, outputMirrored: Bool, previewMirrored: Bool,
                                             bufferSize: CGSize, layerSize: CGSize) {
        let line = "OVERLAY geometry: buffer \(Int(bufferSize.width))x\(Int(bufferSize.height)) "
            + "mirrored=\(outputMirrored), preview \(Int(layerSize.width))x\(Int(layerSize.height)) "
            + "mirrored=\(previewMirrored), extra rotation \(delta)°"
        guard line != lastOverlayGeometryLog else { return }
        lastOverlayGeometryLog = line
        repCounter.logSitup(line)
    }
}
