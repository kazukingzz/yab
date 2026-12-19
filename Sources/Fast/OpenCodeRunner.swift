import Foundation

/// OpenCode, signed in with the model providers it was set up with in
/// OpenCode itself. A chat runs `opencode run` once a turn, with every tool
/// off by the config it is given (`--standalone` reads that config, not a
/// background server's): it reaches no shell, file or web. Tasks with Yab's
/// tools don't run on it yet.
@MainActor
enum OpenCodeRunner {
    nonisolated static let connectionKey = "agents.opencode.connected"
    nonisolated static var connected: Bool { Store.settings.bool(forKey: connectionKey) }
    nonisolated static let modelsKey = "agents.opencode.models"
    nonisolated static let noTools = #"{"tools":{"*":false}}"#
    static var models: [AgentModel] { parseModels(Store.settings.string(forKey: modelsKey) ?? "") }

    nonisolated static let workingKey = "agents.opencode.working"

    /// The model that last answered a turn that named none.
    static func remember(_ model: String) {
        Store.settings.set(model, forKey: workingKey)
    }

    /// The models a turn that names none tries, in turn: the one that last
    /// answered, then `opencode models`' order. Which ones an account may
    /// reach depends on its privacy settings (provider.invalid-request), so
    /// the first that answers is the one kept.
    static func candidates(_ model: String?, list: [AgentModel]? = nil,
                           working: String? = Store.settings.string(forKey: workingKey)) -> [String] {
        if let model, !model.isEmpty { return [model] }
        var seen: Set<String> = []
        return ([working].compactMap { $0 } + (list ?? models).map(\.model)).filter { seen.insert($0).inserted }
    }

    /// `opencode models`: one provider/model per line.
    static func parseModels(_ text: String) -> [AgentModel] {
        var seen: Set<String> = []
        return text.components(separatedBy: .newlines).compactMap { line in
            let id = line.trimmingCharacters(in: .whitespaces)
            guard id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._:/-]*$"#, options: .regularExpression) != nil,
                  seen.insert(id).inserted else { return nil }
            return AgentModel(cli: "opencode", model: id, name: id, about: "", efforts: [])
        }
    }

    /// One answer with no tools, for PlanText's words: one turn in the
    /// helper's own folder, on the model given or else the first candidate
    /// that answers. "" when none does or each takes past `limit`.
    static func once(binary: String, message: String, model: String? = nil, candidates list: [String]? = nil,
                     environment: [String: String], room: URL, limit: Double = 120,
                     permit: ProviderLaunchPermit? = nil) async -> String {
        guard let permit, permit.valid else { return "" }
        let tries = model.map { [$0] } ?? list ?? candidates(nil)
        for tried in tries.prefix(4) {
            let words = await answer(binary: binary, message: message, model: tried, environment: environment,
                                     room: room, limit: limit, permit: permit)
            if !words.isEmpty {
                if model == nil { remember(tried) }
                return words
            }
        }
        return ""
    }

    private static func answer(binary: String, message: String, model: String, environment: [String: String], room: URL,
                               limit: Double, permit: ProviderLaunchPermit) async -> String {
        try? FileManager.default.createDirectory(at: room, withIntermediateDirectories: true)
        var environment = environment
        environment["OPENCODE_CONFIG_CONTENT"] = noTools
        let arguments = ["run", "--standalone", "--format", "json", "--model", model, "--", message]
        final class Heard { var answer = ""; var failed = false; var over = false }
        let heard = Heard()
        return await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
            let turn = OpenCodeRun { event in
                switch event {
                case .text(let text): heard.answer += text
                case .failed: heard.failed = true
                case .session: break
                }
            }
            let finish = { (words: String) in
                guard !heard.over else { return }
                heard.over = true
                turn.stop()
                done.resume(returning: words)
            }
            turn.exited = { code in finish(code == 0 && !heard.failed ? heard.answer : "") }
            do {
                try turn.start(binary: binary, arguments: arguments, environment: environment, directory: room, permit: permit)
            } catch {
                finish("")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + limit) {
                MainActor.assumeIsolated { finish("") }
            }
        }
    }

    static func refresh(binary: String, env: [String: String], permit: ProviderLaunchPermit?) async {
        guard let permit, permit.valid else { return }
        let result = await Shell.timed(binary, ["models"], env: env, permit: permit)
        guard permit.valid, result.code == 0, !parseModels(result.output).isEmpty else { return }
        AgentSetupModel.shared.objectWillChange.send()
        Store.settings.set(result.output, forKey: modelsKey)
    }
}

/// One turn of OpenCode: its events as its JSON lines arrive.
@MainActor
final class OpenCodeRun {
    enum Event {
        case session(String)
        case text(String)
        case failed(String)
    }

    struct Failure: LocalizedError {
        let text: String
        init(_ text: String) { self.text = text }
        var errorDescription: String? { text }
    }

    /// Once, when the turn's process is gone and every event delivered, or
    /// stopped. The exit code, or -1 when stopped.
    var exited: ((Int32) -> Void)?
    private let receive: (Event) -> Void
    private var process: Process?
    private var generation = UUID()
    private var buffer = Data()
    private var over = false

    var child: Process? { process }

    init(receive: @escaping (Event) -> Void) {
        self.receive = receive
    }

    func start(binary: String, arguments: [String], environment: [String: String], directory: URL,
               permit: ProviderLaunchPermit?) throws {
        guard let permit, permit.valid else { throw Failure(ProviderConsent.refusal) }
        let child = Process(), out = Pipe(), errors = Pipe()
        child.executableURL = ProcessLaunch.executableURL(binary)
        child.arguments = arguments
        child.environment = environment
        child.currentDirectoryURL = directory
        child.standardOutput = out
        child.standardError = errors
        child.standardInput = FileHandle.nullDevice
        let generation = UUID()
        self.generation = generation
        over = false
        buffer = Data()
        let drained = DispatchGroup()
        drained.enter()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { drained.leave() }
            while true {
                let data = out.fileHandleForReading.availableData
                if data.isEmpty { break }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.generation == generation else { return }
                        self.consume(data)
                    }
                }
            }
        }
        DispatchQueue.global(qos: .utility).async {
            _ = errors.fileHandleForReading.readDataToEndOfFile()
        }
        child.terminationHandler = { [weak self] ended in
            drained.notify(queue: .main) {
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation else { return }
                    self.process = nil
                    self.exit(ended.terminationStatus)
                }
            }
        }
        do { guard try permit.start(child) else { throw Failure(ProviderConsent.refusal) } }
        catch {
            try? out.fileHandleForWriting.close()
            try? errors.fileHandleForWriting.close()
            throw error
        }
        process = child
    }

    func stop() {
        generation = UUID()
        if let process { Shell.end(process, grace: 3) }
        process = nil
        exit(-1)
    }

    private func exit(_ code: Int32) {
        guard !over else { return }
        over = true
        exited?(code)
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            handle(line)
        }
    }

    private func handle(_ line: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        if let id = object["sessionID"] as? String { receive(.session(id)) }
        switch object["type"] as? String {
        case "text":
            if let text = (object["part"] as? [String: Any])?["text"] as? String, !text.isEmpty { receive(.text(text)) }
        case "error":
            let message = (object["error"] as? [String: Any])?["message"] as? String
            receive(.failed(message ?? "OpenCode stopped without an answer."))
        default:
            break
        }
    }
}
