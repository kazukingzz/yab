import Foundation
import Testing
@testable import Fast

@MainActor
struct OpenCodeRunnerTests {
    @Test func modelsFromTheCLIListKeepProviderAndModelOnce() {
        let models = OpenCodeRunner.parseModels("opencode-go/claude-haiku-5-5\nopencode-go/glm-5.3\nnot a model\nopencode-go/claude-haiku-5-5\n")
        #expect(models.map(\.model) == ["opencode-go/claude-haiku-5-5", "opencode-go/glm-5.3"])
        #expect(models.allSatisfy { $0.cli == "opencode" })
    }

    @Test func openCodeIsAPlanThatRunsNoTools() {
        #expect(AgentSetupModel.clis.contains("opencode"))
        #expect(AgentPlan.of("opencode")?.tools == false)
        #expect(AgentLaunch.terminalCLIs.contains("opencode"))
        #expect(GeminiSupport.launchRefusal("opencode") == nil)
    }

    @Test func aTurnWithNoModelChosenTriesTheCandidatesInOrder() {
        let list = [AgentModel(cli: "opencode", model: "opencode-go/a", name: "a", about: "", efforts: []),
                    AgentModel(cli: "opencode", model: "opencode-go/b", name: "b", about: "", efforts: [])]
        #expect(OpenCodeRunner.candidates("opencode-go/c", list: list) == ["opencode-go/c"])
        #expect(OpenCodeRunner.candidates(nil, list: list, working: nil) == ["opencode-go/a", "opencode-go/b"])
        #expect(OpenCodeRunner.candidates(nil, list: list, working: "opencode-go/b") == ["opencode-go/b", "opencode-go/a"])
    }

    /// A real turn through the installed opencode, which calls models: it
    /// runs only when YAB_OPENCODE_LIVE names the binary. The first candidate
    /// is one this account is refused (provider.invalid-request), so the turn
    /// must fall through to the next.
    @Test func aTurnWithNoModelChosenAnswersThroughTheInstalledCLI() async {
        guard let binary = ProcessInfo.processInfo.environment["YAB_OPENCODE_LIVE"] else { return }
        let consent = IsolatedProviderConsent("opencode")
        let room = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-live-" + UUID().uuidString)
        let answer = await OpenCodeRunner.once(binary: binary, message: "Reply with the single word: pong",
                                               candidates: ["opencode-go/beam-contributor", "opencode-go/claude-haiku-5-5"],
                                               environment: ProcessInfo.processInfo.environment, room: room,
                                               permit: consent.consent.permit("opencode"))
        #expect(answer.lowercased().contains("pong"))
    }

    @Test func theTurnConfigTurnsEveryToolOff() throws {
        let object = try JSONSerialization.jsonObject(with: Data(OpenCodeRunner.noTools.utf8)) as? [String: Any]
        let tools = object?["tools"] as? [String: Bool]
        #expect(tools?["*"] == false)
    }
}
