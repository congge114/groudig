import AppKit
import Combine
import CryptoKit

/// A route stores fingerprints, never a screenshot, command, field value or coordinate.
/// Only He can select an action. Suggestions refer to IDs in the current AX snapshot.
@MainActor
final class InterfaceMemory: ObservableObject {
    static let shared = InterfaceMemory()
    static let jitMinUses = 2
    private static let preference = "GroudigLearnInterfaces"
    private static let limit = 100
    private static let lifetime: TimeInterval = 90 * 86400
    private static let roles: Set<String> = ["btn","radio","chk","link","tab","pop","menu","item","fold"]
    private static let jitDisallowedPattern = #"不|别|取消|如果|但是|然后|再|而是|先|暂停|撤销|除了|并且|或者|也许|等一下|输入|填入|键入|写|发送|发给|提交|删除|付款|转账|下单|确认|同意|允许|授权|退出|关闭|重置|清除|密码|验证码|\b(send|submit|delete|pay|confirm|cancel|stop|type|password)\b"#

    struct DistilledClick: Equatable, Sendable {
        let controlID: Int
        let uses: Int
        let bundle: String
    }

    struct Step: Codable, Equatable {
        let page: String
        let target: String
    }
    struct Route: Codable {
        let bundle: String
        let goal: String
        let steps: [Step]
        var uses: Int
        var updated: Date
        var journalID: UUID
    }
    private struct Archive: Codable {
        let salt: UUID
        let routes: [Route]
    }
    struct Page {
        let bundle: String
        let signature: String
        let keys: [Int:String]
        let window: CGWindowID

        func step(_ id: Int) -> Step? {
            guard let key=keys[id],keys.values.filter({$0==key}).count==1 else {return nil}
            return Step(page:signature,target:key)
        }
    }

    /// These candidates live only as long as one uninterrupted planner invocation.
    struct Trial {
        let generation: Int
        var bundle: String?
        var window: CGWindowID?
        var steps = [Step]()
        var lastRecord: UUID?
        var invalid = false

        mutating func add(page: Page?, id: Int?, changed: Bool, journalID: UUID) {
            guard !invalid,changed,let page,let id,let step=page.step(id),
                  bundle == nil || bundle == page.bundle, window == nil || window == page.window,
                  steps.count < 12,!steps.contains(step) else {invalid=true;return}
            bundle=page.bundle
            window=page.window
            steps.append(step)
            lastRecord=journalID
        }
    }

    private let file: URL
    private let defaults: UserDefaults
    private var salt: UUID
    private(set) var generation=0
    private var deferredClears: [String?]?
    @Published private(set) var routes: [Route]
    @Published private(set) var storageError=false
    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled,forKey:Self.preference)
            generation+=1
        }
    }

    init(file: URL?=nil, defaults: UserDefaults = .standard) {
        let base=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let url=file ?? base.appendingPathComponent("Groudig/interface-routes-v1.json")
        self.file=url
        self.defaults=defaults
        enabled=defaults.object(forKey:Self.preference) as? Bool ?? true
        let archive=(try? Data(contentsOf:url)).flatMap {try? JSONDecoder().decode(Archive.self,from:$0)}
        salt=archive?.salt ?? UUID()
        routes=Array((archive?.routes ?? []).filter {Self.fresh($0)}.prefix(Self.limit))
        if archive?.routes.count != nil,archive?.routes.count != routes.count {persist()}
    }

    private static func fresh(_ route:Route) -> Bool {
        let age=Date().timeIntervalSince(route.updated)
        return route.uses > 0 && age >= 0 && age < lifetime && !route.steps.isEmpty && route.steps.count <= 12
    }

    private func digest(_ value:String) -> String {
        Data(SHA256.hash(data:Data((salt.uuidString+value).utf8))).base64EncodedString()
    }

    func page(_ frame:DesktopSnapshot) -> Page? {
        let shield=PrivacyShield.shared
        guard enabled,shield.enabled,!frame.isFullScreen,let window=frame.windowID,
              let app=frame.app,!app.isTerminated,let bundle=app.bundleIdentifier,!bundle.isEmpty,
              !shield.isTemporarilyAllowed(bundleID:bundle),
              shield.blockReason(app:app,windowTitle:frame.windowTitle)==nil else {return nil}
        let version=app.bundleURL.flatMap {Bundle(url:$0)?.object(forInfoDictionaryKey:"CFBundleVersion") as? String} ?? ""
        return page(bundle:bundle,version:version,window:window,controls:frame.hits.map {($0.role,$0.label)})
    }

    func page(bundle:String,version:String,window:CGWindowID,controls:[(String,String)]) -> Page? {
        guard enabled,!bundle.isEmpty else {return nil}
        var keys=[Int:String]()
        for (id,control) in controls.enumerated() {
            let (role,name)=control
            let label=name.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
            guard Self.roles.contains(role),!label.isEmpty,label != role,
                  label.count < 32,SafetyGuard.riskReason(action:"click",detail:label)==nil else {continue}
            keys[id]=digest(bundle+"\0"+role+"\0"+label)
        }
        guard !keys.isEmpty else {return nil}
        // A reordered toolbar is the same page. A renamed or missing anchor isn't.
        let signature=digest(bundle+"\0"+version+"\0"+keys.values.sorted().joined())
        return Page(bundle:bundle,signature:signature,keys:keys,window:window)
    }

    private func goalKey(_ words:String) -> String? {
        let key=Session.requestKey(words)
        guard !key.isEmpty,SafetyGuard.riskReason(action:"click",detail:words)==nil else {return nil}
        return digest("goal\0"+key)
    }

    static func isJITEligiblePhrase(_ words: String) -> Bool {
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.lowercased().contains("[unk]"),
              SafetyGuard.riskReason(action: "click", detail: words) == nil else {
            return false
        }
        return trimmed.range(of: jitDisallowedPattern, options: [.regularExpression, .caseInsensitive]) == nil
    }

    func distilledClick(for page: Page?, words: String, alternative: String? = nil) -> DistilledClick? {
        guard enabled, let page, Self.isJITEligiblePhrase(words) else { return nil }
        if let alt = alternative, !alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard Self.isJITEligiblePhrase(alt),
                  Session.requestKey(alt) == Session.requestKey(words) else {
                return nil
            }
        }
        guard let goal = goalKey(words) else { return nil }
        let matches = routes.filter { route in
            route.bundle == page.bundle
                && route.goal == goal
                && Self.fresh(route)
                && route.steps.count == 1
                && route.steps[0].page == page.signature
        }
        let targets = Set(matches.map { $0.steps[0].target })
        guard targets.count == 1,
              let key = targets.first,
              let maxUses = matches.map(\.uses).max(),
              maxUses >= Self.jitMinUses else {
            return nil
        }
        let matchingIDs = page.keys.filter { $0.value == key }.map(\.key)
        guard matchingIDs.count == 1,
              let id = matchingIDs.first,
              page.step(id) != nil else {
            return nil
        }
        return DistilledClick(controlID: id, uses: maxUses, bundle: page.bundle)
    }

    // @Published notifies before storing the new value. Apply subscriber clears after that store.
    @discardableResult
    private func publishAndPersist(_ update: () -> Void) -> Bool {
        let gen = generation
        deferredClears = []
        update()
        let clears = deferredClears ?? []
        deferredClears = nil
        for bundle in clears { clear(bundle: bundle) }
        guard generation == gen else { return false }
        persist()
        return !storageError
    }

    func recordJITOutcome(page: Page?, words: String, controlID: Int, succeeded: Bool) {
        guard let page, let step = page.step(controlID), let goal = goalKey(words) else { return }
        let expectedSteps = [step]
        if succeeded {
            guard enabled else { return }
            guard let idx = routes.firstIndex(where: {
                $0.bundle == page.bundle && $0.goal == goal && $0.steps == expectedSteps
            }) else { return }
            var updatedRoute = routes[idx]
            updatedRoute.uses = updatedRoute.uses < Int.max ? updatedRoute.uses + 1 : Int.max
            updatedRoute.updated = Date()
            publishAndPersist { routes[idx] = updatedRoute }
        } else {
            let remaining = routes.filter {
                $0.bundle != page.bundle || $0.goal != goal || $0.steps != expectedSteps
            }
            guard remaining.count != routes.count else { return }
            generation += 1
            publishAndPersist { routes = remaining }
        }
    }

    func suggestion(for page:Page?, words:String, after prefix:[Step]) -> Int? {
        guard enabled,let page,let goal=goalKey(words) else {return nil}
        let matches=routes.filter { route in
            route.bundle==page.bundle && route.goal==goal && Self.fresh(route)
                && route.steps.count>prefix.count && route.steps.starts(with:prefix)
                && route.steps[prefix.count].page==page.signature
        }
        let targets=Set(matches.map {$0.steps[prefix.count].target})
        guard targets.count==1,let key=targets.first,let id=page.keys.first(where:{$0.value==key})?.key,
              page.step(id) != nil else {return nil}
        return id
    }

    @discardableResult
    func finish(_ trial:Trial, words:String, result:Page?, verified:Bool) -> Bool {
        guard enabled,verified,!trial.invalid,trial.generation==generation,
              let result,trial.bundle==result.bundle,trial.window==result.window,
              let id=trial.lastRecord,!trial.steps.isEmpty,let goal=goalKey(words) else {return false}
        var updatedRoutes = routes.filter(Self.fresh)
        var uses=1
        if let old=updatedRoutes.firstIndex(where:{$0.bundle==result.bundle && $0.goal==goal && $0.steps==trial.steps}) {
            let oldUses = updatedRoutes.remove(at: old).uses
            uses = oldUses < Int.max ? oldUses + 1 : Int.max
        }
        updatedRoutes.insert(Route(bundle:result.bundle,goal:goal,steps:trial.steps,uses:uses,updated:Date(),journalID:id),at:0)
        return publishAndPersist { routes = Array(updatedRoutes.prefix(Self.limit)) }
    }

    func undo(_ record:UUID) {
        guard routes.contains(where:{$0.journalID==record}) else {return}
        routes.removeAll {$0.journalID==record}
        persist()
    }

    func clear(bundle:String?=nil) {
        if deferredClears != nil {
            deferredClears?.append(bundle)
            return
        }
        generation+=1
        routes.removeAll {bundle==nil || $0.bundle==bundle}
        if routes.isEmpty {salt=UUID()}
        persist()
    }

    private func persist() {
        do {
            let fm=FileManager.default
            if routes.isEmpty {
                if fm.fileExists(atPath:file.path) {try fm.removeItem(at:file)}
            } else {
                try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
                let data=try JSONEncoder().encode(Archive(salt:salt,routes:routes))
                try data.write(to:file,options:.atomic)
                try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
            }
            storageError=false
        } catch {storageError=true}
    }
}
