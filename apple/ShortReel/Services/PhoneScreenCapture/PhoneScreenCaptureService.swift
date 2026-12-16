import AVFoundation
import CoreImage
import CoreMedia
import CoreMediaIO
import Foundation
import Observation
import os

@Observable @MainActor
final class PhoneScreenCaptureService {
    private(set) var sources: [PhoneScreenSource] = []
    private(set) var selectedSourceID: String?
    private(set) var latestFrame: PhoneScreenPreview?
    private(set) var isRunning = false
    private(set) var isStarting = false
    private(set) var errorMessage: String?
    private(set) var authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)

    @ObservationIgnored private let engine = PhoneScreenCaptureEngine()
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored var onInterruption: (@MainActor (String) -> Void)?
    var streamID: UUID { generation }
    @ObservationIgnored private let modelFrames = PhoneModelFrameScheduler()
    @ObservationIgnored private var watchedFrame: UUID?
    @ObservationIgnored private var motion: PhoneMotionGuard?
    @ObservationIgnored private var allowedDuringMotion: PhonePromptAction?
    @ObservationIgnored private var sceneWatch: (@MainActor () -> Void)?
    var requiresMotionCheck: Bool { motion?.hasMotion == true }

    func setAgentActive(_ active: Bool) {
        engine.setAgentActive(active)
        modelFrames.reset(sourceID: active ? selectedSourceID : nil)
        if !active { unwatch() }
    }

    func watch(_ frame: PhoneScreenFrame, invalidate: @escaping @MainActor () -> Void) {
        watchedFrame = frame.id
        motion = PhoneMotionGuard(frame: frame)
        allowedDuringMotion = nil
        sceneWatch = invalidate
        if let latestFrame, latestFrame.capturedAt > frame.capturedAt { inspect(latestFrame) }
    }

    private func inspect(_ preview: PhoneScreenPreview) {
        guard let invalidate = sceneWatch else { return }
        if motion?.observe(sourceID: preview.sourceID, image: preview.cgImage,
                           capturedAt: preview.capturedAt, pixels: preview.pixels) != true {
            unwatch()
            invalidate()
        }
    }

    func unwatch() {
        sceneWatch = nil
        watchedFrame = nil
        motion = nil
        allowedDuringMotion = nil
    }

    func permitsMotion(_ frame: PhoneScreenFrame, _ action: PhonePromptAction) -> Bool {
        guard requiresMotionCheck, isCurrent(frame, action, allowingMotion: true) else { return false }
        allowedDuringMotion = action
        return true
    }

    func targetIsCurrent(_ frame: PhoneScreenFrame, _ action: PhonePromptAction) -> Bool {
        // Newly detected motion after the runner's semantic check must veto
        // dispatch unless this action was explicitly cleared for moving media.
        isCurrent(frame, action, allowingMotion: allowedDuringMotion == action)
    }

    /// Called on the main actor just before a verified automatic advance.
    /// OCR may have taken several video frames. Compare the player on the
    /// newest preview instead of starting a new motion history after OCR.
    func playerIsCurrent(_ frame: PhoneScreenFrame) -> Bool {
        guard isRunning, selectedSourceID == frame.sourceID, let latestFrame else { return false }
        return latestFrame.continuesPlayer(frame)
    }

    private func isCurrent(_ frame: PhoneScreenFrame, _ action: PhonePromptAction, allowingMotion: Bool) -> Bool {
        guard watchedFrame == frame.id, let latestFrame, latestFrame.sourceID == frame.sourceID,
              latestFrame.capturedAt >= frame.capturedAt,
              (-0.1...1.5).contains(Date().timeIntervalSince(latestFrame.capturedAt)) else { return false }
        if requiresMotionCheck {
            guard allowingMotion, motion?.allows(frame: frame, action: action,
                  latestAt: latestFrame.capturedAt, advancingVideo: action == .swipe(.up)) == true else { return false }
        }
        return PhoneScreenComparison.targetMatches(frame.cgImage, latestFrame.cgImage, action)
    }

    private func endObservation() {
        let invalidate = sceneWatch
        setAgentActive(false)
        invalidate?()
    }

    @ObservationIgnored private var waiting: [UUID: FrameWaiter] = [:]

    private struct FrameWaiter {
        let after: Date
        let sourceID: String
        let continuation: CheckedContinuation<PhoneScreenPreview, Error>
        let timeout: Task<Void, Never>
    }

    init() {
        // A busy main thread should drop old previews instead of queuing full images
        // for every connected phone. A failure ends that generation's delivery.
        let (events, continuation) = AsyncStream.makeStream(
            of: PhoneScreenCaptureEngine.Event.self, bufferingPolicy: .bufferingNewest(1))
        engine.setEventHandler { event in continuation.yield(event) }
        eventTask = Task { [weak self] in
            for await event in events { self?.receive(event) }
        }
    }

    deinit {
        eventTask?.cancel()
        engine.shutdown()
    }

    static func discoverSources() async throws -> [PhoneScreenSource] {
        try await PhoneScreenCaptureEngine.sources()
    }

    func refresh() async throws {
        do {
            await updateSources(try await Self.discoverSources())
        } catch {
            errorMessage = error.localizedDescription
            throw error
        }
    }

    func updateSources(_ inventory: [PhoneScreenSource]) async {
        authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if sources != inventory { sources = inventory }
        if let selectedSourceID, !sources.contains(where: { $0.id == selectedSourceID }), isRunning {
            await stop()
            errorMessage = PhoneScreenCaptureError.sourceUnavailable.localizedDescription
        }
    }

    func requestCameraAuthorization() async -> Bool {
        authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if authorizationStatus == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
            authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
        }
        return authorizationStatus == .authorized
    }

    func start(sourceID: String) async throws {
        guard !isStarting else { throw PhoneScreenCaptureError.runtime("Screen connection is already in progress.") }
        if isRunning, selectedSourceID == sourceID { return }
        isStarting = true
        defer { isStarting = false }
        await stop()
        try Task.checkCancellation()
        let requestedGeneration = UUID()
        generation = requestedGeneration
        let authorized = await requestCameraAuthorization()
        try Task.checkCancellation()
        guard generation == requestedGeneration else { throw CancellationError() }
        guard authorized else {
            errorMessage = PhoneScreenCaptureError.permissionDenied.localizedDescription
            throw PhoneScreenCaptureError.permissionDenied
        }
        selectedSourceID = sourceID
        errorMessage = nil
        do {
            let firstFrameAfter = Date()
            try await engine.start(sourceID: sourceID, generation: requestedGeneration)
            try Task.checkCancellation()
            guard generation == requestedGeneration else { throw CancellationError() }
            _ = try await waitForFrame(sourceID: sourceID, after: firstFrameAfter)
            try Task.checkCancellation()
            guard generation == requestedGeneration else { throw CancellationError() }
            isRunning = true
        } catch {
            if generation == requestedGeneration {
                await stop()
                if !(error is CancellationError) { errorMessage = error.localizedDescription }
            }
            throw error
        }
    }

    func stop() async {
        generation = UUID()
        isRunning = false
        endObservation()
        latestFrame = nil
        finishWaiters(throwing: PhoneScreenCaptureError.notRunning)
        await engine.stop()
    }

    /// Direct input needs the next live sample, without waiting for an animation to settle or encoding a JPEG.
    func preview(after barrier: Date) async throws -> PhoneScreenPreview {
        try Task.checkCancellation()
        guard isRunning, let selectedSourceID else { throw PhoneScreenCaptureError.notRunning }
        return try await waitForFrame(sourceID: selectedSourceID, after: barrier)
    }

    func capture(after: Date? = nil, settlingFrom before: PhoneScreenFrame? = nil) async throws -> PhoneScreenFrame {
        try Task.checkCancellation()
        guard isRunning, let selectedSourceID else { throw PhoneScreenCaptureError.notRunning }
        let requestedGeneration = generation
        let barrier = after ?? Date()
        var preview = try await waitForFrame(sourceID: selectedSourceID, after: barrier)
        if let before {
            guard before.sourceID == selectedSourceID else { throw PhoneScreenCaptureError.sourceChanged }
            var pacing = PhoneFramePacing(before: before.cgImage)
            let end = barrier.addingTimeInterval(PhoneFramePacing.limit)
            while !pacing.ready(preview.cgImage, elapsed: preview.capturedAt.timeIntervalSince(barrier),
                                pixels: preview.pixels) {
                let remaining = end.timeIntervalSinceNow
                guard remaining > 0 else { break }
                do {
                    preview = try await waitForFrame(sourceID: selectedSourceID, after: preview.capturedAt,
                        timeout: .seconds(min(remaining, PhoneFramePacing.limit)))
                } catch PhoneScreenCaptureError.frameTimedOut {
                    // A static display may stop producing frames. We already have a fresh one.
                    break
                }
            }
        }
        try Task.checkCancellation()
        guard generation == requestedGeneration, self.selectedSourceID == preview.sourceID else {
            throw PhoneScreenCaptureError.sourceChanged
        }
        let frame = await modelFrames.frame(for: preview)
        try Task.checkCancellation()
        guard isRunning, generation == requestedGeneration, self.selectedSourceID == preview.sourceID else {
            throw PhoneScreenCaptureError.sourceChanged
        }
        guard let frame else { throw PhoneScreenCaptureError.runtime("Could not encode the phone screen.") }
        return frame
    }

    private func waitForFrame(sourceID: String, after barrier: Date, timeout budget: Duration = .seconds(8)) async throws -> PhoneScreenPreview {
        if let latestFrame, latestFrame.sourceID == sourceID, latestFrame.capturedAt > barrier {
            return latestFrame
        }
        let waiterID = UUID()
        let requestedGeneration = generation
        let sample: PhoneScreenPreview = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let timeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: budget) } catch { return }
                    self?.finishWaiter(waiterID, throwing: PhoneScreenCaptureError.frameTimedOut)
                }
                waiting[waiterID] = FrameWaiter(after: barrier, sourceID: sourceID,
                    continuation: continuation, timeout: timeout)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishWaiter(waiterID, throwing: CancellationError()) }
        }
        try Task.checkCancellation()
        guard generation == requestedGeneration, selectedSourceID == sourceID else {
            throw PhoneScreenCaptureError.sourceChanged
        }
        // While this continuation was waiting for the main actor, another
        // sample may have arrived. Apply settling to the freshest one.
        if let latestFrame, latestFrame.sourceID == sourceID, latestFrame.capturedAt > sample.capturedAt {
            return latestFrame
        }
        return sample
    }

    private func receive(_ event: PhoneScreenCaptureEngine.Event) {
        switch event {
        case .frame(let frame, let eventGeneration):
            guard eventGeneration == generation, frame.sourceID == selectedSourceID else { return }
            if let latestFrame, frame.capturedAt <= latestFrame.capturedAt { return }
            latestFrame = frame
            inspect(frame)
            modelFrames.observe(frame)
            let ready = waiting.filter { _, waiter in
                waiter.sourceID == frame.sourceID && frame.capturedAt > waiter.after
            }.map(\.key)
            for id in ready {
                guard let waiter = waiting.removeValue(forKey: id) else { continue }
                waiter.timeout.cancel()
                waiter.continuation.resume(returning: frame)
            }
        case .failed(let message, let eventGeneration):
            guard eventGeneration == generation else { return }
            let interruptedSource = isRunning ? selectedSourceID : nil
            generation = UUID()
            isRunning = false
            endObservation()
            latestFrame = nil
            errorMessage = message
            finishWaiters(throwing: PhoneScreenCaptureError.runtime(message))
            if let interruptedSource { onInterruption?(interruptedSource) }
        }
    }

    private func finishWaiter(_ id: UUID, throwing error: Error) {
        guard let waiter = waiting.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume(throwing: error)
    }

    private func finishWaiters(throwing error: Error) {
        for id in Array(waiting.keys) { finishWaiter(id, throwing: error) }
    }
}

private final class PhoneScreenCaptureEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum Event: Sendable {
        case frame(PhoneScreenPreview, UUID)
        case failed(String, UUID)
    }

    private let queue = DispatchQueue(label: "com.joeblau.shortreel.phone-screen", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let logger = Logger(subsystem: "com.joeblau.shortreel", category: "PhoneScreen")
    private var session: AVCaptureSession?
    private var output: AVCaptureVideoDataOutput?
    private var sourceID: String?
    private var generation = UUID()
    private var lastEncodedHostTime = -Double.infinity
    private var agentActive = false
    private var previewInterval: TimeInterval { agentActive ? 1.0 / 30.0 : 1.0 / 10.0 }

    func setAgentActive(_ active: Bool) {
        queue.async { [self] in agentActive = active }
    }
    private var eventHandler: (@Sendable (Event) -> Void)?
    private var sessionObservers: [NSObjectProtocol] = []
    private var discoveryObservers: [NSObjectProtocol] = []
    private var sampleCount = 0
    private var frameCount = 0
    private var loggedRejections = Set<String>()

    func setEventHandler(_ handler: @escaping @Sendable (Event) -> Void) {
        queue.async { [self] in
            eventHandler = handler
            for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
                discoveryObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    guard let self else { return }
                    self.queue.async { [self] in
                        if let sourceID, AVCaptureDevice(uniqueID: sourceID)?.isConnected != true {
                            eventHandler?(.failed(PhoneScreenCaptureError.sourceUnavailable.localizedDescription, generation))
                            stopOnQueue()
                        }
                    }
                })
            }
        }
    }

    @concurrent static func sources() async throws -> [PhoneScreenSource] {
        try enableScreenDevices()
        return screenDevices().map {
            PhoneScreenSource(id: $0.uniqueID, name: $0.localizedName, deviceUniqueID: $0.uniqueID)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func start(sourceID requestedSourceID: String, generation requestedGeneration: UUID) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    stopOnQueue()
                    try Self.enableScreenDevices()
                    guard let device = AVCaptureDevice(uniqueID: requestedSourceID), device.isConnected,
                          Self.isScreenDevice(device) else {
                        throw PhoneScreenCaptureError.sourceUnavailable
                    }
                    let captureSession = AVCaptureSession()
                    captureSession.beginConfiguration()
                    if captureSession.canSetSessionPreset(.high) { captureSession.sessionPreset = .high }
                    let input = try AVCaptureDeviceInput(device: device)
                    guard captureSession.canAddInput(input) else { throw PhoneScreenCaptureError.cannotAddInput }
                    captureSession.addInput(input)
                    let videoOutput = AVCaptureVideoDataOutput()
                    videoOutput.alwaysDiscardsLateVideoFrames = true
                    videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                    guard captureSession.canAddOutput(videoOutput) else { throw PhoneScreenCaptureError.cannotAddOutput }
                    captureSession.addOutput(videoOutput)
                    videoOutput.setSampleBufferDelegate(self, queue: queue)
                    captureSession.commitConfiguration()
                    session = captureSession
                    output = videoOutput
                    sourceID = requestedSourceID
                    generation = requestedGeneration
                    lastEncodedHostTime = -Double.infinity
                    sampleCount = 0
                    frameCount = 0
                    loggedRejections.removeAll()
                    observeSession(captureSession)
                    captureSession.startRunning()
                    guard captureSession.isRunning else { throw PhoneScreenCaptureError.cannotAddInput }
                    logger.info("Phone screen graph started; video connection active=\(videoOutput.connection(with: .video)?.isActive == true), clock available=\(captureSession.synchronizationClock != nil)")
                    continuation.resume()
                } catch {
                    stopOnQueue()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                stopOnQueue()
                continuation.resume()
            }
        }
    }

    func shutdown() {
        queue.async { [self] in
            stopOnQueue()
            for observer in discoveryObservers { NotificationCenter.default.removeObserver(observer) }
            discoveryObservers.removeAll()
            eventHandler = nil
        }
    }

    private func stopOnQueue() {
        if session != nil {
            logger.info("Phone screen stopping after \(self.sampleCount) sample callbacks and \(self.frameCount) rendered frames")
        }
        output?.setSampleBufferDelegate(nil, queue: nil)
        for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
        sessionObservers.removeAll()
        session?.stopRunning()
        output = nil
        session = nil
        sourceID = nil
    }

    private func observeSession(_ captureSession: AVCaptureSession) {
        let observedGeneration = generation
        sessionObservers.append(NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
            object: captureSession, queue: nil) { [weak self] notification in
                let message = (notification.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription
                    ?? "macOS stopped delivering phone screen frames."
                guard let self else { return }
                self.queue.async { [self] in
                    guard generation == observedGeneration else { return }
                    eventHandler?(.failed(message, observedGeneration))
                    stopOnQueue()
                }
            })
        sessionObservers.append(NotificationCenter.default.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
            object: captureSession, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.queue.async { [self] in
                    guard generation == observedGeneration else { return }
                    eventHandler?(.failed("macOS interrupted the USB preview.", observedGeneration))
                    stopOnQueue()
                }
            })
    }

    private static func enableScreenDevices() throws {
        var property = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var enabled: UInt32 = 1
        let status = CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &property,
            0, nil, UInt32(MemoryLayout<UInt32>.size), &enabled)
        guard status == noErr else { throw PhoneScreenCaptureError.discoveryFailed(status) }
    }

    private static func isScreenDevice(_ device: AVCaptureDevice) -> Bool {
        PhoneScreenSourceIdentity.isEligible(uniqueID: device.uniqueID, manufacturer: device.manufacturer,
            isExternal: device.deviceType == .external, modelID: device.modelID, isMuxed: device.hasMediaType(.muxed))
    }

    private static func screenDevices() -> [AVCaptureDevice] {
        var devices: [String: AVCaptureDevice] = [:]
        for mediaType in [AVMediaType.video, .muxed] {
            let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: mediaType, position: .unspecified)
            for device in discovery.devices where isScreenDevice(device) {
                devices[device.uniqueID] = device
            }
        }
        return Array(devices.values)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output === self.output, let session, let sourceID else { return }
        sampleCount += 1
        if sampleCount == 1 {
            logger.info("Phone screen received its first sample; image available=\(CMSampleBufferGetImageBuffer(sampleBuffer) != nil), clock available=\(session.synchronizationClock != nil), presentation time=\(CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds)")
        }
        guard let clock = session.synchronizationClock else {
            logRejection("no synchronization clock")
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            logRejection("sample contains no image buffer")
            return
        }
        let hostClock = CMClockGetHostTimeClock()
        let nowHost = CMClockGetTime(hostClock).seconds
        guard nowHost - lastEncodedHostTime >= previewInterval - 0.002 else { return }
        let sampleTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let captureHost = CMSyncConvertTime(sampleTime, from: clock, to: hostClock).seconds
        guard captureHost.isFinite, nowHost.isFinite, captureHost <= nowHost + 0.1 else {
            logRejection("invalid capture timestamp: sample=\(sampleTime.seconds), converted=\(captureHost), host=\(nowHost)")
            return
        }
        lastEncodedHostTime = nowHost
        let capturedAt = Date().addingTimeInterval(min(0, captureHost - nowHost))
        autoreleasepool {
            guard var frame = PhoneScreenFrameEncoder.preview(CIImage(cvPixelBuffer: pixelBuffer),
                using: context, capturedAt: capturedAt, sourceID: sourceID) else {
                logRejection("Preview rendering failed")
                return
            }
            if agentActive {
                frame.pixels = PhoneScreenComparison.screenFingerprint(frame.cgImage)
            }
            frameCount += 1
            if frameCount == 1 {
                logger.info("Phone screen rendered its first frame: \(frame.cgImage.width)x\(frame.cgImage.height), capture age=\(Date().timeIntervalSince(capturedAt))s")
            }
            eventHandler?(.frame(frame, generation))
        }
    }

    private func logRejection(_ reason: String) {
        guard loggedRejections.count < 5, loggedRejections.insert(reason).inserted else { return }
        logger.error("Phone screen discarded a sample: \(reason, privacy: .public)")
    }
}
