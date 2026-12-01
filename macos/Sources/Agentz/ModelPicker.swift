// The model and effort picker in an agent's pane header.
//
// It changes the running session by typing the agent's own command into
// its terminal: `/model <alias>` or `/effort <level>` for Claude, and
// `/model <model> --reasoning=<level>` for Codex. Both run these at once,
// even while busy, and the change counts from the next request.
//
// Typing is safe only into an input box that is empty: the command is
// pasted, and Enter is pressed only when the box shows exactly the
// command. Else what was pasted is deleted again, and the user's draft is
// as it was.
//
// Claude also saves the choice as the default for new sessions; the core
// saves its defaults before and puts them back after (see models.rs).

import AgentzCore
import AppKit
import SwiftUI

/// A session's model and effort level, as far as known.
struct ModelState: Equatable {
    /// The model's id, e.g. `claude-opus-5-5` or `gpt-6.2-sol`.
    var model: String?
    /// Its name, e.g. `Opus 5.5`.
    var name: String?
    var effort: String?
}

/// Reads an agent's input box from its screen.
enum AgentInput {
    /// The sign in front of the input box: Claude's `❯`, Codex's `›`.
    static func prompt(_ agent: Agent) -> Character {
        agent == .codex ? "›" : "❯"
    }

    /// The text in the input box: the lowest line that starts with the
    /// prompt sign, among the last lines that show. Nil when there is none:
    /// the agent asks something or shows a menu there. Past prompts start
    /// with the sign too, but Claude's box has a rule above it, and Codex
    /// marks the picked item of a menu, which is numbered, with the sign.
    static func text(in screen: String, agent: Agent) -> String? {
        let prompt = prompt(agent)
        // Claude puts a no-break space after its sign.
        let lines = screen.replacingOccurrences(of: "\u{00A0}", with: " ")
            .split(separator: "\n", omittingEmptySubsequences: false)
        var shown = 0
        for i in lines.indices.reversed() where !lines[i].allSatisfy(\.isWhitespace) {
            shown += 1
            if shown > 12 { return nil }
            guard lines[i].first == prompt else { continue }
            let text = lines[i].dropFirst().trimmingCharacters(in: .whitespaces)
            switch agent {
            case .claude:
                let above = i > lines.startIndex ? lines[i - 1].drop(while: \.isWhitespace) : ""
                return above.first == "─" ? text : nil
            default:
                return text.range(of: #"^\d+\. "#, options: .regularExpression) == nil ? text : nil
            }
        }
        return nil
    }

    /// The commands that change the model, then the effort level.
    static func commands(_ agent: Agent, model: ModelChoice?, effort: String?, current: ModelState) -> [String] {
        switch agent {
        case .claude:
            return [model.map { "/model \($0.id)" }, effort.map { "/effort \($0)" }].compactMap { $0 }
        case .codex:
            // Without a level, Codex takes the model's default.
            guard let model else { return effort.map { ["/model --reasoning=\($0)"] } ?? [] }
            let wanted = effort ?? current.effort
            let level = wanted.flatMap { model.efforts.contains($0) ? $0 : nil } ?? model.defaultEffort
            return [level.map { "/model \(model.id) --reasoning=\($0)" } ?? "/model \(model.id)"]
        case .antigravity, .shell, .git:
            return []
        }
    }
}

/// Changes the model and effort level of running agents.
@MainActor
@Observable
final class ModelSwitcher {
    static let shared = ModelSwitcher()

    /// Sessions a change is being typed into.
    private(set) var sending: Set<SessionKey> = []
    /// Why the last change could not be made.
    private(set) var problems: [SessionKey: String] = [:]
    /// What was last changed to, shown until the session tells itself.
    private(set) var sent: [SessionKey: ModelState] = [:]
    /// One change at a time: Claude's defaults are saved and put back
    /// around each, and two at once would save the other's.
    @ObservationIgnored private var queue: Task<Void, Never>?

    /// Codex's models, read when its menu opens.
    func choices(_ agent: Agent) -> [ModelChoice] {
        modelChoices(agent)
    }

    func change(_ key: SessionKey, agent: Agent, terminal: Terminal, model: ModelChoice?, effort: String?, current: ModelState) {
        let commands = AgentInput.commands(agent, model: model, effort: effort, current: current)
        guard !commands.isEmpty, !sending.contains(key) else { return }
        sending.insert(key)
        problems[key] = nil
        let previous = queue
        queue = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let saved = agent == .claude ? claudeDefaults() : nil
            var problem: String?
            var typed = false
            for command in commands {
                problem = await type(command, into: terminal, agent: agent)
                if problem != nil { break }
                typed = true
            }
            if typed, let saved { await restoreDefaults(saved) }
            if problem == nil {
                var state = sent[key] ?? current
                if let model {
                    state.model = model.id
                    state.name = model.name
                }
                if let effort { state.effort = effort }
                sent[key] = state
            }
            problems[key] = problem
            sending.remove(key)
        }
    }

    /// Pastes `line` into the agent's input box and presses Enter. Returns
    /// why it did not, if it did not.
    private func type(_ line: String, into terminal: Terminal, agent: Agent) async -> String? {
        guard terminal.isRunning else { return "\(agent.displayName) is not running." }
        guard let before = terminal.screenText(), AgentInput.text(in: before, agent: agent) != nil else {
            return "\(agent.displayName) is asking something. Answer it, then try again."
        }
        terminal.paste(line)
        var shown = false
        for _ in 0 ..< 20 {
            try? await Task.sleep(for: .milliseconds(75))
            if let screen = terminal.screenText(), AgentInput.text(in: screen, agent: agent) == line {
                shown = true
                break
            }
        }
        guard shown else {
            terminal.deleteBackward(line.count)
            return "The prompt has text in it. Send or clear it, then try again."
        }
        terminal.pressEnter()
        guard agent == .claude else { return nil }
        // When the conversation has begun, Claude asks first: a new model
        // reads it all again. Yes is picked.
        let done = ["Set model to", "Set effort level to", "Kept model", "Effort level set to"]
        let count = { (screen: String) in done.reduce(0) { $0 + screen.components(separatedBy: $1).count } }
        let doneBefore = count(before)
        for _ in 0 ..< 25 {
            try? await Task.sleep(for: .milliseconds(100))
            guard let screen = terminal.screenText() else { continue }
            let bottom = screen.split(separator: "\n").suffix(25).joined(separator: "\n")
            if bottom.contains("Yes, switch to") {
                terminal.pressEnter()
                return nil
            }
            if count(screen) > doneBefore { return nil }
        }
        return nil
    }

    /// Puts back Claude's defaults once it saved its own. It saves them
    /// right after the command, or after its question was answered.
    private func restoreDefaults(_ saved: String) async {
        let end = Date().addingTimeInterval(8)
        var restored: Date?
        while Date() < end {
            if (try? restoreClaudeDefaults(saved)) == true { restored = Date() }
            // Claude may save twice: the model, then its effort level.
            if let restored, Date().timeIntervalSince(restored) > 1.5 { return }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }
}

// MARK: - Views

/// The picker in pane `pane`'s header, with how full the context is next
/// to it. Empty unless the pane shows a running agent. For Antigravity it
/// only shows what its status line said: agentz cannot change its model.
struct ModelPicker: View {
    let workspace: Workspace
    let pane: Int
    /// Called when its size changes, so the header lays out again.
    var onSize: (CGSize) -> Void = { _ in }
    @State private var shown = false
    @State private var hovered = false

    var body: some View {
        if let target, target.agent == .antigravity {
            antigravity(target)
        } else if let target {
            let look = Look.shared
            let switcher = ModelSwitcher.shared
            let state = state(target)
            let sending = switcher.sending.contains(target.key)
            HStack(spacing: 8) {
                Button { shown.toggle() } label: {
                    HStack(spacing: 5) {
                        Text(label(state, agent: target.agent))
                        if sending {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(look.secondary)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(hovered || shown ? look.selection : .clear, in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 }
                .help(switcher.problems[target.key] ?? "Change the model and effort level of this session")
                .accessibilityLabel("Model and effort: \(label(state, agent: target.agent))")
                .popover(isPresented: $shown, arrowEdge: .bottom) {
                    ModelMenu(target: target, state: state, look: look)
                }
                if let context = target.session?.context {
                    ContextGauge(context: context, agent: target.agent, look: look)
                }
            }
            .font(.system(size: 12))
            .lineLimit(1)
            .foregroundStyle(look.text)
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { onSize($0) }
        }
    }

    /// Antigravity's model, effort level and context, once its status line
    /// said them, which it does before the first prompt is saved.
    @ViewBuilder
    private func antigravity(_ target: ModelTarget) -> some View {
        let look = Look.shared
        let session = target.session
        if session?.modelName != nil || session?.context != nil {
            HStack(spacing: 8) {
                if let name = session?.modelName {
                    Text(session?.effort.map { "\(name) · \($0)" } ?? name)
                        .padding(.horizontal, 8)
                        .help("Change the model with /model in Antigravity")
                }
                if let context = session?.context {
                    ContextGauge(context: context, agent: target.agent, look: look)
                }
            }
            .frame(height: 24)
            .font(.system(size: 12))
            .lineLimit(1)
            .foregroundStyle(look.text)
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { onSize($0) }
        }
    }

    /// The session the pane runs, and its terminal.
    private var target: ModelTarget? {
        guard workspace.panes.keys.indices.contains(pane), let key = workspace.panes.keys[pane],
              let tab = workspace.tabs.first(where: { $0.key == key }),
              tab.isRunning, let terminal = tab.terminal,
              let agentKey = workspace.agentKey(key), agentKey.agent.isAgent
        else { return nil }
        let session = workspace.sessions.first { $0.key == agentKey }
        return ModelTarget(key: agentKey, agent: agentKey.agent, terminal: terminal, session: session)
    }

    /// What the session says, else what Claude's status line saved, else
    /// what was last sent, else Codex's defaults: a new Codex session
    /// writes its rollout only with its first prompt.
    private func state(_ target: ModelTarget) -> ModelState {
        var state = ModelState(model: target.session?.model, name: target.session?.modelName, effort: target.session?.effort)
        if state.model == nil, target.agent == .claude, let live = claudeLiveModel(target.key.id) {
            state = ModelState(model: live.model, name: live.modelName, effort: live.effort)
        }
        let sent = ModelSwitcher.shared.sent[target.key]
        if state.model == nil { state.model = sent?.model; state.name = sent?.name }
        if state.effort == nil { state.effort = sent?.effort }
        if target.agent == .codex, target.session == nil, let defaults = codexDefaultModel() {
            if state.model == nil { state.model = defaults.model }
            if state.effort == nil { state.effort = defaults.effort }
        }
        return state
    }

    private func label(_ state: ModelState, agent: Agent) -> String {
        guard let model = state.model else { return state.effort.map { "Model · \($0)" } ?? "Model" }
        let name = state.name ?? modelName(model, agent: agent)
        return state.effort.map { "\(name) · \($0)" } ?? name
    }
}

struct ModelTarget {
    let key: SessionKey
    let agent: Agent
    let terminal: Terminal
    let session: Session?
}

/// A model's name from its id: `claude-opus-5-5` is `Opus 5.5`; a Codex
/// model's name is in its models list.
func modelName(_ id: String, agent: Agent) -> String {
    if agent == .codex {
        return modelChoices(.codex).first { $0.id == id }?.name ?? id
    }
    var parts = id.split(separator: "-").map(String.init)
    if parts.first == "claude" { parts.removeFirst() }
    guard let family = parts.first else { return id }
    // Not the date some ids end in, like `-20261001`.
    let version = parts.dropFirst().prefix { $0.count <= 2 && $0.allSatisfy(\.isNumber) }.joined(separator: ".")
    return version.isEmpty ? family.capitalized : "\(family.capitalized) \(version)"
}

/// The popover: the models, and a slider for the effort level.
private struct ModelMenu: View {
    let target: ModelTarget
    let state: ModelState
    let look: Look
    @State private var choices: [ModelChoice] = []
    /// Where the slider is, as an index into the levels.
    @State private var level: Double = 0

    var body: some View {
        let switcher = ModelSwitcher.shared
        let current = currentChoice
        let levels = current?.efforts ?? choices.first?.efforts ?? []
        VStack(alignment: .leading, spacing: 10) {
            Text("Model").font(.system(size: 11, weight: .semibold)).foregroundStyle(look.secondary)
            VStack(spacing: 2) {
                ForEach(choices, id: \.id) { choice in
                    ModelRow(choice: choice, selected: choice.id == current?.id, look: look) {
                        guard choice.id != current?.id else { return }
                        switcher.change(target.key, agent: target.agent, terminal: target.terminal,
                                        model: choice, effort: nil, current: state)
                    }
                }
            }
            if levels.count > 1 {
                Divider()
                HStack {
                    Text("Effort").font(.system(size: 11, weight: .semibold)).foregroundStyle(look.secondary)
                    Spacer()
                    Text(levels[min(Int(level), levels.count - 1)]).font(.system(size: 11)).monospacedDigit()
                }
                EffortSlider(levels: levels, level: $level, look: look) {
                    let effort = levels[min(Int(level), levels.count - 1)]
                    guard effort != state.effort else { return }
                    switcher.change(target.key, agent: target.agent, terminal: target.terminal,
                                    model: nil, effort: effort, current: state)
                }
            }
            if let problem = switcher.problems[target.key] {
                Text(problem).font(.system(size: 11)).foregroundStyle(look.red).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(note).font(.system(size: 11)).foregroundStyle(look.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .lineLimit(nil)
        .padding(12)
        .frame(width: 280)
        .disabled(switcher.sending.contains(target.key))
        .onAppear {
            choices = switcher.choices(target.agent)
            syncLevel()
        }
        .onChange(of: state) { syncLevel() }
    }

    private var note: String {
        target.agent == .claude
            ? "Changes this session only. A new model reads the whole conversation again."
            : "Changes this session only."
    }

    /// The choice the session runs: for Claude, the alias in its model's
    /// id, like `opus` in `claude-opus-5-5`.
    private var currentChoice: ModelChoice? {
        guard let model = state.model else { return nil }
        return choices.first { target.agent == .claude ? model.contains($0.id) : model == $0.id }
    }

    private func syncLevel() {
        let levels = currentChoice?.efforts ?? choices.first?.efforts ?? []
        if let effort = state.effort, let i = levels.firstIndex(of: effort) { level = Double(i) }
    }
}

private struct ModelRow: View {
    let choice: ModelChoice
    let selected: Bool
    let look: Look
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
                    .opacity(selected ? 1 : 0)
                VStack(alignment: .leading, spacing: 1) {
                    Text(choice.name).font(.system(size: 12, weight: selected ? .semibold : .regular))
                    if let description = choice.description {
                        Text(description).font(.system(size: 11)).foregroundStyle(look.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(hovered ? look.selection : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A slider that stops at each level, with the levels' names under it.
private struct EffortSlider: View {
    let levels: [String]
    @Binding var level: Double
    let look: Look
    let onRelease: () -> Void

    var body: some View {
        GeometryReader { geo in
            let cell = geo.size.width / CGFloat(levels.count)
            VStack(spacing: 2) {
                Slider(value: $level, in: 0 ... Double(levels.count - 1), step: 1) { editing in
                    if !editing { onRelease() }
                }
                .labelsHidden()
                // The ends of the track under the first and last names.
                .padding(.horizontal, max(cell / 2 - 8, 0))
                HStack(spacing: 0) {
                    ForEach(Array(levels.enumerated()), id: \.offset) { i, name in
                        Text(name)
                            .font(.system(size: 10, weight: Int(level) == i ? .semibold : .regular))
                            .foregroundStyle(Int(level) == i ? look.text : look.secondary)
                            .frame(width: cell)
                    }
                }
            }
        }
        .frame(height: 40)
        .accessibilityLabel("Effort")
        .accessibilityValue(levels[min(Int(level), levels.count - 1)])
    }
}

/// Hosts the picker over a pane's header. Its own view, not part of the
/// header's, which takes every click to move the window.
final class ModelPickerView: PaneHostingView<ModelPicker> {}
