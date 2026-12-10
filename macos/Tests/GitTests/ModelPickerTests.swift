import AgentzCore
import Testing
@testable import agentz

struct ModelPickerTests {
    // Screens as the agents draw them, from a terminal of 130 columns.

    private let claudeIdle = """
     ▐▛███▛█   Claude Code v2.1.330
    ▝▜██████▀  Opus 5.5 with high effort · Claude Max
    ❯ /model sonnet
      ⎿  Set model to Sonnet 5.5 and saved as your default for new sessions
    ────────────────────────────────────────────────
    ❯\u{00A0}/effort low
    ────────────────────────────────────────────────
      statusline
      ⏵⏵ auto mode on (shift+tab to cycle)
    """

    private let claudeMenu = """
    ❯ /model
    ▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
      Select model
        1.  Default (recommended)  Opus 5.5 · Best for everyday, complex tasks
      ❯ 2.  Opus 5.5 ✔             For complex work and everyday tasks
        3.  Fable 5.2              For your toughest challenges
        4.  Sonnet 5.5             Most efficient for simpler tasks
        5.  Haiku 5.5              Fastest for quick answers
        ▸   More models
      ● High effort ←/→ to adjust
      s to use this session only · Enter to save · Esc to cancel
    """

    private let codexDraft = """
    • Model changed to gpt-6.2-sol medium for this session only
    › my draft/model --reasoning=high

      GPT-6.2-Sol medium · ~/work
      ← for agents · ? for shortcuts
    """

    private let codexMenu = """
      Select Model and Effort
      1. GPT-6.2-Sol              Fast, go-to model for coding and everyday work.
    › 2. GPT-6.2-Astra (current)  Our most capable model for complex coding and professional work.
      3. GPT-6.1 Terra            Efficient model that excels at visual understanding and computer use.

      enter select · esc back
    """

    private let agyAutocomplete = """
    ────────────────────────────────────────────────
    > /model gemini-4-carbon-medium
    ────────────────────────────────────────────────
    > Gemini 4 Carbon (Medium)  gemini-4-carbon-medium
      ↑/↓ Navigate · enter Select · tab Complete
    ? for shortcuts                   auto · Gemini 4 Neon · medium
    """

    private let agyMenu = """
    Switch Model

      Search:
       ────────────────────

    > Gemini 4 Neon     (current)
      Gemini 4 Carbon
      Orchestrator

      Effort  ◂ ●━━◉──○──○ ▸
    Keyboard: ↑/↓ Navigate  ←/→ Effort  enter Select  esc Go Back
    """

    private let agyTrust = """
    Do you trust the contents of this project?

    > Yes, I trust this folder
      No, exit

      ↑/↓ Navigate · enter Confirm
    """

    private let agyWrappedWake = """
    ────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
    > [agentz msg #42 from Claude]: Please review the SQL migration and check all edge cases in core/src/mailbox.rs —
      reply: agentz msg send abcd1234 --reply-to 42 "..."
    ────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
                                                                                                 auto · Gemini 4 Neon · high
    """

    private let agyHardWrappedWake = """
    ────────────────────────────────────────────────────────────────────────────────
    > [agentz msg #99 from claude [abcd1234]]:
      aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      a — reply: agentz msg send abcd1234 --reply-to 99 "..."
    ────────────────────────────────────────────────────────────────────────────────
                                                         auto · Gemini 4 Neon · high
    """

    private let agyWrappedWithAutocomplete = """
    ────────────────────────────────────
    > /model
      gemini-pro-orchestrator-neon
    ────────────────────────────────────
    > Orchestrator (Neon)
      ↑/↓ Navigate · enter Select
                                    auto
    """

    private let agyHelpOverlay = """
    ────────────────────────────────────────────────────────────────────────────────────────────────────
    >
    ────────────────────────────────────────────────────────────────────────────────────────────────────
    Antigravity CLI   general    commands    shortcuts   (←/→ or tab to cycle)
    Antigravity CLI understands your codebase, makes edits with your permission,
    and executes commands — right from your terminal.

    Version 1.5.28
    user@example.com
    Workspace: ~/work/agentz
    Project Config: ~/.gemini/config/projects/default-cli-project.json
    Log File: ~/.gemini/antigravity-cli/log/cli.log

    Quick Reference
      /  Type / to see available commands

    Keyboard: ↑/↓ Navigate  ←/→ Switch View  esc Close
                                                                             auto · Gemini 4 Neon · high
    """

    @Test func theInputBoxIsTheLowestLineWithThePromptSign() {
        #expect(AgentInput.text(in: claudeIdle, agent: .claude) == "/effort low")
        #expect(AgentInput.text(in: codexDraft, agent: .codex) == "my draft/model --reasoning=high")
        #expect(AgentInput.text(in: agyAutocomplete, agent: .antigravity) == "/model gemini-4-carbon-medium")
    }

    @Test func antigravityReadsMultiLineWrappedInputBoxes() {
        let wrapped = AgentInput.text(in: agyWrappedWake, agent: .antigravity)
        #expect(wrapped == """
        [agentz msg #42 from Claude]: Please review the SQL migration and check all edge cases in core/src/mailbox.rs —
        reply: agentz msg send abcd1234 --reply-to 42 "..."
        """)
        let expectedWake = #"[agentz msg #42 from Claude]: Please review the SQL migration and check all edge cases in core/src/mailbox.rs — reply: agentz msg send abcd1234 --reply-to 42 "...""#
        #expect(wrapped.map { AgentInput.matchesPasted($0, expected: expectedWake) } == true)

        let hardWrapped = AgentInput.text(in: agyHardWrappedWake, agent: .antigravity)
        let expectedHard = "[agentz msg #99 from claude [abcd1234]]: " + String(repeating: "a", count: 155) + #" — reply: agentz msg send abcd1234 --reply-to 99 "...""#
        #expect(hardWrapped.map { AgentInput.matchesPasted($0, expected: expectedHard) } == true)

        let withPopup = AgentInput.text(in: agyWrappedWithAutocomplete, agent: .antigravity)
        #expect(withPopup == "/model\ngemini-pro-orchestrator-neon")
        #expect(withPopup.map { AgentInput.matchesPasted($0, expected: "/model gemini-pro-orchestrator-neon") } == true)
    }

    @Test func matchesPastedRejectsDraftsAndPartialPastes() {
        let expected = "[agentz msg #1 from Claude]: hello world"
        #expect(AgentInput.matchesPasted(expected, expected: expected))
        #expect(AgentInput.matchesPasted("[agentz msg #1 from Claude]:\nhello world", expected: expected))
        #expect(AgentInput.matchesPasted("[agentz msg #1 from Claude]: hel\nlo world", expected: expected))
        #expect(AgentInput.matchesPasted("[agentz msg #1 from Claude]: hello world", expected: "[agentz msg #1 from Claude]:\u{00A0}hello world"))
        // Leading draft
        #expect(!AgentInput.matchesPasted("my draft [agentz msg #1 from Claude]:\nhello world", expected: expected))
        // Trailing draft
        #expect(!AgentInput.matchesPasted("[agentz msg #1 from Claude]:\nhello world my draft", expected: expected))
        // Truncated / mid-render
        #expect(!AgentInput.matchesPasted("[agentz msg #1 from Claude]:\nhello", expected: expected))
        // Blank line inside draft
        #expect(!AgentInput.matchesPasted("\n[agentz msg #1 from Claude]: hello world", expected: expected))
    }

    @Test func aMenuInPlaceOfTheInputBoxIsNotOne() {
        #expect(AgentInput.text(in: claudeMenu, agent: .claude) == nil)
        #expect(AgentInput.text(in: codexMenu, agent: .codex) == nil)
        #expect(AgentInput.text(in: agyMenu, agent: .antigravity) == nil)
        #expect(AgentInput.text(in: agyTrust, agent: .antigravity) == nil)
        #expect(AgentInput.text(in: agyHelpOverlay, agent: .antigravity) == nil)
    }

    @Test func claudeGetsOneCommandForEachChange() {
        let sonnet = ModelChoice(id: "sonnet", name: "Sonnet", description: nil, efforts: ["low", "high"], defaultEffort: nil)
        let now = ModelState(model: "claude-opus-5-5", name: "Opus 5.5", effort: "high")
        #expect(AgentInput.commands(.claude, model: sonnet, effort: nil, current: now) == ["/model sonnet"])
        #expect(AgentInput.commands(.claude, model: nil, effort: "low", current: now) == ["/effort low"])
    }

    @Test func codexKeepsTheEffortLevelWhenTheNewModelHasIt() {
        let sol = ModelChoice(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", description: nil,
                              efforts: ["low", "medium", "high"], defaultEffort: "low")
        let high = ModelState(model: "gpt-6.2-astra", name: nil, effort: "high")
        let ultra = ModelState(model: "gpt-6.2-astra", name: nil, effort: "ultra")
        #expect(AgentInput.commands(.codex, model: sol, effort: nil, current: high) == ["/model gpt-6.2-sol --reasoning=high"])
        #expect(AgentInput.commands(.codex, model: sol, effort: nil, current: ultra) == ["/model gpt-6.2-sol --reasoning=low"])
        #expect(AgentInput.commands(.codex, model: nil, effort: "medium", current: high) == ["/model --reasoning=medium"])
    }

    @Test func antigravityBuildsSlugForModelAndEffortCommandForEffortOnly() {
        let carbon = ModelChoice(id: "gemini-4-carbon", name: "Gemini 4 Carbon", description: nil,
                                 efforts: ["low", "medium", "high"], defaultEffort: "medium")
        let orchestrator = ModelChoice(id: "gemini-pro-orchestrator-neon", name: "Orchestrator (Neon)",
                                       description: nil, efforts: [], defaultEffort: nil)
        let high = ModelState(model: "Gemini 4 Neon (High)", name: "Gemini 4 Neon", effort: "high")
        let xhigh = ModelState(model: "Gemini 4 Neon (XHigh)", name: "Gemini 4 Neon", effort: "xhigh")
        #expect(AgentInput.commands(.antigravity, model: carbon, effort: nil, current: high) == ["/model gemini-4-carbon-high"])
        #expect(AgentInput.commands(.antigravity, model: carbon, effort: nil, current: xhigh) == ["/model gemini-4-carbon-medium"])
        #expect(AgentInput.commands(.antigravity, model: orchestrator, effort: nil, current: high) == ["/model gemini-pro-orchestrator-neon"])
        #expect(AgentInput.commands(.antigravity, model: nil, effort: "low", current: high) == ["/effort low"])
    }

    @Test func claudeModelNamesComeFromTheirIds() {
        #expect(modelName("claude-opus-5-5", agent: .claude) == "Opus 5.5")
        #expect(modelName("claude-fable-5-2", agent: .claude) == "Fable 5.2")
        #expect(modelName("claude-haiku-5-5-20261001", agent: .claude) == "Haiku 5.5")
    }
}
