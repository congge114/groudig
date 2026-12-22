import ApplicationServices
import CoreFoundation
import Foundation

// MARK: - AXObserver Neural Reflex Policy

enum AXReflexPolicy {
    static let watchedNotifications: [String] = [
        kAXFocusedUIElementChangedNotification,
        kAXValueChangedNotification,
        kAXSelectedChildrenChangedNotification,
        kAXLayoutChangedNotification,
        kAXWindowCreatedNotification,
        kAXTitleChangedNotification
    ]

    static let maxWaitCap: Double = 0.25
    static let postSignalFlushDelay: Double = 0.025

    static func resolvedMinWait(signalElapsed: Double?, fallbackMinWait: Double) -> Double {
        if let elapsed = signalElapsed, elapsed.isFinite, elapsed >= 0 {
            return postSignalFlushDelay
        }
        return fallbackMinWait.isFinite ? min(0.12, max(0.02, fallbackMinWait)) : 0.12
    }

    static func resolvedStableSamples(signalFired: Bool, defaultSamples: Int = 2) -> Int {
        signalFired ? 1 : max(1, defaultSamples)
    }
}

// MARK: - Main-Actor Registry for Zero-UAF C Callbacks

@MainActor
private final class AXReflexRegistry {
    private struct WeakBox {
        weak var waiter: AXReflexWaiter?
    }

    static let shared = AXReflexRegistry()
    private var nextToken: UInt = 1
    private var boxes: [UInt: WeakBox] = [:]

    func register(_ waiter: AXReflexWaiter) -> UInt {
        let token = nextToken
        nextToken = nextToken == UInt.max ? 1 : nextToken + 1
        boxes[token] = WeakBox(waiter: waiter)
        return token
    }

    func unregister(_ token: UInt) {
        boxes.removeValue(forKey: token)
    }

    func dispatch(token: UInt, notification: String) {
        guard let waiter = boxes[token]?.waiter else {
            boxes.removeValue(forKey: token)
            return
        }
        waiter.handleNotification(notification)
    }
}

private let axReflexObserverCallback: AXObserverCallback = { _, _, notification, refcon in
    guard let refcon else { return }
    let token = UInt(bitPattern: refcon)
    let name = notification as String
    MainActor.assumeIsolated {
        AXReflexRegistry.shared.dispatch(token: token, notification: name)
    }
}

// MARK: - AXObserver Neural Reflex Waiter

@MainActor
final class AXReflexWaiter {
    private var observer: AXObserver?
    private var appElement: AXUIElement?
    private var registeredNotifications: [String] = []
    private var registryToken: UInt?
    private var startedAt: Double = 0

    private var pendingContinuation: CheckedContinuation<Double?, Never>?
    private var nextWaitToken: UInt64 = 0
    private var pendingToken: UInt64?
    private var timeoutTask: Task<Void, Never>?

    private(set) var firedAt: Double?
    private(set) var firedNotification: String?

    var didFire: Bool { firedAt != nil }

    init() {}

    func start(pid: pid_t) {
        stop()
        firedAt = nil
        firedNotification = nil

        guard pid > 0, AXIsProcessTrusted() else { return }

        var created: AXObserver?
        let err = AXObserverCreate(pid, axReflexObserverCallback, &created)
        guard err == .success, let observer = created else { return }

        let app = AXUIElementCreateApplication(pid)
        let token = AXReflexRegistry.shared.register(self)
        guard let refcon = UnsafeMutableRawPointer(bitPattern: token) else {
            AXReflexRegistry.shared.unregister(token)
            return
        }

        var added: [String] = []
        for name in AXReflexPolicy.watchedNotifications {
            let status = AXObserverAddNotification(observer, app, name as CFString, refcon)
            if status == .success || status == .notificationAlreadyRegistered {
                added.append(name)
            }
        }

        guard !added.isEmpty else {
            AXReflexRegistry.shared.unregister(token)
            return
        }

        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)

        self.observer = observer
        self.appElement = app
        self.registeredNotifications = added
        self.registryToken = token
        self.startedAt = now()
    }

    func waitForSignal(timeout: Double) async -> Double? {
        if let firedAt {
            return max(0, firedAt - startedAt)
        }
        guard observer != nil else { return nil }

        let safeTimeout = timeout.isFinite ? min(AXReflexPolicy.maxWaitCap, max(0, timeout)) : 0
        guard safeTimeout > 0, !Task.isCancelled else { return nil }

        nextWaitToken &+= 1
        let token = nextWaitToken
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Double?, Never>) in
                if let firedAt = self.firedAt {
                    continuation.resume(returning: max(0, firedAt - self.startedAt))
                    return
                }
                if self.observer == nil || Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                self.resumePending(with: nil)
                self.pendingContinuation = continuation
                self.pendingToken = token

                let delayNanos = UInt64((safeTimeout * 1_000_000_000.0).rounded())
                self.timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: delayNanos)
                    guard let self, !Task.isCancelled else { return }
                    self.resumePending(with: nil, matching: token)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumePending(with: nil, matching: token)
            }
        }
    }

    func stop() {
        timeoutTask?.cancel()
        timeoutTask = nil
        resumePending(with: nil)

        if let token = registryToken {
            AXReflexRegistry.shared.unregister(token)
            registryToken = nil
        }

        if let observer {
            if let app = appElement {
                for name in registeredNotifications {
                    AXObserverRemoveNotification(observer, app, name as CFString)
                }
            }
            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }

        registeredNotifications.removeAll()
        appElement = nil
        observer = nil
    }

    fileprivate func handleNotification(_ notification: String) {
        guard observer != nil, firedAt == nil else { return }
        let timestamp = now()
        firedAt = timestamp
        firedNotification = notification
        let elapsed = max(0, timestamp - startedAt)
        resumePending(with: elapsed)
    }

    private func resumePending(with value: Double?, matching: UInt64? = nil) {
        if let matching, pendingToken != matching { return }
        timeoutTask?.cancel()
        timeoutTask = nil
        guard let continuation = pendingContinuation else { return }
        pendingContinuation = nil
        pendingToken = nil
        continuation.resume(returning: value)
    }

    deinit {
        if let observer {
            if let app = appElement {
                for name in registeredNotifications {
                    AXObserverRemoveNotification(observer, app, name as CFString)
                }
            }
            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let token = registryToken {
            Task { @MainActor in
                AXReflexRegistry.shared.unregister(token)
            }
        }
    }
}
