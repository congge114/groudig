import AppKit
import ApplicationServices
import AVFoundation
import Darwin
import Foundation

/// Safe, self-contained stdio JSON-RPC 2.0 MCP server exposing Groudig's
/// diagnostics, privacy-gated window observation, dry-run/safety-gated action
/// planning & execution, and read-only local route summaries.
final class GroudigMCPServer {
    static let protocolVersion = "2024-11-05"
    static let serverName = "Groudig"
    static let serverVersion = "1.0.0"
    static let maxStdioLineBytes = 1_048_576

    static let shared = GroudigMCPServer()

    // MARK: - Public Value Models

    struct DoctorReport: Equatable, Sendable {
        let accessibilityGranted: Bool
        let screenCaptureGranted: Bool
        let microphoneGranted: Bool
        let privacyShieldEnabled: Bool
        let interfaceMemoryEnabled: Bool
        let routeCount: Int
        let notes: [String]

        var desktopReady: Bool { accessibilityGranted && screenCaptureGranted }
        var voiceReady: Bool { accessibilityGranted && screenCaptureGranted && microphoneGranted }
        var ready: Bool { desktopReady }

        init(
            accessibilityGranted: Bool,
            screenCaptureGranted: Bool,
            microphoneGranted: Bool,
            privacyShieldEnabled: Bool,
            interfaceMemoryEnabled: Bool,
            routeCount: Int,
            notes: [String] = []
        ) {
            self.accessibilityGranted = accessibilityGranted
            self.screenCaptureGranted = screenCaptureGranted
            self.microphoneGranted = microphoneGranted
            self.privacyShieldEnabled = privacyShieldEnabled
            self.interfaceMemoryEnabled = interfaceMemoryEnabled
            self.routeCount = routeCount
            self.notes = notes
        }
    }

    struct ObservedControl: Equatable, Sendable {
        let id: Int
        let role: String
        let label: String
        let x: Int
        let y: Int
        let isSecure: Bool

        init(id: Int, role: String, label: String, x: Int, y: Int, isSecure: Bool = false) {
            self.id = id
            self.role = role
            self.label = label
            self.x = x
            self.y = y
            self.isSecure = isSecure
        }
    }

    struct WindowObservation: Equatable, Sendable {
        let appName: String
        let bundleID: String
        let windowTitle: String
        let windowID: UInt32?
        let width: Int
        let height: Int
        let controls: [ObservedControl]
        let privacyBlockReason: String?

        init(
            appName: String,
            bundleID: String = "",
            windowTitle: String,
            windowID: UInt32? = nil,
            width: Int,
            height: Int,
            controls: [ObservedControl],
            privacyBlockReason: String? = nil
        ) {
            self.appName = appName
            self.bundleID = bundleID
            self.windowTitle = windowTitle
            self.windowID = windowID
            self.width = width
            self.height = height
            self.controls = controls
            self.privacyBlockReason = privacyBlockReason
        }
    }

    struct ActionRequest: Equatable, Sendable {
        let action: String
        let dryRun: Bool
        let controlId: Int?
        let x: Int?
        let y: Int?
        let button: String
        let clickCount: Int
        let modifiers: [String]
        let direction: String?
        let amount: Int
        let text: String?
        let clearFirst: Bool
        let submit: Bool
        let combo: String?
        let label: String?
        let detail: String?
        let targetApp: String?

        var planSummary: String {
            switch action {
            case "click":
                let target = controlId.map { "control #\($0)" } ?? "(\(x ?? 0), \(y ?? 0))"
                let btn = button == "right" ? "right-click" : (clickCount > 1 ? "\(clickCount)x click" : "click")
                let desc = label.flatMap { $0.isEmpty ? nil : " [\($0)]" } ?? ""
                return "\(btn) \(target)\(desc)"
            case "hover":
                let target = controlId.map { "control #\($0)" } ?? "(\(x ?? 0), \(y ?? 0))"
                let desc = label.flatMap { $0.isEmpty ? nil : " [\($0)]" } ?? ""
                return "hover \(target)\(desc)"
            case "scroll":
                let dir = direction ?? "down"
                let target = controlId.map { " at control #\($0)" } ?? (x != nil && y != nil ? " at (\(x!), \(y!))" : "")
                return "scroll \(dir) x\(amount)\(target)"
            case "type":
                let target = controlId.map { " into control #\($0)" } ?? (x != nil && y != nil ? " at (\(x!), \(y!))" : "")
                let count = text?.count ?? 0
                return "type \(count) chars\(target)\(clearFirst ? " (clearFirst)" : "")\(submit ? " (submit)" : "")"
            case "hotkey":
                return "hotkey \(combo ?? "")"
            default:
                return action
            }
        }
    }

    struct ActionExecutionOutcome: Equatable, Sendable {
        let executed: Bool
        let summary: String
        let blockedCode: String?
        let blockedReason: String?

        static func succeeded(_ summary: String) -> ActionExecutionOutcome {
            ActionExecutionOutcome(executed: true, summary: summary, blockedCode: nil, blockedReason: nil)
        }

        static func blocked(code: String, reason: String) -> ActionExecutionOutcome {
            ActionExecutionOutcome(executed: false, summary: reason, blockedCode: code, blockedReason: reason)
        }
    }

    struct RouteSummary: Equatable, Sendable {
        let bundle: String
        let goalDigestPrefix: String
        let stepCount: Int
        let uses: Int
        let updatedAt: String
    }

    struct RouteListResult: Equatable, Sendable {
        let enabled: Bool
        let totalCount: Int
        let routes: [RouteSummary]
    }

    // MARK: - Pluggable Providers

    struct Providers {
        var doctor: () async -> DoctorReport
        var observeWindow: (_ maxControls: Int) async throws -> WindowObservation
        var privacyBlockReason: (_ appName: String, _ bundleID: String, _ windowTitle: String) async -> String?
        var currentWindowPrivacyBlockReason: () async -> String?
        var riskReason: (_ action: String, _ detail: String) -> String?
        var executeAction: (_ request: ActionRequest) async throws -> ActionExecutionOutcome
        var listRoutes: (_ bundle: String?, _ limit: Int) async -> RouteListResult

        init(
            doctor: @escaping () async -> DoctorReport,
            observeWindow: @escaping (_ maxControls: Int) async throws -> WindowObservation,
            privacyBlockReason: @escaping (_ appName: String, _ bundleID: String, _ windowTitle: String) async -> String? = { _, _, _ in nil },
            currentWindowPrivacyBlockReason: @escaping () async -> String? = { nil },
            riskReason: @escaping (_ action: String, _ detail: String) -> String? = { SafetyGuard.riskReason(action: $0, detail: $1) },
            executeAction: @escaping (_ request: ActionRequest) async throws -> ActionExecutionOutcome,
            listRoutes: @escaping (_ bundle: String?, _ limit: Int) async -> RouteListResult
        ) {
            self.doctor = doctor
            self.observeWindow = observeWindow
            self.privacyBlockReason = privacyBlockReason
            self.currentWindowPrivacyBlockReason = currentWindowPrivacyBlockReason
            self.riskReason = riskReason
            self.executeAction = executeAction
            self.listRoutes = listRoutes
        }

        static var live: Providers {
            Providers(
                doctor: { await LiveDesktopBridge.doctor() },
                observeWindow: { maxControls in try await LiveDesktopBridge.observeWindow(maxControls: maxControls) },
                privacyBlockReason: { appName, bundleID, windowTitle in
                    await LiveDesktopBridge.privacyBlockReason(appName: appName, bundleID: bundleID, windowTitle: windowTitle)
                },
                currentWindowPrivacyBlockReason: { await LiveDesktopBridge.currentWindowPrivacyBlockReason() },
                riskReason: { action, detail in SafetyGuard.riskReason(action: action, detail: detail) },
                executeAction: { request in try await LiveDesktopBridge.executeAction(request) },
                listRoutes: { bundle, limit in await LiveDesktopBridge.listRoutes(bundle: bundle, limit: limit) }
            )
        }
    }

    private let providers: Providers

    init(providers: Providers = .live) {
        self.providers = providers
    }

    // MARK: - Pure JSON-RPC 2.0 Protocol Handler

    func handleRequest(_ message: [String: Any]) async -> [String: Any]? {
        let hasID = message.keys.contains("id")
        let validID: Any
        if hasID {
            let rawID = message["id"] ?? NSNull()
            guard Self.isValidRequestID(rawID) else {
                return Self.errorResponse(id: NSNull(), code: -32600, message: "Invalid Request: id must be a string, number, or null")
            }
            validID = rawID
        } else {
            validID = NSNull()
        }

        guard let versionStr = message["jsonrpc"] as? String, versionStr == "2.0" else {
            return Self.errorResponse(id: validID, code: -32600, message: "Invalid Request: jsonrpc must be \"2.0\"")
        }

        guard let method = message["method"] as? String, !method.isEmpty else {
            return Self.errorResponse(id: validID, code: -32600, message: "Invalid Request: missing method")
        }

        // Per JSON-RPC 2.0 §4.1: any valid request without an "id" member is a notification
        // and MUST NOT produce a response.
        if !hasID {
            return nil
        }

        if method == "notifications/initialized" || method == "notifications/cancelled" {
            return Self.errorResponse(id: validID, code: -32600, message: "Invalid Request: notification must not include id")
        }

        switch method {
        case "initialize":
            let result: [String: Any] = [
                "protocolVersion": Self.protocolVersion,
                "capabilities": [
                    "tools": [String: Any]()
                ],
                "serverInfo": [
                    "name": Self.serverName,
                    "version": Self.serverVersion
                ]
            ]
            return Self.successResponse(id: validID, result: result)

        case "ping":
            if let rawParams = message["params"], !(rawParams is [String: Any] || rawParams is NSNull) {
                return Self.errorResponse(id: validID, code: -32602, message: "Invalid params: expected object")
            }
            return Self.successResponse(id: validID, result: [String: Any]())

        case "tools/list":
            return Self.successResponse(id: validID, result: ["tools": Self.toolDefinitions])

        case "tools/call":
            return await handleToolCall(id: validID, params: message["params"])

        default:
            return Self.errorResponse(id: validID, code: -32601, message: "Method not found: \(method)")
        }
    }

    /// Parses a single JSON-RPC 2.0 UTF-8 payload and returns a serialized UTF-8 JSON response, or `nil` for notifications.
    func handleRawJSON(_ data: Data) async -> Data? {
        if data.count > Self.maxStdioLineBytes {
            return Self.serializeJSON(
                Self.errorResponse(
                    id: NSNull(),
                    code: -32600,
                    message: "Invalid Request: message exceeds maximum size of \(Self.maxStdioLineBytes) bytes"
                )
            )
        }
        guard String(data: data, encoding: .utf8) != nil else {
            return Self.serializeJSON(Self.errorResponse(id: NSNull(), code: -32700, message: "Parse error: invalid UTF-8"))
        }

        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            return Self.serializeJSON(Self.errorResponse(id: NSNull(), code: -32700, message: "Parse error"))
        }

        guard let dict = parsed as? [String: Any] else {
            return Self.serializeJSON(Self.errorResponse(id: NSNull(), code: -32600, message: "Invalid Request: expected JSON object"))
        }

        guard let response = await handleRequest(dict) else {
            return nil
        }
        return Self.serializeJSON(response)
    }

    // MARK: - Stdio Runner

    /// Runs the newline-delimited JSON-RPC 2.0 loop over stdin/stdout until EOF or output write failure.
    /// Never writes diagnostic logs to stdout; safe to call from synchronous `@MainActor` entry points.
    func runStdio(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) {
        signal(SIGPIPE, SIG_IGN)

        let state = StdioLoopState()
        let readerQueue = DispatchQueue(label: "groudig.mcp.stdio.reader", qos: .userInitiated)
        let runOnMain = Thread.isMainThread

        readerQueue.async { [weak self] in
            var lineBuffer = Data()
            var droppingOversizedLine = false
            var writeFailed = false
            let newline = UInt8(ascii: "\n")

            func writeFramed(_ data: Data) -> Bool {
                var framed = data
                framed.append(newline)
                return Self.writeAll(framed, to: output)
            }

            func emitOversizedError() -> Bool {
                guard let errData = Self.serializeJSON(
                    Self.errorResponse(
                        id: NSNull(),
                        code: -32600,
                        message: "Invalid Request: line exceeds maximum size of \(Self.maxStdioLineBytes) bytes"
                    )
                ) else {
                    return true
                }
                return writeFramed(errData)
            }

            func dispatchLine(_ rawLine: Data) -> Bool {
                let trimmed = Self.trimASCIIWhitespace(rawLine)
                guard !trimmed.isEmpty else {
                    return true
                }
                guard let self else { return false }

                let box = ResponseBox()
                let lineDone = DispatchSemaphore(value: 0)
                Task.detached(priority: .userInitiated) {
                    box.set(await self.handleRawJSON(trimmed))
                    lineDone.signal()
                }
                lineDone.wait()

                if let responseData = box.take() {
                    return writeFramed(responseData)
                }
                return true
            }

            while !writeFailed {
                let chunk: Data
                do {
                    guard let data = try input.read(upToCount: 16384), !data.isEmpty else {
                        break
                    }
                    chunk = data
                } catch {
                    break
                }

                var cursor = chunk.startIndex
                while cursor < chunk.endIndex && !writeFailed {
                    if let nl = chunk[cursor...].firstIndex(of: newline) {
                        let segment = chunk[cursor..<nl]
                        cursor = chunk.index(after: nl)

                        if droppingOversizedLine {
                            droppingOversizedLine = false
                            continue
                        }

                        if lineBuffer.count + segment.count > Self.maxStdioLineBytes {
                            lineBuffer.removeAll(keepingCapacity: false)
                            if !emitOversizedError() {
                                writeFailed = true
                            }
                            continue
                        }

                        let completeLine: Data
                        if lineBuffer.isEmpty {
                            completeLine = Data(segment)
                        } else {
                            lineBuffer.append(segment)
                            completeLine = lineBuffer
                            lineBuffer.removeAll(keepingCapacity: true)
                        }

                        if !dispatchLine(completeLine) {
                            writeFailed = true
                        }
                    } else {
                        let segment = chunk[cursor...]
                        if !droppingOversizedLine {
                            if lineBuffer.count + segment.count > Self.maxStdioLineBytes {
                                lineBuffer.removeAll(keepingCapacity: false)
                                droppingOversizedLine = true
                                if !emitOversizedError() {
                                    writeFailed = true
                                }
                            } else {
                                lineBuffer.append(segment)
                            }
                        }
                        break
                    }
                }
            }

            if !writeFailed && !droppingOversizedLine && !lineBuffer.isEmpty {
                _ = dispatchLine(lineBuffer)
            }

            state.markFinished()
            if runOnMain {
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }

        if runOnMain {
            let keepAlivePort = Port()
            RunLoop.main.add(keepAlivePort, forMode: .default)
            defer { RunLoop.main.remove(keepAlivePort, forMode: .default) }
            while !state.isFinished {
                CFRunLoopRunInMode(.defaultMode, 0.25, true)
            }
        } else {
            state.waitUntilFinished()
        }
    }

    // MARK: - Tool Dispatch

    private func handleToolCall(id: Any, params: Any?) async -> [String: Any] {
        guard let paramsDict = params as? [String: Any],
              let name = paramsDict["name"] as? String,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Self.errorResponse(id: id, code: -32602, message: "Invalid params: tools/call requires object params with string name")
        }

        let arguments: [String: Any]
        if let rawArgs = paramsDict["arguments"] {
            guard let parsedArgs = rawArgs as? [String: Any] else {
                return Self.errorResponse(id: id, code: -32602, message: "Invalid params: arguments must be an object")
            }
            arguments = parsedArgs
        } else {
            arguments = [:]
        }

        switch name {
        case "groudig_doctor":
            return await callDoctor(id: id, arguments: arguments)
        case "groudig_observe_window":
            return await callObserveWindow(id: id, arguments: arguments)
        case "groudig_plan_action":
            return await callPlanAction(id: id, arguments: arguments)
        case "groudig_list_routes":
            return await callListRoutes(id: id, arguments: arguments)
        default:
            return Self.errorResponse(id: id, code: -32602, message: "Invalid params: unknown tool '\(name)'")
        }
    }

    // MARK: - Tool 1: groudig_doctor

    private func callDoctor(id: Any, arguments: [String: Any]) async -> [String: Any] {
        guard arguments.isEmpty else {
            return Self.errorResponse(id: id, code: -32602, message: "Invalid params: groudig_doctor does not accept arguments")
        }
        let report = await providers.doctor()
        let payload: [String: Any] = [
            "ok": true,
            "ready": report.ready,
            "desktopReady": report.desktopReady,
            "voiceReady": report.voiceReady,
            "permissions": [
                "accessibility": report.accessibilityGranted,
                "screenCapture": report.screenCaptureGranted,
                "microphone": report.microphoneGranted
            ],
            "privacyShieldEnabled": report.privacyShieldEnabled,
            "interfaceMemoryEnabled": report.interfaceMemoryEnabled,
            "routeCount": report.routeCount,
            "notes": report.notes
        ]
        return Self.toolResultResponse(id: id, payload: payload, isError: false)
    }

    // MARK: - Tool 2: groudig_observe_window

    private func callObserveWindow(id: Any, arguments: [String: Any]) async -> [String: Any] {
        var maxControls = 60
        if let rawMax = arguments["maxControls"] {
            guard let parsed = Self.strictInt(rawMax), (1...140).contains(parsed) else {
                return Self.errorResponse(id: id, code: -32602, message: "Invalid params: maxControls must be an integer between 1 and 140")
            }
            maxControls = parsed
        }
        let allowedKeys: Set<String> = ["maxControls"]
        if !Set(arguments.keys).isSubset(of: allowedKeys) {
            return Self.errorResponse(id: id, code: -32602, message: "Invalid params: unexpected argument in groudig_observe_window")
        }

        do {
            let observation = try await providers.observeWindow(maxControls)
            let directBlock = observation.privacyBlockReason
            let shieldBlock = await providers.privacyBlockReason(observation.appName, observation.bundleID, observation.windowTitle)
            if let reason = directBlock ?? shieldBlock {
                return Self.toolResultResponse(
                    id: id,
                    payload: [
                        "ok": false,
                        "blocked": true,
                        "code": "privacy_blocked",
                        "reason": reason
                    ],
                    isError: true
                )
            }

            let sanitizedControls: [[String: Any]] = observation.controls.prefix(maxControls).map { ctrl in
                let isSecure = ctrl.isSecure || Self.isSecureControl(role: ctrl.role)
                return [
                    "id": ctrl.id,
                    "role": ctrl.role,
                    "label": isSecure ? "[redacted]" : ctrl.label,
                    "x": ctrl.x,
                    "y": ctrl.y,
                    "redacted": isSecure
                ]
            }

            var payload: [String: Any] = [
                "ok": true,
                "appName": observation.appName,
                "bundleID": observation.bundleID,
                "windowTitle": observation.windowTitle,
                "width": observation.width,
                "height": observation.height,
                "controlCount": sanitizedControls.count,
                "controls": sanitizedControls
            ]
            if let windowID = observation.windowID {
                payload["windowID"] = Int(windowID)
            }
            return Self.toolResultResponse(id: id, payload: payload, isError: false)
        } catch {
            return Self.toolResultResponse(
                id: id,
                payload: [
                    "ok": false,
                    "code": "observe_failed",
                    "error": error.localizedDescription
                ],
                isError: true
            )
        }
    }

    // MARK: - Tool 3: groudig_plan_action

    private func callPlanAction(id: Any, arguments: [String: Any]) async -> [String: Any] {
        let request: ActionRequest
        do {
            request = try Self.parseActionRequest(arguments)
        } catch let err as InvalidParamsError {
            return Self.errorResponse(id: id, code: -32602, message: err.message)
        } catch {
            return Self.errorResponse(id: id, code: -32602, message: error.localizedDescription)
        }

        // 1. Privacy gate (fail-closed)
        if let currentBlock = await providers.currentWindowPrivacyBlockReason() {
            return Self.toolResultResponse(
                id: id,
                payload: [
                    "ok": false,
                    "blocked": true,
                    "code": "privacy_blocked",
                    "reason": currentBlock,
                    "dryRun": request.dryRun,
                    "executed": false
                ],
                isError: true
            )
        }
        if let targetApp = request.targetApp, !targetApp.isEmpty,
           let targetBlock = await providers.privacyBlockReason(targetApp, targetApp, "") {
            return Self.toolResultResponse(
                id: id,
                payload: [
                    "ok": false,
                    "blocked": true,
                    "code": "privacy_blocked",
                    "reason": targetBlock,
                    "dryRun": request.dryRun,
                    "executed": false
                ],
                isError: true
            )
        }

        // 2. SafetyGuard risk assessment
        let risk = evaluateRisk(for: request)

        // 3. Dry-run (default) always plans without executing
        if request.dryRun {
            var payload: [String: Any] = [
                "ok": true,
                "dryRun": true,
                "executed": false,
                "requiresConfirmation": risk != nil,
                "plan": [
                    "action": request.action,
                    "summary": request.planSummary
                ]
            ]
            if let risk {
                payload["riskReason"] = risk
            }
            return Self.toolResultResponse(id: id, payload: payload, isError: false)
        }

        // 4. Live execution blocks any risky action with explicit confirmation-required error
        if let risk {
            return Self.toolResultResponse(
                id: id,
                payload: [
                    "ok": false,
                    "blocked": true,
                    "code": "confirmation_required",
                    "requiresConfirmation": true,
                    "riskReason": risk,
                    "message": "Action blocked: explicit user confirmation is required (\(risk))",
                    "dryRun": false,
                    "executed": false
                ],
                isError: true
            )
        }

        // 5. Execute live action
        do {
            let outcome = try await providers.executeAction(request)
            if let blockedCode = outcome.blockedCode {
                var payload: [String: Any] = [
                    "ok": false,
                    "blocked": true,
                    "code": blockedCode,
                    "reason": outcome.blockedReason ?? outcome.summary,
                    "dryRun": false,
                    "executed": false
                ]
                if blockedCode == "confirmation_required" {
                    payload["requiresConfirmation"] = true
                    payload["riskReason"] = outcome.blockedReason ?? outcome.summary
                }
                return Self.toolResultResponse(id: id, payload: payload, isError: true)
            }

            return Self.toolResultResponse(
                id: id,
                payload: [
                    "ok": true,
                    "dryRun": false,
                    "executed": outcome.executed,
                    "requiresConfirmation": false,
                    "action": request.action,
                    "summary": outcome.summary
                ],
                isError: false
            )
        } catch {
            return Self.toolResultResponse(
                id: id,
                payload: [
                    "ok": false,
                    "code": "execution_failed",
                    "error": error.localizedDescription,
                    "dryRun": false,
                    "executed": false
                ],
                isError: true
            )
        }
    }

    // MARK: - Tool 4: groudig_list_routes

    private func callListRoutes(id: Any, arguments: [String: Any]) async -> [String: Any] {
        let allowedKeys: Set<String> = ["bundle", "limit"]
        if !Set(arguments.keys).isSubset(of: allowedKeys) {
            return Self.errorResponse(id: id, code: -32602, message: "Invalid params: unexpected argument in groudig_list_routes")
        }

        var bundleFilter: String? = nil
        if let rawBundle = arguments["bundle"] {
            guard let bundleStr = rawBundle as? String else {
                return Self.errorResponse(id: id, code: -32602, message: "Invalid params: bundle must be a string")
            }
            let trimmed = bundleStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                bundleFilter = trimmed
            }
        }

        var limit = 50
        if let rawLimit = arguments["limit"] {
            guard let parsed = Self.strictInt(rawLimit), (1...100).contains(parsed) else {
                return Self.errorResponse(id: id, code: -32602, message: "Invalid params: limit must be an integer between 1 and 100")
            }
            limit = parsed
        }

        let result = await providers.listRoutes(bundleFilter, limit)
        let routeDicts: [[String: Any]] = result.routes.prefix(limit).map { route in
            [
                "bundle": route.bundle,
                "goalDigestPrefix": route.goalDigestPrefix,
                "stepCount": route.stepCount,
                "uses": route.uses,
                "updatedAt": route.updatedAt
            ]
        }

        let payload: [String: Any] = [
            "ok": true,
            "enabled": result.enabled,
            "totalCount": result.totalCount,
            "returnedCount": routeDicts.count,
            "routes": routeDicts
        ]
        return Self.toolResultResponse(id: id, payload: payload, isError: false)
    }

    // MARK: - Risk & Validation Helpers

    private struct InvalidParamsError: Error {
        let message: String
    }

    private func evaluateRisk(for request: ActionRequest) -> String? {
        // Check hotkey combo directly (and canonicalized form) via SafetyGuard / riskReason provider.
        if request.action == "hotkey", let combo = request.combo {
            if let reason = providers.riskReason("hotkey", combo) {
                return reason
            }
            if let canonical = Self.canonicalHotkeyString(combo),
               let reason = providers.riskReason("hotkey", canonical) {
                return reason
            }
        }
        let candidates = [request.detail, request.label, request.text, request.combo]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for piece in candidates {
            if let reason = providers.riskReason(request.action, piece) {
                return reason
            }
        }
        if !candidates.isEmpty {
            let joined = candidates.joined(separator: " ")
            if let reason = providers.riskReason(request.action, joined) {
                return reason
            }
        }
        return nil
    }

    private static let allowedPlanActionKeys: Set<String> = [
        "action", "dryRun", "controlId", "x", "y",
        "button", "clickCount", "modifiers",
        "direction", "amount",
        "text", "clearFirst", "submit",
        "combo", "label", "detail", "targetApp"
    ]

    private static func parseActionRequest(_ arguments: [String: Any]) throws -> ActionRequest {
        let unexpectedKeys = Set(arguments.keys).subtracting(allowedPlanActionKeys)
        if !unexpectedKeys.isEmpty {
            let list = unexpectedKeys.sorted().joined(separator: ", ")
            throw InvalidParamsError(message: "Invalid params: unexpected argument(s) in groudig_plan_action: \(list)")
        }
        guard let rawAction = arguments["action"] as? String else {
            throw InvalidParamsError(message: "Invalid params: action must be a string")
        }
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let supportedActions: Set<String> = ["click", "hover", "scroll", "type", "hotkey"]
        guard supportedActions.contains(action) else {
            throw InvalidParamsError(message: "Invalid params: unsupported action '\(rawAction)'")
        }

        // dryRun defaults to true for safety; must be strict boolean if provided.
        let dryRun: Bool
        if let rawDryRun = arguments["dryRun"] {
            guard let parsed = strictBool(rawDryRun) else {
                throw InvalidParamsError(message: "Invalid params: dryRun must be a boolean")
            }
            dryRun = parsed
        } else {
            dryRun = true
        }

        var controlId: Int? = nil
        if let rawControlId = arguments["controlId"] {
            guard let parsed = strictInt(rawControlId), parsed >= 0 else {
                throw InvalidParamsError(message: "Invalid params: controlId must be a non-negative integer")
            }
            controlId = parsed
        }

        var x: Int? = nil
        var y: Int? = nil
        if let rawX = arguments["x"] {
            guard let parsed = strictInt(rawX), (0...1000).contains(parsed) else {
                throw InvalidParamsError(message: "Invalid params: x must be an integer between 0 and 1000")
            }
            x = parsed
        }
        if let rawY = arguments["y"] {
            guard let parsed = strictInt(rawY), (0...1000).contains(parsed) else {
                throw InvalidParamsError(message: "Invalid params: y must be an integer between 0 and 1000")
            }
            y = parsed
        }
        if (x == nil) != (y == nil) {
            throw InvalidParamsError(message: "Invalid params: x and y must both be provided together")
        }

        var button = "left"
        if let rawButton = arguments["button"] {
            guard let str = rawButton as? String else {
                throw InvalidParamsError(message: "Invalid params: button must be 'left' or 'right'")
            }
            let norm = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard norm == "left" || norm == "right" else {
                throw InvalidParamsError(message: "Invalid params: button must be 'left' or 'right'")
            }
            button = norm
        }

        var clickCount = 1
        if let rawCount = arguments["clickCount"] {
            guard let parsed = strictInt(rawCount), (1...3).contains(parsed) else {
                throw InvalidParamsError(message: "Invalid params: clickCount must be an integer between 1 and 3")
            }
            clickCount = parsed
        }

        var modifiers: [String] = []
        if let rawModifiers = arguments["modifiers"] {
            guard let list = rawModifiers as? [String] else {
                throw InvalidParamsError(message: "Invalid params: modifiers must be an array of strings")
            }
            for rawMod in list {
                guard let parsedMod = SafetyGuard.canonicalModifier(rawMod) else {
                    throw InvalidParamsError(message: "Invalid params: unsupported modifier '\(rawMod)'")
                }
                modifiers.append(parsedMod.rawValue)
            }
        }

        var direction: String? = nil
        if let rawDirection = arguments["direction"] {
            guard let str = rawDirection as? String else {
                throw InvalidParamsError(message: "Invalid params: direction must be a string")
            }
            let norm = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["up", "down", "left", "right"].contains(norm) else {
                throw InvalidParamsError(message: "Invalid params: direction must be up, down, left, or right")
            }
            direction = norm
        }

        var amount = 3
        if let rawAmount = arguments["amount"] {
            guard let parsed = strictInt(rawAmount), (1...12).contains(parsed) else {
                throw InvalidParamsError(message: "Invalid params: amount must be an integer between 1 and 12")
            }
            amount = parsed
        }

        var text: String? = nil
        if let rawText = arguments["text"] {
            guard let str = rawText as? String else {
                throw InvalidParamsError(message: "Invalid params: text must be a string")
            }
            if containsDisallowedControlCharacter(str) {
                throw InvalidParamsError(message: "Invalid params: text contains disallowed control characters")
            }
            text = str
        }

        var clearFirst = false
        if let rawClear = arguments["clearFirst"] {
            guard let parsed = strictBool(rawClear) else {
                throw InvalidParamsError(message: "Invalid params: clearFirst must be a boolean")
            }
            clearFirst = parsed
        }

        var submit = false
        if let rawSubmit = arguments["submit"] {
            guard let parsed = strictBool(rawSubmit) else {
                throw InvalidParamsError(message: "Invalid params: submit must be a boolean")
            }
            submit = parsed
        }

        var combo: String? = nil
        if let rawCombo = arguments["combo"] {
            guard let str = rawCombo as? String else {
                throw InvalidParamsError(message: "Invalid params: combo must be a string")
            }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, case .success = SafetyGuard.parseHotkey(trimmed) else {
                throw InvalidParamsError(message: "Invalid params: invalid hotkey combo '\(str)'")
            }
            combo = trimmed
        }

        let label = try optionalString(arguments["label"], name: "label")
        let detail = try optionalString(arguments["detail"], name: "detail")
        let targetApp = try optionalString(arguments["targetApp"], name: "targetApp")

        switch action {
        case "click", "hover":
            guard controlId != nil || (x != nil && y != nil) else {
                throw InvalidParamsError(message: "Invalid params: \(action) requires controlId or both x and y")
            }
        case "scroll":
            guard direction != nil else {
                throw InvalidParamsError(message: "Invalid params: scroll requires direction (up, down, left, right)")
            }
        case "type":
            guard let textValue = text else {
                throw InvalidParamsError(message: "Invalid params: type requires text")
            }
            guard !textValue.isEmpty || clearFirst || submit else {
                throw InvalidParamsError(message: "Invalid params: type requires non-empty text unless clearFirst or submit is true")
            }
        case "hotkey":
            guard combo != nil else {
                throw InvalidParamsError(message: "Invalid params: hotkey requires combo")
            }
        default:
            break
        }

        return ActionRequest(
            action: action,
            dryRun: dryRun,
            controlId: controlId,
            x: x,
            y: y,
            button: button,
            clickCount: clickCount,
            modifiers: modifiers,
            direction: direction,
            amount: amount,
            text: text,
            clearFirst: clearFirst,
            submit: submit,
            combo: combo,
            label: label,
            detail: detail,
            targetApp: targetApp
        )
    }

    private static func canonicalHotkeyString(_ combo: String) -> String? {
        guard case .success(let parsed) = SafetyGuard.parseHotkey(combo) else {
            return nil
        }
        var parts: [String] = []
        if parsed.modifiers.contains(.command) { parts.append("cmd") }
        if parsed.modifiers.contains(.control) { parts.append("ctrl") }
        if parsed.modifiers.contains(.option) { parts.append("opt") }
        if parsed.modifiers.contains(.shift) { parts.append("shift") }
        parts.append(parsed.canonicalKey)
        return parts.joined(separator: "+")
    }

    private static func containsDisallowedControlCharacter(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x0A || v == 0x0D {
                continue
            }
            if v < 0x20 || (v >= 0x7F && v <= 0x9F) {
                return true
            }
        }
        return false
    }

    private static func isValidRequestID(_ value: Any) -> Bool {
        if value is NSNull { return true }
        if value is String { return true }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return false
            }
            return number.doubleValue.isFinite
        }
        return false
    }

    private static func trimASCIIWhitespace(_ data: Data) -> Data {
        func isASCIIWhitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
        }
        var start = data.startIndex
        var end = data.endIndex
        while start < end && isASCIIWhitespace(data[start]) {
            start = data.index(after: start)
        }
        while end > start && isASCIIWhitespace(data[data.index(before: end)]) {
            end = data.index(before: end)
        }
        return start == end ? Data() : Data(data[start..<end])
    }

    private static func optionalString(_ raw: Any?, name: String) throws -> String? {
        guard let raw else { return nil }
        guard let str = raw as? String else {
            throw InvalidParamsError(message: "Invalid params: \(name) must be a string")
        }
        return str
    }

    private static func strictBool(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return nil
        }
        return number.boolValue
    }

    private static func strictInt(_ value: Any) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        if CFNumberIsFloatType(number) { return nil }
        let int64 = number.int64Value
        guard int64 >= Int64(Int.min), int64 <= Int64(Int.max) else {
            return nil
        }
        return Int(int64)
    }

    private static func isSecureControl(role: String) -> Bool {
        let lower = role.lowercased()
        return lower == "axsecuretextfield" || lower.contains("secure")
    }

    // MARK: - JSON-RPC Response Builders

    private static func successResponse(id: Any, result: [String: Any]) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
    }

    private static func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message
            ]
        ]
    }

    private static func toolResultResponse(id: Any, payload: [String: Any], isError: Bool) -> [String: Any] {
        let jsonText: String
        if let data = serializeJSON(payload), let text = String(data: data, encoding: .utf8) {
            jsonText = text
        } else {
            jsonText = "{\"ok\":false,\"error\":\"serialization_failed\"}"
        }
        let result: [String: Any] = [
            "content": [
                [
                    "type": "text",
                    "text": jsonText
                ]
            ],
            "isError": isError
        ]
        return successResponse(id: id, result: result)
    }

    private static func serializeJSON(_ object: Any) -> Data? {
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    @discardableResult
    private static func writeAll(_ data: Data, to handle: FileHandle) -> Bool {
        guard !data.isEmpty else { return true }
        let fd = handle.fileDescriptor
        guard fd >= 0 else { return false }
        return data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var written = 0
            while written < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    // MARK: - Tool JSON Schemas

    static let toolDefinitions: [[String: Any]] = [
        [
            "name": "groudig_doctor",
            "description": "Check macOS permissions (Accessibility, Screen Recording, Microphone), PrivacyShield status, and local InterfaceMemory readiness.",
            "inputSchema": [
                "type": "object",
                "properties": [String: Any](),
                "additionalProperties": false
            ]
        ],
        [
            "name": "groudig_observe_window",
            "description": "Observe the frontmost application window metadata and numbered Accessibility controls. Strictly gated by PrivacyShield and never returns raw password values.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "maxControls": [
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 140,
                        "description": "Maximum number of numbered AX controls to include (default 60)."
                    ]
                ],
                "additionalProperties": false
            ]
        ],
        [
            "name": "groudig_plan_action",
            "description": "Plan or execute a desktop action (click, hover, scroll, type, hotkey) with PrivacyShield and SafetyGuard enforcement. Defaults to dryRun=true; live execution requires explicit dryRun=false and blocks risky actions.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["click", "hover", "scroll", "type", "hotkey"],
                        "description": "Desktop action type."
                    ],
                    "dryRun": [
                        "type": "boolean",
                        "default": true,
                        "description": "Defaults to true (plan only). Pass false explicitly for live execution."
                    ],
                    "controlId": [
                        "type": "integer",
                        "minimum": 0,
                        "description": "Numbered control ID from groudig_observe_window."
                    ],
                    "x": [
                        "type": "integer",
                        "minimum": 0,
                        "maximum": 1000,
                        "description": "Normalized window X coordinate (0-1000)."
                    ],
                    "y": [
                        "type": "integer",
                        "minimum": 0,
                        "maximum": 1000,
                        "description": "Normalized window Y coordinate (0-1000)."
                    ],
                    "button": [
                        "type": "string",
                        "enum": ["left", "right"],
                        "default": "left",
                        "description": "Mouse button for click actions."
                    ],
                    "clickCount": [
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 3,
                        "default": 1,
                        "description": "Click count (1-3) for click actions."
                    ],
                    "modifiers": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Optional modifier keys for click actions (cmd, ctrl, opt, shift)."
                    ],
                    "direction": [
                        "type": "string",
                        "enum": ["up", "down", "left", "right"],
                        "description": "Scroll direction for scroll actions."
                    ],
                    "amount": [
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 12,
                        "default": 3,
                        "description": "Scroll amount (1-12) for scroll actions."
                    ],
                    "text": [
                        "type": "string",
                        "description": "Text to type for type actions."
                    ],
                    "clearFirst": [
                        "type": "boolean",
                        "default": false,
                        "description": "Whether to replace existing input text before typing."
                    ],
                    "submit": [
                        "type": "boolean",
                        "default": false,
                        "description": "Whether to press Return after typing."
                    ],
                    "combo": [
                        "type": "string",
                        "description": "Shortcut combo for hotkey actions (e.g. 'cmd+c')."
                    ],
                    "label": [
                        "type": "string",
                        "description": "Optional human-readable target label."
                    ],
                    "detail": [
                        "type": "string",
                        "description": "Optional intent description inspected by SafetyGuard."
                    ],
                    "targetApp": [
                        "type": "string",
                        "description": "Optional target app name or bundle ID checked by PrivacyShield."
                    ]
                ],
                "required": ["action"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "groudig_list_routes",
            "description": "List learned local InterfaceMemory route summaries (read-only fingerprint metadata; never exposes screenshots, text, or coordinates).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "bundle": [
                        "type": "string",
                        "description": "Optional bundle identifier filter."
                    ],
                    "limit": [
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 100,
                        "default": 50,
                        "description": "Maximum number of route summaries to return."
                    ]
                ],
                "additionalProperties": false
            ]
        ]
    ]
}

// MARK: - Thread-safe Stdio Loop State

private final class ResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    func set(_ value: Data?) {
        lock.lock()
        data = value
        lock.unlock()
    }

    func take() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let out = data
        data = nil
        return out
    }
}

private final class StdioLoopState: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var finished = false

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    func markFinished() {
        lock.lock()
        let shouldSignal = !finished
        finished = true
        lock.unlock()
        if shouldSignal {
            semaphore.signal()
        }
    }

    func waitUntilFinished() {
        semaphore.wait()
    }
}

// MARK: - Live Desktop / Privacy / Memory Bridge

@MainActor
private enum LiveDesktopBridge {
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func doctor() -> GroudigMCPServer.DoctorReport {
        let ax = AXIsProcessTrusted()
        let screen = CGPreflightScreenCaptureAccess()
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let shield = PrivacyShield.shared.enabled
        let memEnabled = InterfaceMemory.shared.enabled
        let routeCount = InterfaceMemory.shared.routes.count

        var notes: [String] = []
        if !ax { notes.append("Accessibility permission is not granted.") }
        if !screen { notes.append("Screen Recording permission is not granted.") }
        if !mic { notes.append("Microphone permission is not granted (not required for MCP desktop tools).") }
        if !shield { notes.append("PrivacyShield is currently disabled.") }

        return GroudigMCPServer.DoctorReport(
            accessibilityGranted: ax,
            screenCaptureGranted: screen,
            microphoneGranted: mic,
            privacyShieldEnabled: shield,
            interfaceMemoryEnabled: memEnabled,
            routeCount: routeCount,
            notes: notes
        )
    }

    static func privacyBlockReason(appName: String, bundleID: String, windowTitle: String) -> String? {
        let shield = PrivacyShield.shared
        guard shield.enabled else { return nil }

        let trimmedBundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)

        if let reason = shield.blockReason(
            appName: trimmedApp.isEmpty ? nil : trimmedApp,
            bundleID: trimmedBundle.isEmpty ? nil : trimmedBundle,
            windowTitle: windowTitle
        ) {
            return reason
        }

        if let running = NSWorkspace.shared.runningApplications.first(where: { app in
            if !trimmedBundle.isEmpty,
               app.bundleIdentifier?.caseInsensitiveCompare(trimmedBundle) == .orderedSame {
                return true
            }
            if !trimmedApp.isEmpty,
               app.localizedName?.caseInsensitiveCompare(trimmedApp) == .orderedSame {
                return true
            }
            return false
        }), let reason = shield.blockReason(app: running, windowTitle: windowTitle) {
            return reason
        }

        return nil
    }

    static func currentWindowPrivacyBlockReason() -> String? {
        let shield = PrivacyShield.shared
        guard shield.enabled else { return nil }

        guard let front = NSWorkspace.shared.frontmostApplication else {
            return "隐私保护已拦截：无法确认前台应用，按安全策略拒绝访问"
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if front.processIdentifier == selfPID {
            return nil
        }

        if let appBlock = shield.blockReason(app: front, windowTitle: "") {
            return appBlock
        }

        guard AXIsProcessTrusted() else {
            return "隐私保护已拦截：未授予辅助功能权限，无法核验前台窗口标题"
        }

        switch focusedWindowTitleLookup(for: front.processIdentifier) {
        case .title(let title):
            if let reason = shield.blockReason(app: front, windowTitle: title) {
                return reason
            }
            if title.isEmpty, let cgTitle = frontmostCGWindowTitle(for: front.processIdentifier), !cgTitle.isEmpty {
                return shield.blockReason(app: front, windowTitle: cgTitle)
            }
            return nil
        case .noWindow:
            if let cgTitle = frontmostCGWindowTitle(for: front.processIdentifier) {
                return shield.blockReason(app: front, windowTitle: cgTitle)
            }
            return nil
        case .failed:
            if let cgTitle = frontmostCGWindowTitle(for: front.processIdentifier), !cgTitle.isEmpty {
                return shield.blockReason(app: front, windowTitle: cgTitle)
            }
            return "隐私保护已拦截：无法读取前台窗口标题，按安全策略拒绝访问"
        }
    }

    static func observeWindow(maxControls: Int) async throws -> GroudigMCPServer.WindowObservation {
        if let block = currentWindowPrivacyBlockReason() {
            let front = NSWorkspace.shared.frontmostApplication
            return GroudigMCPServer.WindowObservation(
                appName: front?.localizedName ?? "",
                bundleID: front?.bundleIdentifier ?? "",
                windowTitle: front.flatMap { focusedWindowTitle(for: $0.processIdentifier) } ?? "",
                windowID: nil,
                width: 0,
                height: 0,
                controls: [],
                privacyBlockReason: block
            )
        }

        let snapshot = try await DesktopEngine.shared.capture(windowOnly: true)
        let bundleID = snapshot.app?.bundleIdentifier ?? ""
        if let block = PrivacyShield.shared.blockReason(app: snapshot.app, windowTitle: snapshot.windowTitle) {
            return GroudigMCPServer.WindowObservation(
                appName: snapshot.appName,
                bundleID: bundleID,
                windowTitle: snapshot.windowTitle,
                windowID: snapshot.windowID,
                width: Int(snapshot.cgRect.width),
                height: Int(snapshot.cgRect.height),
                controls: [],
                privacyBlockReason: block
            )
        }

        let inputRoles: Set<String> = ["input", "text", "search", "combo"]
        var controls: [GroudigMCPServer.ObservedControl] = []
        controls.reserveCapacity(min(snapshot.hits.count, maxControls))

        for (index, hit) in snapshot.hits.prefix(maxControls).enumerated() {
            let point = index < snapshot.points.count ? snapshot.points[index] : [index, 0, 0]
            let nx = point.count >= 2 ? point[1] : 0
            let ny = point.count >= 3 ? point[2] : 0

            let axRole = axString(hit.node, kAXRoleAttribute) ?? ""
            let axSubrole = axString(hit.node, kAXSubroleAttribute) ?? ""
            let isSecure = axRole == "AXSecureTextField" || axSubrole == "AXSecureTextField"

            let safeLabel: String
            if isSecure {
                safeLabel = "[redacted]"
            } else if inputRoles.contains(hit.role) {
                // Never read kAXValueAttribute for input fields over MCP so typed secrets are never exposed.
                safeLabel = safeMetadataLabel(for: hit.node) ?? hit.role
            } else {
                safeLabel = hit.label
            }

            controls.append(
                GroudigMCPServer.ObservedControl(
                    id: index,
                    role: isSecure ? "secure" : hit.role,
                    label: safeLabel,
                    x: nx,
                    y: ny,
                    isSecure: isSecure
                )
            )
        }

        return GroudigMCPServer.WindowObservation(
            appName: snapshot.appName,
            bundleID: bundleID,
            windowTitle: snapshot.windowTitle,
            windowID: snapshot.windowID,
            width: Int(snapshot.cgRect.width),
            height: Int(snapshot.cgRect.height),
            controls: controls,
            privacyBlockReason: nil
        )
    }

    static func executeAction(_ request: GroudigMCPServer.ActionRequest) async throws -> GroudigMCPServer.ActionExecutionOutcome {
        if let block = currentWindowPrivacyBlockReason() {
            return .blocked(code: "privacy_blocked", reason: block)
        }

        let snapshot = try await DesktopEngine.shared.capture(windowOnly: true)
        if let block = PrivacyShield.shared.blockReason(app: snapshot.app, windowTitle: snapshot.windowTitle) {
            return .blocked(code: "privacy_blocked", reason: block)
        }

        var matchedHit: DesktopHit? = nil
        if let controlId = request.controlId {
            guard controlId >= 0, controlId < snapshot.hits.count else {
                throw Problem("controlId \(controlId) out of range (0..<\(snapshot.hits.count))")
            }
            let hit = snapshot.hits[controlId]
            if let risk = SafetyGuard.riskReason(action: request.action, detail: hit.label) {
                return .blocked(code: "confirmation_required", reason: risk)
            }
            matchedHit = hit
        }

        let stripFrame = NSRect(
            x: snapshot.cgRect.midX,
            y: DesktopEngine.primaryDisplayMaxY - snapshot.cgRect.minY,
            width: 1,
            height: 1
        )
        let actionLabel = request.label ?? matchedHit?.label ?? request.action

        switch request.action {
        case "click":
            let point: CGPoint
            if let hit = matchedHit {
                point = hit.cgCenter
            } else if let x = request.x, let y = request.y {
                point = snapshot.cgPoint(normX: x, normY: y)
            } else {
                throw Problem("click requires controlId or coordinates")
            }
            let btn: MouseActionButton = request.button == "right" ? .right : .left
            try await DesktopEngine.shared.performClick(
                at: point,
                app: snapshot.app,
                hit: matchedHit,
                windowID: snapshot.windowID,
                button: btn,
                clickCount: request.clickCount,
                modifiers: request.modifiers,
                label: actionLabel,
                stripFrame: stripFrame
            )

        case "hover":
            let point: CGPoint
            if let hit = matchedHit {
                point = hit.cgCenter
            } else if let x = request.x, let y = request.y {
                point = snapshot.cgPoint(normX: x, normY: y)
            } else {
                throw Problem("hover requires controlId or coordinates")
            }
            try await DesktopEngine.shared.performHover(
                at: point,
                app: snapshot.app,
                windowID: snapshot.windowID,
                label: actionLabel,
                stripFrame: stripFrame
            )

        case "scroll":
            let point: CGPoint
            if let hit = matchedHit {
                point = hit.cgCenter
            } else if let x = request.x, let y = request.y {
                point = snapshot.cgPoint(normX: x, normY: y)
            } else {
                point = snapshot.cgPoint(normX: 500, normY: 500)
            }
            try await DesktopEngine.shared.performScroll(
                at: point,
                app: snapshot.app,
                windowID: snapshot.windowID,
                direction: request.direction ?? "down",
                amount: request.amount,
                stripFrame: stripFrame
            )

        case "type":
            let point: CGPoint?
            if let hit = matchedHit {
                point = hit.cgCenter
            } else if let x = request.x, let y = request.y {
                point = snapshot.cgPoint(normX: x, normY: y)
            } else {
                point = nil
            }
            try await DesktopEngine.shared.performType(
                text: request.text ?? "",
                at: point,
                app: snapshot.app,
                hit: matchedHit,
                windowID: snapshot.windowID,
                clearFirst: request.clearFirst,
                submit: request.submit,
                stripFrame: stripFrame
            )

        case "hotkey":
            try await DesktopEngine.shared.performHotkey(
                request.combo ?? "",
                app: snapshot.app,
                windowID: snapshot.windowID
            )

        default:
            throw Problem("Unsupported action: \(request.action)")
        }

        let summary = "Executed \(request.planSummary)"
        ActionJournal.shared.record(
            appName: snapshot.appName,
            bundleID: snapshot.app?.bundleIdentifier,
            actionType: "mcp.\(request.action)",
            summary: summary,
            undoHint: request.action == "type" ? .hotkey("cmd+z") : .none
        )
        return .succeeded(summary)
    }

    static func listRoutes(bundle: String?, limit: Int) -> GroudigMCPServer.RouteListResult {
        let memory = InterfaceMemory.shared
        let filtered: [InterfaceMemory.Route]
        if let bundle, !bundle.isEmpty {
            filtered = memory.routes.filter { $0.bundle.caseInsensitiveCompare(bundle) == .orderedSame }
        } else {
            filtered = memory.routes
        }
        let summaries = filtered.prefix(limit).map { route in
            GroudigMCPServer.RouteSummary(
                bundle: route.bundle,
                goalDigestPrefix: String(route.goal.prefix(12)),
                stepCount: route.steps.count,
                uses: route.uses,
                updatedAt: isoFormatter.string(from: route.updated)
            )
        }
        return GroudigMCPServer.RouteListResult(
            enabled: memory.enabled,
            totalCount: filtered.count,
            routes: summaries
        )
    }

    private enum WindowTitleLookup {
        case title(String)
        case noWindow
        case failed
    }

    private static func focusedWindowTitleLookup(for pid: pid_t) -> WindowTitleLookup {
        guard AXIsProcessTrusted() else { return .failed }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.25)

        var value: CFTypeRef?
        let focusedErr = AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &value)
        let winRef: CFTypeRef?
        if focusedErr == .success, let v = value {
            winRef = v
        } else if focusedErr == .noValue || focusedErr == .attributeUnsupported {
            var mainValue: CFTypeRef?
            let mainErr = AXUIElementCopyAttributeValue(root, kAXMainWindowAttribute as CFString, &mainValue)
            if mainErr == .success, let mv = mainValue {
                winRef = mv
            } else if mainErr == .noValue || mainErr == .attributeUnsupported {
                return .noWindow
            } else {
                return .failed
            }
        } else {
            return .failed
        }

        guard let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else { return .failed }
        let win = winRef as! AXUIElement
        var titleValue: CFTypeRef?
        let titleErr = AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleValue)
        if titleErr == .success {
            return .title((titleValue as? String) ?? "")
        }
        if titleErr == .noValue || titleErr == .attributeUnsupported {
            return .title("")
        }
        return .failed
    }

    private static func focusedWindowTitle(for pid: pid_t) -> String? {
        if case .title(let title) = focusedWindowTitleLookup(for: pid) {
            return title
        }
        return nil
    }

    private static func frontmostCGWindowTitle(for pid: pid_t) -> String? {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for row in rows {
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let layer = row[kCGWindowLayer as String] as? Int,
                  layer == 0 else { continue }
            if let name = row[kCGWindowName as String] as? String {
                return name
            }
        }
        return nil
    }

    private static func axString(_ node: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func safeMetadataLabel(for node: AXUIElement) -> String? {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXIdentifierAttribute] {
            if let s = axString(node, key) {
                let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    return String(clean.prefix(32))
                }
            }
        }
        return nil
    }
}
