import Foundation
import XCTest
@testable import Lattices

final class AgentRuntimeTransportTests: XCTestCase {
    private var directory: URL!
    private var transport: AgentRuntimeTransport!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("runner.mjs")
        try Self.fixture.write(to: script, atomically: true, encoding: .utf8)
        transport = AgentRuntimeTransport(runnerScriptURL: script)
    }

    override func tearDownWithError() throws {
        transport?.shutdown()
        try FileManager.default.removeItem(at: directory)
    }

    func testEchoAloneDoesNotAdvertiseLocalInference() async throws {
        let catalog = try await transport.catalog()
        XCTAssertEqual(catalog.map(\.id), ["echo"])
        let available = await transport.isAvailable()
        XCTAssertFalse(available)
        do {
            _ = try await transport.resolveHarness()
            XCTFail("Automatic selection must require an inference harness")
        } catch AgentRuntimeTransportError.notAvailable { }
    }

    func testRunnerRestartsAfterExitingMidFrame() async throws {
        try Data().write(to: directory.appendingPathComponent("crash"))
        do {
            _ = try await transport.catalog()
            XCTFail("Expected the interrupted request to fail")
        } catch AgentRuntimeTransportError.turnFailed(let message) {
            XCTAssertEqual(message, "Agent runtime process exited.")
        }
        let recovered = try await transport.catalog()
        XCTAssertEqual(recovered.map(\.id), ["echo"])
    }

    func testLateEventsFromFailedHarnessCannotFinishFallbackTurn() async throws {
        try Data().write(to: directory.appendingPathComponent("with-harnesses"))
        var tools: [String] = []
        var snapshots: [String] = []
        let first = try await transport.ask(
            text: "hello", systemPrompt: "test", cwd: directory.path,
            preferredHarness: "codex",
            onDelta: { snapshots.append($0) }, onTool: { tools.append($0) },
            timeoutSeconds: 3
        )
        XCTAssertEqual(first.harness, "pi")
        XCTAssertEqual(first.model, "fixture-model")
        XCTAssertEqual(first.text, "current reply")
        XCTAssertEqual(tools, ["current-tool"])
        XCTAssertEqual(snapshots, ["current reply"])

        let second = try await transport.ask(text: "again", systemPrompt: "test", cwd: directory.path,
                                             preferredHarness: "pi", onDelta: { _ in }, timeoutSeconds: 3)
        XCTAssertEqual(second.sessionId, first.sessionId)
        XCTAssertEqual(second.text, "current reply")
    }

    func testOverlappingRequestLeavesActiveConversationUsable() async throws {
        try Data().write(to: directory.appendingPathComponent("with-harnesses"))
        let gate = directory.appendingPathComponent("hold")
        try Data().write(to: gate)
        let started = expectation(description: "First turn is streaming")
        let first = Task {
            try await transport.ask(text: "first", systemPrompt: "", cwd: directory.path,
                                    preferredHarness: "pi", onDelta: { _ in },
                                    onTool: { if $0 == "waiting" { started.fulfill() } }, timeoutSeconds: 5)
        }
        await fulfillment(of: [started], timeout: 3)
        do {
            _ = try await transport.ask(text: "overlapping", systemPrompt: "", cwd: directory.path,
                                        preferredHarness: "codex", onDelta: { _ in }, timeoutSeconds: 1)
            XCTFail("Expected the overlapping request to be rejected")
        } catch AgentRuntimeTransportError.turnFailed(let message) {
            XCTAssertEqual(message, "A turn is already in flight.")
        }
        try FileManager.default.removeItem(at: gate)
        let reply = try await first.value
        XCTAssertEqual(reply.harness, "pi")
        XCTAssertEqual(reply.text, "current reply")
    }

    // A real stdio subprocess. Replays events in a fixed order without provider credentials.
    private static let fixture = #"""
    import { existsSync, unlinkSync, writeSync } from "node:fs";
    import { createInterface } from "node:readline";
    const write = value => console.log(JSON.stringify(value));
    const emit = event => write({type: "event", event});
    let failed, current, rejectedPrompt;
    for await (const line of createInterface({input: process.stdin})) {
        const {op, id, harness, sessionId} = JSON.parse(line);
        const reply = (fields = {}) => write({type: "response", id, op, ok: true, ...fields});
        if (op === "ping") reply();
        if (op === "catalog") {
            if (existsSync("crash")) {
                unlinkSync("crash");
                writeSync(1, '{"type":');
                await new Promise(resolve => setTimeout(resolve, 50));
                process.exit(7);
            }
            const names = existsSync("with-harnesses") ? ["codex", "pi", "echo"] : ["echo"];
            reply({harnesses: names.map(id => ({id, available: true}))});
        }
        if (op === "start") {
            if (harness === "codex") failed = sessionId;
            else current = sessionId;
            emit({event: "session:update", session: {id: sessionId, model: "fixture-model"}});
            reply({sessionId});
        }
        if (op === "prompt") {
            if (sessionId === failed) {
                rejectedPrompt = id;
                emit({event: "turn:error", sessionId, message: "fixture startup failure"});
                continue;
            }
            reply();
            if (rejectedPrompt) {
                write({type: "response", id: rejectedPrompt, op, ok: false, error: "late rejection"});
                rejectedPrompt = null;
                await new Promise(resolve => setTimeout(resolve, 25));
            }
            if (existsSync("hold")) {
                emit({event: "block:start", sessionId, block: {id: "gate", type: "action", action: {toolName: "waiting"}}});
                while (existsSync("hold")) await new Promise(resolve => setTimeout(resolve, 10));
            }
            for (const [sid, prefix] of [[failed, "stale"], [current, "current"]]) {
                emit({event: "block:start", sessionId: sid, block: {id: "a", type: "action", action: {toolName: prefix+"-tool"}}});
                emit({event: "block:delta", sessionId: sid, blockId: "b", text: prefix+" reply"});
                if (sid === failed) {
                    emit({event: "session:update", session: {id: sid, model: "stale-model"}});
                    emit({event: "session:closed", sessionId: sid});
                }
                emit({event: "turn:end", sessionId: sid, status: "completed"});
            }
        }
        if (op === "shutdown") { reply(); break; }
    }
    """#
}
