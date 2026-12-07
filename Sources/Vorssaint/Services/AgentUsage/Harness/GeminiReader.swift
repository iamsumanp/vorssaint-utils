// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// Reads the Antigravity steps `AgentAntigravityReader` hands over. A prompt
/// starts a turn, tool work keeps it going and a reply settles it, so the
/// turn ends once nothing follows the reply. Each reply counts what it used.
/// A step read again while it ran passes on only its usage.
struct GeminiReader: AgentHarnessReader {
    var provider: AgentProvider { .gemini }

    func parse(_ line: Data, state: inout AgentLogState, now: Date) -> [AgentLogEntry] {
        guard let json = AgentLogParser.object(line) else { return [] }
        if json["type"] as? String == "reset" {
            state.geminiLastStep = -1
            state.geminiLastActivity = nil
            state.turnOpen = false
            return [.reset(now)]
        }
        guard let step = json["step"] as? Int, let kind = json["kind"] as? Int,
              let time = (json["time"] as? NSNumber)?.doubleValue else { return [] }
        let date = Date(timeIntervalSince1970: time)
        if let session = json["session"] as? String, !session.isEmpty { state.session = session }
        if let model = json["model"] as? String, !model.isEmpty { state.model = model }
        let done = json["done"] as? Bool ?? true

        var entries: [AgentLogEntry] = []
        if step > state.geminiLastStep {
            state.geminiLastStep = step
            let last = state.geminiLastActivity
            state.geminiLastActivity = max(last ?? date, date)
            if kind == AgentAntigravityReader.promptStep {
                // A prompt after the last reply settled starts a task of its
                // own; one sent while the agent still works joins it.
                if state.turnOpen, let last, date.timeIntervalSince(last) < AgentLogParser.openCodeSettle {
                    entries.append(.turnActive(date))
                } else {
                    if state.turnOpen { entries.append(.turnEnded(last, completed: true, duration: nil)) }
                    state.turnOpen = true
                    entries.append(.turnBegan(date))
                }
            } else if !state.turnOpen {
                state.turnOpen = true
                entries.append(.turnBegan(date))
            } else if kind == AgentAntigravityReader.replyStep && done {
                entries.append(.turnSettled(date))
            } else {
                entries.append(.turnActive(date))
            }
            if !state.model.isEmpty { entries.append(.turnContext(model: state.model, project: state.project)) }
        }
        if kind == AgentAntigravityReader.replyStep, done, let usage = usage(json, step: step, date: date, state: state) {
            entries.append(usage)
        }
        return entries
    }

    private func usage(_ json: [String: Any], step: Int, date: Date, state: AgentLogState) -> AgentLogEntry? {
        let reasoning = AgentLogParser.int(json["reasoning"])
        let tokens = AgentTokens(input: AgentLogParser.int(json["input"]), cacheWrite: 0,
                                 cacheRead: AgentLogParser.int(json["cached"]),
                                 output: AgentLogParser.int(json["output"]), reasoning: reasoning)
        guard tokens.total > 0 else { return nil }
        let billable = AgentBillable(tokens: tokens)
        let priced = AgentPricing.cost(billable, model: state.model)
        let record = AgentUsageRecord(provider: .gemini, date: date, model: state.model, project: state.project,
                                      session: state.session, tokens: tokens, cost: priced.cost, savings: priced.savings)
        return .usage(key: "gemini:\(state.session):\(step)", record: record, billable: billable)
    }
}
