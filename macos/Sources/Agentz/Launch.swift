import AgentzCore
import Foundation

/// How to start an agent or a shell in a terminal.
struct Launch {
    /// Run by `bash -c` inside Ghostty's `login` wrapper.
    var command: String
    /// Added to the environment.
    var env: [String: String] = [:]

    /// Agents run through `/usr/bin/env`: Ghostty's wrapper uses `exec -l`,
    /// which would name the process `-claude`. `env` looks the program up
    /// in PATH and gives it its real name.
    static func agent(_ agent: Agent, args: [String], cwd: String, tabId: String) -> Launch {
        var args = args
        var env = mailboxEnv(tabId: tabId)
        // Claude and Antigravity only tell their status line how much of
        // the rate limits is left, so we put ours in front of the user's.
        let exe = Bundle.main.executablePath
        let statusLine: StatusLineSettings? = switch agent {
        case .claude: exe.flatMap { claudeSettings(cwd, $0) }
        case .antigravity: exe.flatMap { antigravitySettings($0) }
        default: nil
        }
        if let statusLine {
            args += ["--settings", statusLine.settings]
            if let theirs = statusLine.userCommand { env[userStatusLineVar()] = theirs }
        }
        let (program, extraVar) = switch agent {
        case .claude: ("claude", "AGENTZ_CLAUDE_ARGS")
        case .antigravity: ("agy", "AGENTZ_AGY_ARGS")
        default: ("codex", "AGENTZ_CODEX_ARGS")
        }
        var argv = [program]
        // Extra flags go first so they also apply to `codex resume`.
        let extra = (ProcessInfo.processInfo.environment[extraVar] ?? "")
            .split(whereSeparator: \.isWhitespace).map(String.init)
        if agent == .codex, args.first == "resume" {
            argv += ["resume"] + extra + args.dropFirst()
        } else {
            argv += extra + args
        }
        return Launch(command: (["/usr/bin/env"] + argv).map(quoteIfNeeded).joined(separator: " "), env: env)
    }

    /// The user's login shell. Ghostty sees which shell it is and sets up
    /// its shell integration (folder reports, prompt marks).
    static func shell(tabId: String? = nil) -> Launch {
        Launch(command: quoteIfNeeded(ShellEnvironment.shell), env: mailboxEnv(tabId: tabId))
    }

    /// Environment passed into every agent and shell tab so `agentz msg`
    /// knows the calling tab and mailbox path.
    private static func mailboxEnv(tabId: String?) -> [String: String] {
        var env: [String: String] = [
            mailboxDbEnv(): mailboxDefaultPath(),
        ]
        if let tabId {
            env[mailboxTabIdEnv()] = tabId
        }
        if let exe = Bundle.main.executablePath {
            env["AGENTZ_BIN"] = exe
        }
        return env
    }

    /// The shell's name, e.g. "fish", used as its title.
    static var shellName: String {
        baseName(ShellEnvironment.shell)
    }
}

/// Plain words stay as they are, so Ghostty can still tell the shell from
/// the command.
private func quoteIfNeeded(_ s: String) -> String {
    let plain = !s.isEmpty && s.unicodeScalars.allSatisfy {
        CharacterSet.alphanumerics.contains($0) || "/._-+=:,@%".unicodeScalars.contains($0)
    }
    return plain ? s : shellQuote(s)
}
