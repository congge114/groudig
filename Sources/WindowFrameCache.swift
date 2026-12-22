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

// MARK: - Lightweight SCStream Window Frame Cache

final class WindowFrameCache: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = WindowFrameCache()

    private struct CachedFrame {
        let pid: pid_t
        let windowID: CGWindowID
        let bounds: CGRect
        let image: CGImage
        let capturedAt: Double
    }

    private struct StreamTarget: Equatable {
        let pid: pid_t
        let windowID: CGWindowID
        let bounds: CGRect
        let width: Int
        let height: Int
    }

    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "com.groudig.window-frame-cache.sample", qos: .utility)
    private let controlQueue = DispatchQueue(label: "com.groudig.window-frame-cache.control", qos: .utility)

    private var cached: CachedFrame?
    private var activeTarget: StreamTarget?
    private var stream: SCStream?
    private var generation: UInt64 = 0
    private var idleWorkItem: DispatchWorkItem?

    private override init() {
        super.init()
    }

    private func clockNow() -> Double {
        ProcessInfo.processInfo.systemUptime
    }

    /// Returns a fresh cached `CGImage` in < 1ms when `FrameCachePolicy.isUsable` holds, else `nil`.
    func freshFrame(pid: pid_t, windowID: CGWindowID, bounds: CGRect) -> CGImage? {
        let timestamp = clockNow()
        lock.lock()
        defer { lock.unlock() }
        guard let frame = cached else { return nil }
        guard FrameCachePolicy.isUsable(
            cachedPID: frame.pid,
            cachedWindowID: frame.windowID,
            cachedBounds: frame.bounds,
            capturedAt: frame.capturedAt,
            targetPID: pid,
            targetWindowID: windowID,
            targetBounds: bounds,
            now: timestamp
        ) else {
            return nil
        }
        if stream != nil {
            rescheduleIdleTimerLocked()
        }
        return frame.image
    }

    /// Starts or retargets the single lightweight `SCStream` (~4 fps, queueDepth 1) for `window`.
    func warm(window: SCWindow, pid: pid_t, width: Int, height: Int) {
        guard CGPreflightScreenCaptureAccess(), width > 0, height > 0 else { return }
        let windowID = window.windowID
        let bounds = window.frame
        let desired = StreamTarget(pid: pid, windowID: windowID, bounds: bounds, width: width, height: height)

        let previousStream: SCStream?
        let myGeneration: UInt64

        lock.lock()
        if let current = activeTarget,
           current.pid == desired.pid,
           current.windowID == desired.windowID,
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
           existing.pid != pid
            || existing.windowID != windowID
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

        var cgImageOut: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImageOut)
        guard status == noErr, let cgImage = cgImageOut else { return }

        let timestamp = clockNow()
        lock.lock()
        if self.stream === stream, generation == expectedGeneration {
            cached = CachedFrame(
                pid: target.pid,
                windowID: target.windowID,
                bounds: target.bounds,
                image: cgImage,
                capturedAt: timestamp
            )
        }
        lock.unlock()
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
