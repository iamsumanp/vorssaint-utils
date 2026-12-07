// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SQLite3

/// Gemini as Antigravity keeps it: one SQLite database per chat whose rows
/// hold protocol buffers, read for each step's kind, time and tokens.
enum GeminiAgentTests {
    static func run(_ suite: TestSuite) {
        decoding(suite)
        turns(suite)
        database(suite)
        roots(suite)
    }

    // MARK: Protocol buffer fixtures

    private static func varint(_ value: UInt64) -> [UInt8] {
        var value = value
        var bytes: [UInt8] = []
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            bytes.append(byte)
        } while value != 0
        return bytes
    }

    private static func number(_ field: Int, _ value: UInt64) -> [UInt8] {
        varint(UInt64(field << 3)) + varint(value)
    }

    private static func bytes(_ field: Int, _ content: [UInt8]) -> [UInt8] {
        varint(UInt64(field << 3 | 2)) + varint(UInt64(content.count)) + content
    }

    private static func text(_ field: Int, _ value: String) -> [UInt8] { bytes(field, Array(value.utf8)) }

    /// A step's metadata: when it was made and, for a reply, what it used.
    static func step(time: UInt64, input: UInt64? = nil, output: UInt64 = 0, cached: UInt64 = 0,
                     thinking: UInt64 = 0) -> Data {
        var message = bytes(1, number(1, time) + number(2, 500_000_000))
        if let input {
            // Field 1 is the model's code, not a count.
            message += bytes(9, number(1, 1533) + number(2, input) + number(3, output) + number(5, cached)
                                + number(6, 24) + number(9, thinking) + number(10, output - thinking))
        }
        return Data(message)
    }

    /// A generation row naming the model that answered `step`.
    static func generation(step: Int, model: String?, label: String) -> Data {
        var inner: [UInt8] = []
        if let model { inner += text(19, model) }
        inner += bytes(20, text(1, "used_claude") + text(2, "false"))
        inner += bytes(20, text(1, "last_step_index") + text(2, String(step)))
        inner += text(21, label)
        return Data(bytes(1, inner) + text(4, "request"))
    }

    private static func decoding(_ suite: TestSuite) {
        let metadata = Protobuf(step(time: 1_796_624_274, input: 2351, output: 728, cached: 271_549, thinking: 26))
        suite.expect(metadata.message(1)?.varint(1) == 1_796_624_274 && metadata.message(1)?.varint(2) == 500_000_000,
                     "a step's time reads as seconds and nanoseconds")
        let usage = metadata.message(9)
        suite.expect(usage?.varint(2) == 2351 && usage?.varint(3) == 728 && usage?.varint(5) == 271_549
                        && usage?.varint(9) == 26,
                     "a reply's new input, output, cached input and thinking read from their fields")
        let named = Protobuf(generation(step: 7, model: "gemini-4-hydrogen", label: "Gemini 4 Hydrogen (High)")).message(1)
        suite.expect(named?.string(19) == "gemini-4-hydrogen" && named?.pairs(20)["last_step_index"] == "7",
                     "a generation names its model and the step it answered")
        suite.expect(Protobuf(generation(step: 3, model: nil, label: "Gemini 4 Neon (Medium)")).message(1)?.string(21)
                        == "Gemini 4 Neon (Medium)",
                     "a generation without a model id still has its label")
        // Cut short, a message reads what came before the break and no more.
        let whole = step(time: 1_796_624_274, input: 10, output: 5)
        let cut = Protobuf(whole.prefix(whole.count - 3))
        suite.expect(cut.message(9) == nil && Protobuf(Data([0xFF, 0xFF])).varint(1) == nil,
                     "malformed bytes read as absent rather than failing")
    }

    private static func line(_ json: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
    }

    private static func turns(_ suite: TestSuite) {
        let reader = GeminiReader()
        var state = AgentLogState()
        let now = Date(timeIntervalSince1970: 1_796_624_400)
        let start = 1_796_624_274.0
        let prompt = reader.parse(line(["step": 0, "kind": 14, "time": start, "session": "chat", "done": true]),
                                  state: &state, now: now)
        suite.expect(prompt.first == .turnBegan(Date(timeIntervalSince1970: start)) && state.turnOpen,
                     "a prompt starts a Gemini turn")
        let tool = reader.parse(line(["step": 1, "kind": 132, "time": start + 4, "session": "chat", "done": true]),
                                state: &state, now: now)
        suite.expect(tool.first == .turnActive(Date(timeIntervalSince1970: start + 4)),
                     "tool work keeps the turn going")
        let reply: [String: Any] = ["step": 2, "kind": 15, "time": start + 9, "session": "chat", "done": true,
                                    "model": "gemini-4-hydrogen", "input": 2351, "output": 728, "cached": 271_549,
                                    "reasoning": 26]
        let answered = reader.parse(line(reply), state: &state, now: now)
        suite.expect(answered.first == .turnSettled(Date(timeIntervalSince1970: start + 9)),
                     "a reply settles the turn, which ends unless more work follows")
        let usage = answered.compactMap { entry -> (String, AgentUsageRecord)? in
            if case .usage(let key, let record, _) = entry { return (key, record) }
            return nil
        }.first
        suite.expect(usage?.0 == "gemini:chat:2" && usage?.1.provider == .gemini && usage?.1.model == "gemini-4-hydrogen"
                        && usage?.1.tokens == AgentTokens(input: 2351, cacheWrite: 0, cacheRead: 271_549, output: 728,
                                                           reasoning: 26),
                     "a reply counts its new input, cached input and output, thinking included, under its model")
        let again = reader.parse(line(reply), state: &state, now: now)
        suite.expect(again.count == 1 && { if case .usage = again[0] { return true }; return false }(),
                     "a step read again passes on only its usage, which its key keeps from counting twice")
        let running = reader.parse(line(["step": 3, "kind": 15, "time": start + 12, "session": "chat", "done": false,
                                         "input": 5, "output": 1]), state: &state, now: now)
        suite.expect(!running.contains { if case .usage = $0 { return true }; return false },
                     "a reply still being written counts nothing yet")
        let later = reader.parse(line(["step": 4, "kind": 14, "time": start + 600, "session": "chat", "done": true]),
                                 state: &state, now: now)
        suite.expect(later.prefix(2) == [.turnEnded(Date(timeIntervalSince1970: start + 12), completed: true, duration: nil),
                                         .turnBegan(Date(timeIntervalSince1970: start + 600))],
                     "a prompt long after the last step starts a task of its own")
        let reset = reader.parse(Data(#"{"type":"reset"}"#.utf8), state: &state, now: now)
        suite.expect(reset == [.reset(now)] && state.geminiLastStep == -1 && !state.turnOpen,
                     "a replaced chat starts over")
    }

    private static func database(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "vorss-gemini-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appending(path: "chat-1.db").path
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
            suite.expect(false, "the Antigravity fixture opens its database")
            return
        }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, """
            CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer NOT NULL DEFAULT 0,
                status integer NOT NULL DEFAULT 0, metadata blob);
            CREATE TABLE gen_metadata (idx integer PRIMARY KEY, data blob, size integer NOT NULL DEFAULT 0);
            """, nil, nil, nil)
        func insert(_ sql: String, _ values: [(Int64?, Data?)]) {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            for (index, value) in values.enumerated() {
                let column = Int32(index + 1)
                if let number = value.0 { sqlite3_bind_int64(stmt, column, number) }
                if let data = value.1 {
                    _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, column, $0.baseAddress, Int32(data.count),
                                                                 unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                }
            }
            sqlite3_step(stmt)
        }
        func addStep(_ index: Int64, kind: Int64, status: Int64 = 3, _ metadata: Data) {
            insert("INSERT OR REPLACE INTO steps (idx, step_type, status, metadata) VALUES (?, ?, ?, ?)",
                   [(index, nil), (kind, nil), (status, nil), (nil, metadata)])
        }
        let now = Date()
        let time = UInt64(now.timeIntervalSince1970) - 60
        // A step older than the history kept is left out of a first read.
        addStep(0, kind: 14, step(time: time - 30 * 86_400))
        addStep(1, kind: 14, step(time: time))
        addStep(2, kind: 15, step(time: time + 5, input: 100, output: 40, cached: 900, thinking: 10))
        insert("INSERT INTO gen_metadata (idx, data) VALUES (?, ?)",
               [(0, nil), (nil, generation(step: 2, model: "gemini-4-neon-h", label: "Gemini 4 Neon (Medium)"))])
        addStep(3, kind: 15, status: 1, step(time: time + 9))

        let cursor = AgentLogCursor(path: path, provider: .gemini)
        var lines: [[String: Any]] = []
        let horizon = now.addingTimeInterval(-7 * 86_400)
        AgentAntigravityReader.readAppended(cursor, since: horizon) { data in
            if let json = AgentLogParser.object(data) { lines.append(json) }
        }
        suite.expect(lines.map { $0["step"] as? Int } == [1, 2, 3],
                     "a first read starts at the history's horizon and reads every step since")
        suite.expect(lines.count == 3 && lines[1]["model"] as? String == "gemini-4-neon-h" && lines[1]["input"] as? Int == 100
                        && lines[1]["cached"] as? Int == 900 && lines[1]["output"] as? Int == 40
                        && lines[1]["reasoning"] as? Int == 10 && lines[1]["session"] as? String == "chat-1",
                     "a reply hands over its model, its tokens and its chat")
        suite.expect(cursor.offset == 3 && lines.last?["done"] as? Bool == false,
                     "reading stops at the step still running, to read it again")

        addStep(3, kind: 15, step(time: time + 9, input: 7, output: 3))
        addStep(4, kind: 132, step(time: time + 12))
        lines.removeAll()
        AgentAntigravityReader.readAppended(cursor, since: horizon) { data in
            if let json = AgentLogParser.object(data) { lines.append(json) }
        }
        suite.expect(lines.map { $0["step"] as? Int } == [3, 4] && lines.first?["input"] as? Int == 7 && cursor.offset == 5,
                     "the next read picks the finished step up again and goes past what follows it")

        let root = AgentLogRoot(provider: .gemini, url: folder)
        suite.expect(root.accepts(path) && !root.accepts(folder.appending(path: "chat-1.db-shm").path)
                        && !root.accepts(folder.appending(path: "nested/chat.db").path),
                     "a Gemini root admits each chat's database and nothing else")
    }

    private static func roots(_ suite: TestSuite) {
        let home = URL(fileURLWithPath: "/nonexistent-home", isDirectory: true)
        let gemini = AgentLogRoot.all(home: home, providers: [.gemini])
        suite.expect(gemini.map(\.url.path) == ["/nonexistent-home/.gemini/antigravity/conversations"],
                     "Gemini is read from Antigravity's conversations folder")
        suite.expect(AgentLogReader.isLog("/u/.gemini/antigravity/conversations/a.db")
                        && AgentLogReader.isLog("/u/.gemini/antigravity/conversations/a.db-wal")
                        && !AgentLogReader.isLog("/u/.gemini/antigravity/conversation_summaries.db"),
                     "file events for a chat's database or its log count, other Antigravity files do not")
        suite.expect(AgentPricing.displayName("gemini-4-hydrogen") == "Gemini 4 Hydrogen"
                        && AgentPricing.displayName("gemini-4-hydrogen-tiered-high") == "Gemini 4 Hydrogen"
                        && AgentPricing.displayName("gemini-4-neon-h") == "Gemini 4 Neon"
                        && AgentPricing.displayName("gemini-3.5-flash-lite") == "Gemini 3.5 Flash Lite",
                     "Gemini models read by name and version, without the effort they ran at")
        suite.expect(AgentAntigravityReader.modelID("Gemini 4 Hydrogen (High)") == "gemini-4-hydrogen-high"
                        && AgentAntigravityReader.modelID("Claude Sonnet 4.6 (Thinking)") == "claude-sonnet-4.6-thinking",
                     "a model named only by its label reads as an id")
        suite.expect(AgentProvider.gemini.readsDatabase && !AgentProvider.gemini.reportsLimits,
                     "Gemini is read again from its databases each launch and reports no plan limits")
    }
}
