import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import VideoToolbox

// MARK: - Frame Cache Policy

enum FrameCachePolicy {
    static let maxFrameAge: Double = 0.55
    static let idleTimeout: Double = 12.0
    static let boundsTolerance: CGFloat = 2.0

    static func isUsable(
        cachedPID: pid_t,
        cachedWindowID: CGWindowID,
        cachedBounds: CGRect,
        capturedAt: Double,
        targetPID: pid_t,
        targetWindowID: CGWindowID,
        targetBounds: CGRect,
        now: Double
    ) -> Bool {
        guard cachedPID == targetPID,
              cachedWindowID == targetWindowID,
              capturedAt.isFinite,
              now.isFinite,
              now >= capturedAt,
              (now - capturedAt) <= maxFrameAge + 1e-9 else {
            return false
        }
        let dx = abs(cachedBounds.origin.x - targetBounds.origin.x)
        let dy = abs(cachedBounds.origin.y - targetBounds.origin.y)
        let dw = abs(cachedBounds.size.width - targetBounds.size.width)
        let dh = abs(cachedBounds.size.height - targetBounds.size.height)
        return dx <= boundsTolerance
            && dy <= boundsTolerance
            && dw <= boundsTolerance
            && dh <= boundsTolerance
    }
}

struct FrameLeaseVector: Equatable, Sendable {
    let pid: pid_t
    let windowID: CGWindowID
    let bounds: CGRect
    let titleHash: Int
    let privacyEpoch: UInt64
}

enum CausalFrameLeasePolicy {
    static func isValid(lease: FrameLeaseVector, current: FrameLeaseVector, capturedAt: Double,
                        now: Double, maxAge: Double = FrameCachePolicy.maxFrameAge) -> Bool {
        guard lease.privacyEpoch == current.privacyEpoch, lease.titleHash == current.titleHash,
              maxAge.isFinite, maxAge >= 0, now - capturedAt <= maxAge + 1e-9 else { return false }
        return FrameCachePolicy.isUsable(
            cachedPID: lease.pid, cachedWindowID: lease.windowID, cachedBounds: lease.bounds,
            capturedAt: capturedAt, targetPID: current.pid, targetWindowID: current.windowID,
            targetBounds: current.bounds, now: now)
    }
}

// MARK: - Lightweight SCStream Window Frame Cache

final class WindowFrameCache: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = WindowFrameCache()

    static func titleHash(_ title: String) -> Int {
        title.isEmpty ? 0 : title.hashValue
    }

    static func liveWindowTitle(windowID: CGWindowID, pid: pid_t) -> String? {
        guard let rows = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let row = rows.first, (row[kCGWindowOwnerPID as String] as? pid_t) == pid else { return nil }
        return row[kCGWindowName as String] as? String ?? ""
    }

    @MainActor
    static func shouldAcceptStreamFrame(liveTitle: String?, expectedTitleHash: Int, app: NSRunningApplication?) -> Bool {
        guard let liveTitle, Self.titleHash(liveTitle) == expectedTitleHash else { return false }
        if let app, PrivacyShield.shared.blockReason(app: app, windowTitle: liveTitle) != nil { return false }
        return true
    }

    private struct CachedFrame {
        let lease: FrameLeaseVector
        let image: CGImage
        let capturedAt: Double
    }

    private struct StreamTarget: Equatable {
        let pid: pid_t
        let windowID: CGWindowID
        let bounds: CGRect
        let width: Int
        let height: Int
        let titleHash: Int
    }

    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "com.groudig.window-frame-cache.sample", qos: .utility)
    private let controlQueue = DispatchQueue(label: "com.groudig.window-frame-cache.control", qos: .utility)

    private var cached: CachedFrame?
    private var activeTarget: StreamTarget?
    private var stream: SCStream?
    private var generation: UInt64 = 0
    private var privacyEpoch: UInt64 = 0
    var currentPrivacyEpoch: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return privacyEpoch
    }
    private var idleWorkItem: DispatchWorkItem?

    private override init() {
        super.init()
    }

    private func clockNow() -> Double {
        ProcessInfo.processInfo.systemUptime
    }

    /// Returns a fresh cached `CGImage` in < 1ms when `FrameCachePolicy.isUsable` holds, else `nil`.
    func freshFrame(pid: pid_t, windowID: CGWindowID, bounds: CGRect) -> CGImage? {
        freshFrame(pid: pid, windowID: windowID, bounds: bounds, titleHash: nil)?.image
    }

    func freshFrame(pid: pid_t, windowID: CGWindowID, bounds: CGRect, title: String)
        -> (image: CGImage, lease: FrameLeaseVector)? {
        guard let frame = freshFrameWithTimestamp(pid: pid, windowID: windowID, bounds: bounds, title: title)
            else { return nil }
        return (frame.image, frame.lease)
    }

    func freshFrameWithTimestamp(pid: pid_t, windowID: CGWindowID, bounds: CGRect, title: String)
        -> (image: CGImage, lease: FrameLeaseVector, capturedAt: Double)? {
        freshFrame(pid: pid, windowID: windowID, bounds: bounds, titleHash: Self.titleHash(title))
    }

    private func freshFrame(pid: pid_t, windowID: CGWindowID, bounds: CGRect, titleHash: Int?)
        -> (image: CGImage, lease: FrameLeaseVector, capturedAt: Double)? {
        lock.lock()
        defer { lock.unlock() }
        guard let frame = cached else { return nil }
        let current = FrameLeaseVector(pid: pid, windowID: windowID, bounds: bounds,
            titleHash: titleHash ?? frame.lease.titleHash, privacyEpoch: privacyEpoch)
        guard CausalFrameLeasePolicy.isValid(lease: frame.lease, current: current,
            capturedAt: frame.capturedAt, now: clockNow()) else { return nil }
        if stream != nil {
            rescheduleIdleTimerLocked()
        }
        return (frame.image, frame.lease, frame.capturedAt)
    }

    /// Starts or retargets the single lightweight `SCStream` (~4 fps, queueDepth 1) for `window`.
    func warm(window: SCWindow, pid: pid_t, width: Int, height: Int, title: String = "") {
        guard CGPreflightScreenCaptureAccess(), width > 0, height > 0 else { return }
        let windowID = window.windowID
        let bounds = window.frame
        let desired = StreamTarget(pid: pid, windowID: windowID, bounds: bounds, width: width, height: height,
                                   titleHash: Self.titleHash(title))

        let previousStream: SCStream?
        let myGeneration: UInt64

        lock.lock()
        if let current = activeTarget,
           current.pid == desired.pid,
           current.windowID == desired.windowID,
           current.titleHash == desired.titleHash,
           current.width == desired.width,
           current.height == desired.height,
           abs(current.bounds.origin.x - desired.bounds.origin.x) <= FrameCachePolicy.boundsTolerance,
           abs(current.bounds.origin.y - desired.bounds.origin.y) <= FrameCachePolicy.boundsTolerance,
           abs(current.bounds.size.width - desired.bounds.size.width) <= FrameCachePolicy.boundsTolerance,
           abs(current.bounds.size.height - desired.bounds.size.height) <= FrameCachePolicy.boundsTolerance,
           stream != nil {
            rescheduleIdleTimerLocked()
            lock.unlock()
            return
        }

        generation &+= 1
        myGeneration = generation
        previousStream = stream
        stream = nil
        activeTarget = desired
        if let existing = cached,
           existing.lease.pid != pid
            || existing.lease.windowID != windowID
            || existing.lease.titleHash != desired.titleHash
            || existing.image.width != width
            || existing.image.height != height {
            cached = nil
        }
        rescheduleIdleTimerLocked()
        lock.unlock()

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 4)
        config.queueDepth = 1
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.pixelFormat = kCVPixelFormatType_32BGRA

        Task.detached(priority: .utility) { [weak self] in
            if let previousStream {
                try? await previousStream.stopCapture()
            }
            guard let self, self.isGenerationCurrent(myGeneration) else { return }

            let newStream = SCStream(filter: filter, configuration: config, delegate: self)
            do {
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQueue)
            } catch {
                self.clearIfGenerationMatches(myGeneration)
                return
            }

            guard self.installStream(newStream, for: myGeneration) else { return }

            do {
                try await newStream.startCapture()
            } catch {
                self.clearIfGenerationMatches(myGeneration)
                return
            }

            if !self.isGenerationCurrent(myGeneration) {
                try? await newStream.stopCapture()
            }
        }
    }

    /// Immediately purges any cached image under lock, cancels the idle timer, and stops the stream asynchronously.
    func invalidate(reason: String = "") {
        _ = reason
        let streamToStop: SCStream?
        lock.lock()
        privacyEpoch &+= 1
        generation &+= 1
        cached = nil
        activeTarget = nil
        idleWorkItem?.cancel()
        idleWorkItem = nil
        streamToStop = stream
        stream = nil
        lock.unlock()

        if let streamToStop {
            Task.detached(priority: .utility) {
                try? await streamToStop.stopCapture()
            }
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let rawStatus = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: rawStatus),
           status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        lock.lock()
        guard self.stream === stream, let target = activeTarget else {
            lock.unlock()
            return
        }
        let expectedGeneration = generation
        lock.unlock()

        // Sample the title before the main queue can be delayed by a later title change.
        let timestamp = clockNow()
        let liveTitle = Self.liveWindowTitle(windowID: target.windowID, pid: target.pid)
        var cgImageOut: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImageOut)
        guard status == noErr, let cgImage = cgImageOut else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.isGenerationCurrent(expectedGeneration) else { return }
            let app = NSRunningApplication(processIdentifier: target.pid)
            guard Self.shouldAcceptStreamFrame(liveTitle: liveTitle, expectedTitleHash: target.titleHash, app: app),
                  app != nil || !PrivacyShield.shared.enabled else {
                self.invalidate(reason: "title-drift")
                return
            }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.stream === stream, self.generation == expectedGeneration else { return }
            self.cached = CachedFrame(
                lease: FrameLeaseVector(pid: target.pid, windowID: target.windowID, bounds: target.bounds,
                                        titleHash: target.titleHash, privacyEpoch: self.privacyEpoch),
                image: cgImage,
                capturedAt: timestamp
            )
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        _ = error
        lock.lock()
        if self.stream === stream {
            generation &+= 1
            cached = nil
            activeTarget = nil
            idleWorkItem?.cancel()
            idleWorkItem = nil
            self.stream = nil
        }
        lock.unlock()
    }

    // MARK: - Internal Helpers

    private func rescheduleIdleTimerLocked() {
        idleWorkItem?.cancel()
        let expectedGen = generation
        let work = DispatchWorkItem { [weak self] in
            self?.handleIdleTimeout(expectedGeneration: expectedGen)
        }
        idleWorkItem = work
        controlQueue.asyncAfter(deadline: .now() + FrameCachePolicy.idleTimeout, execute: work)
    }

    private func handleIdleTimeout(expectedGeneration: UInt64) {
        let streamToStop: SCStream?
        lock.lock()
        guard generation == expectedGeneration else {
            lock.unlock()
            return
        }
        generation &+= 1
        cached = nil
        activeTarget = nil
        idleWorkItem = nil
        streamToStop = stream
        stream = nil
        lock.unlock()

        if let streamToStop {
            Task.detached(priority: .utility) {
                try? await streamToStop.stopCapture()
            }
        }
    }

    private func isGenerationCurrent(_ expected: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == expected
    }

    private func installStream(_ newStream: SCStream, for expected: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expected else { return false }
        stream = newStream
        return true
    }

    private func clearIfGenerationMatches(_ expected: UInt64) {
        lock.lock()
        if generation == expected {
            cached = nil
            activeTarget = nil
            idleWorkItem?.cancel()
            idleWorkItem = nil
            stream = nil
        }
        lock.unlock()
    }
}
