import AgentzCore
import Foundation

private let msgUsage = """
usage: agentz msg peers [--split] [--all] [--json]
       agentz msg read <peer> [--turns N] [--json]
       agentz msg send <peer> [message...] [--reply-to ID] [--no-wake] [--wait SECS] [--json]
       agentz msg inbox [--all] [--thread ID] [--tab ID] [--peek] [--json]
       agentz msg board [read [--limit N] | post [message...]] [--channel NAME] [--json]
       agentz msg install | uninstall

`<peer>` matches a tab ID prefix, session ID prefix, agent name (`claude`,
`codex`, `antigravity`/`agy`), branch name, or title substring.
When `send` or `board post` gets no message argument, it reads from stdin.
"""

func runMsgCLI(_ args: [String]) -> Int32 {
    guard let sub = args.first else {
        print(msgUsage)
        return 0
    }
    let rest = Array(args.dropFirst())
    do {
        switch sub {
        case "peers", "ls", "list":
            try cmdPeers(rest)
        case "read":
            try cmdRead(rest)
        case "send":
            try cmdSend(rest)
        case "inbox":
            try cmdInbox(rest)
        case "board":
            try cmdBoard(rest)
        case "install", "uninstall":
            print(try configureMessagingSkill(sub))
        case "-h", "--help", "help":
            print(msgUsage)
        default:
            writeErr("agentz msg: unknown subcommand '\(sub)'\n\(msgUsage)\n")
            return 2
        }
        return 0
    } catch {
        writeErr("agentz msg: \(errorMessage(error))\n")
        return 1
    }
}

private func cmdPeers(_ args: [String]) throws {
    var all = false
    var splitOnly = false
    var asJSON = false
    for arg in args {
        switch arg {
        case "--all", "-a": all = true
        case "--split", "-s": splitOnly = true
        case "--json": asJSON = true
        case "-h", "--help":
            print("usage: agentz msg peers [--split] [--all] [--json]")
            return
        default:
            throw MsgCLIError("unknown option '\(arg)'")
        }
    }
    let cwd = FileManager.default.currentDirectoryPath
    let selfId = ProcessInfo.processInfo.environment[mailboxTabIdEnv()]
    let allPeers = try mailboxListPeers(nil, true)
    let mySplit = selfId.flatMap { id in allPeers.first { $0.tabId == id }?.splitGroup }
    let peers: [Peer]
    if splitOnly {
        guard let mySplit else {
            if asJSON {
                printJSON([])
            } else {
                print("This tab is not sharing a split screen.")
            }
            return
        }
        peers = allPeers.filter { $0.splitGroup == mySplit }
    } else if all {
        peers = allPeers
    } else {
        let repo = repoKey(cwd)
        peers = allPeers.filter { $0.repoRoot == repo || (mySplit != nil && $0.splitGroup == mySplit) }
    }
    if asJSON {
        printJSON(peers.map { peerDict($0, callerSplit: mySplit) })
        return
    }
    if peers.isEmpty {
        print(all ? "No running agentz peers." : "No running agentz peers in this repo. Try `agentz msg peers --all`.")
        return
    }
    let showSplit = peers.contains { $0.splitGroup != nil }
    var rows: [[String]] = showSplit
        ? [["", "ID", "AGENT", "STATUS", "SPLIT", "BRANCH", "TITLE"]]
        : [["", "ID", "AGENT", "STATUS", "BRANCH", "TITLE"]]
    for p in peers {
        let mark = p.tabId == selfId ? "*" : ""
        let id = String(p.tabId.prefix(8))
        let status = peerStatusLabel(p.status)
        let branch = p.branch ?? "-"
        let title = p.action.map { "\(p.title) (\($0))" } ?? p.title
        if showSplit {
            let splitLabel: String = if let g = p.splitGroup {
                g == mySplit ? "same" : "other"
            } else {
                "-"
            }
            rows.append([mark, id, p.agent.name, status, splitLabel, branch, title])
        } else {
            rows.append([mark, id, p.agent.name, status, branch, title])
        }
    }
    printTable(rows)
}

private func cmdRead(_ args: [String]) throws {
    var target: String?
    var turns: UInt32 = 3
    var asJSON = false
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--turns", "-n":
            i += 1
            guard i < args.count, let n = UInt32(args[i]), n > 0 else {
                throw MsgCLIError("--turns requires a positive integer")
            }
            turns = n
        case "--json":
            asJSON = true
        case "-h", "--help":
            print("usage: agentz msg read <peer> [--turns N] [--json]")
            return
        default:
            if args[i].hasPrefix("-") { throw MsgCLIError("unknown option '\(args[i])'") }
            if target == nil {
                target = args[i]
            } else {
                throw MsgCLIError("unexpected argument '\(args[i])'")
            }
        }
        i += 1
    }
    guard let target else { throw MsgCLIError("usage: agentz msg read <peer> [--turns N] [--json]") }
    let cwd = FileManager.default.currentDirectoryPath
    let caller = ProcessInfo.processInfo.environment[mailboxTabIdEnv()]
    let peer = try mailboxResolvePeer(target, caller, repoKey(cwd))
    guard let sessionId = peer.sessionId, !sessionId.isEmpty else {
        if asJSON {
            printJSON(["peer": peerDict(peer), "turns": []])
        } else {
            print("\(peer.agent.name) [\(peer.tabId.prefix(8))] has no transcript yet.")
        }
        return
    }
    guard let preview = transcriptPreview(peer.agent, sessionId, turns) else {
        if asJSON {
            printJSON(["peer": peerDict(peer), "turns": []])
        } else {
            print("Could not read transcript for \(peer.agent.name) [\(peer.tabId.prefix(8))].")
        }
        return
    }
    if asJSON {
        printJSON([
            "peer": peerDict(peer),
            "has_older": preview.hasOlder,
            "turns": preview.turns.map { ["prompt": $0.prompt, "answer": $0.answer] },
        ])
        return
    }
    let header = "\(peer.agent.name) [\(peer.tabId.prefix(8))] — \(peer.title)"
    print(header)
    print(String(repeating: "─", count: min(header.count, 72)))
    if preview.turns.isEmpty {
        print("(no turns yet)")
        return
    }
    for (idx, turn) in preview.turns.enumerated() {
        if idx > 0 { print("") }
        if !turn.prompt.isEmpty {
            print("USER:\n\(turn.prompt)")
        }
        if !turn.answer.isEmpty {
            if !turn.prompt.isEmpty { print("") }
            print("ASSISTANT:\n\(turn.answer)")
        }
    }
}

private func cmdSend(_ args: [String]) throws {
    var target: String?
    var messageParts: [String] = []
    var replyTo: Int64?
    var noWake = false
    var waitSecs: UInt64?
    var asJSON = false
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--reply-to", "-r":
            i += 1
            guard i < args.count, let id = Int64(args[i]) else {
                throw MsgCLIError("--reply-to requires a message ID")
            }
            replyTo = id
        case "--no-wake":
            noWake = true
        case "--wait", "-w":
            i += 1
            guard i < args.count, let secs = UInt64(args[i]), secs > 0 else {
                throw MsgCLIError("--wait requires a positive number of seconds")
            }
            waitSecs = secs
        case "--json":
            asJSON = true
        case "-h", "--help":
            print("usage: agentz msg send <peer> [message...] [--reply-to ID] [--no-wake] [--wait SECS] [--json]")
            return
        case "--":
            messageParts.append(contentsOf: args[(i + 1)...])
            i = args.count
            continue
        default:
            if args[i].hasPrefix("-") {
                throw MsgCLIError("unknown option '\(args[i])' (use '--' before message text starting with '-')")
            }
            if target == nil {
                target = args[i]
            } else {
                messageParts.append(args[i])
            }
        }
        i += 1
    }
    guard let target else {
        throw MsgCLIError("usage: agentz msg send <peer> [message...] [--reply-to ID] [--no-wake] [--wait SECS]")
    }
    let body = try readMessageBody(messageParts)
    let cwd = FileManager.default.currentDirectoryPath
    let caller = ProcessInfo.processInfo.environment[mailboxTabIdEnv()]
    let result = try mailboxSend(
        target,
        body,
        caller,
        nil,
        repoKey(cwd),
        replyTo,
        noWake ? .inbox : .wake,
        mailboxMaxHops()
    )

    var reply: MailboxMessage?
    if let waitSecs, !result.hopLimitReached {
        reply = try mailboxWaitReply(
            result.message.id,
            result.message.threadId,
            result.target.tabId,
            caller,
            waitSecs
        )
    }

    if asJSON {
        var payload: [String: Any] = [
            "message": messageDict(result.message),
            "target": peerDict(result.target),
            "hop_limit_reached": result.hopLimitReached,
        ]
        if let reply { payload["reply"] = messageDict(reply) }
        printJSON(payload)
        return
    }

    let shortTarget = String(result.target.tabId.prefix(8))
    let statusNote: String
    if result.hopLimitReached {
        statusNote = "paused (hop limit \(mailboxMaxHops()) reached; human input needed)"
    } else if noWake {
        statusNote = "queued in inbox (no wake)"
    } else {
        statusNote = "queued for wake"
    }
    print("Sent #\(result.message.id) to \(result.target.agent.name) [\(shortTarget)] — \(statusNote) (thread \(result.message.threadId.prefix(8)))")
    if let reply {
        print("")
        print("Reply #\(reply.id) from \(reply.fromLabel):")
        print(reply.body)
    } else if waitSecs != nil, !result.hopLimitReached {
        print("No reply within \(waitSecs!)s. Check later with `agentz msg inbox`.")
    }
}

private func cmdInbox(_ args: [String]) throws {
    var all = false
    var thread: String?
    var tabOverride: String?
    var peek = false
    var asJSON = false
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--all", "-a": all = true
        case "--peek": peek = true
        case "--json": asJSON = true
        case "--thread", "-t":
            i += 1
            guard i < args.count else { throw MsgCLIError("--thread requires a thread ID") }
            thread = args[i]
        case "--tab":
            i += 1
            guard i < args.count else { throw MsgCLIError("--tab requires a tab ID") }
            tabOverride = args[i]
        case "-h", "--help":
            print("usage: agentz msg inbox [--all] [--thread ID] [--tab ID] [--peek] [--json]")
            return
        default:
            throw MsgCLIError("unknown option '\(args[i])'")
        }
        i += 1
    }
    guard let rawTab = tabOverride ?? ProcessInfo.processInfo.environment[mailboxTabIdEnv()], !rawTab.isEmpty else {
        throw MsgCLIError("not inside an agentz tab ($AGENTZ_TAB_ID is unset). Pass --tab <id> to inspect a tab's inbox.")
    }
    let tabId: String
    if let tabOverride,
       let resolved = try? mailboxResolvePeer(tabOverride, nil, repoKey(FileManager.default.currentDirectoryPath))
    {
        tabId = resolved.tabId
    } else {
        tabId = rawTab
    }
    let messages = try mailboxReadInbox(tabId, !all, thread, !peek)
    if asJSON {
        printJSON(messages.map(messageDict))
        return
    }
    if messages.isEmpty {
        print(all ? "Inbox is empty." : "No unread messages.")
        return
    }
    for (idx, msg) in messages.enumerated() {
        if idx > 0 { print("") }
        var meta = "#\(msg.id) from \(msg.fromLabel)"
        if let replyTo = msg.replyTo { meta += " (reply to #\(replyTo))" }
        meta += " [thread \(msg.threadId.prefix(8))]"
        print(meta)
        print(msg.body)
    }
}

private func cmdBoard(_ args: [String]) throws {
    var mode = "read"
    var rest = args
    if let first = rest.first, first == "read" || first == "post" {
        mode = first
        rest.removeFirst()
    }
    var channel: String?
    var limit: UInt32 = 20
    var asJSON = false
    var parts: [String] = []
    var i = 0
    while i < rest.count {
        switch rest[i] {
        case "--channel", "-c":
            i += 1
            guard i < rest.count else { throw MsgCLIError("--channel requires a name") }
            channel = rest[i]
        case "--limit", "-n":
            i += 1
            guard i < rest.count, let n = UInt32(rest[i]), n > 0 else {
                throw MsgCLIError("--limit requires a positive integer")
            }
            limit = n
        case "--json":
            asJSON = true
        case "-h", "--help":
            print("usage: agentz msg board [read [--limit N] | post [message...]] [--channel NAME] [--json]")
            return
        case "--":
            parts.append(contentsOf: rest[(i + 1)...])
            i = rest.count
            continue
        default:
            if rest[i].hasPrefix("-") {
                throw MsgCLIError("unknown option '\(rest[i])' (use '--' before text starting with '-')")
            }
            parts.append(rest[i])
        }
        i += 1
    }
    let resolvedChannel = channel ?? "repo:\(repoKey(FileManager.default.currentDirectoryPath))"
    if mode == "post" {
        let body = try readMessageBody(parts)
        let caller = ProcessInfo.processInfo.environment[mailboxTabIdEnv()]
        let msg = try mailboxPostBoard(resolvedChannel, caller, nil, body)
        if asJSON {
            printJSON(messageDict(msg))
        } else {
            print("Posted #\(msg.id) to board \(resolvedChannel)")
        }
    } else {
        let messages = try mailboxReadBoard(resolvedChannel, limit)
        if asJSON {
            printJSON(messages.map(messageDict))
            return
        }
        if messages.isEmpty {
            print("No board posts for \(resolvedChannel).")
            return
        }
        for (idx, msg) in messages.enumerated() {
            if idx > 0 { print("") }
            print("#\(msg.id) \(msg.fromLabel):")
            print(msg.body)
        }
    }
}

private func readMessageBody(_ parts: [String]) throws -> String {
    if !parts.isEmpty {
        return parts.joined(separator: " ")
    }
    if isatty(STDIN_FILENO) != 0 {
        throw MsgCLIError("message text required (pass as argument or pipe via stdin)")
    }
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty {
        throw MsgCLIError("message body from stdin is empty")
    }
    return text
}

private func peerStatusLabel(_ status: PeerStatus) -> String {
    switch status {
    case .idle: "idle"
    case .busy: "busy"
    case .waiting: "waiting"
    case .closed: "closed"
    }
}

private func messageStatusLabel(_ status: MessageStatus) -> String {
    switch status {
    case .queued: "queued"
    case .injected: "injected"
    case .read: "read"
    case .paused: "paused"
    }
}

private func deliveryLabel(_ mode: DeliveryMode) -> String {
    switch mode {
    case .wake: "wake"
    case .inbox: "inbox"
    }
}

private func peerDict(_ p: Peer, callerSplit: String? = nil) -> [String: Any] {
    var d: [String: Any] = [
        "tab_id": p.tabId,
        "app_pid": p.appPid,
        "agent": p.agent.name,
        "title": p.title,
        "cwd": p.cwd,
        "repo_root": p.repoRoot,
        "status": peerStatusLabel(p.status),
        "updated_at": p.updatedAt,
        "same_split": callerSplit != nil && p.splitGroup == callerSplit,
    ]
    if let sessionId = p.sessionId { d["session_id"] = sessionId }
    if let branch = p.branch { d["branch"] = branch }
    if let action = p.action { d["action"] = action }
    if let splitGroup = p.splitGroup { d["split_group"] = splitGroup }
    return d
}

private func messageDict(_ m: MailboxMessage) -> [String: Any] {
    var d: [String: Any] = [
        "id": m.id,
        "thread_id": m.threadId,
        "from_label": m.fromLabel,
        "body": m.body,
        "deliver": deliveryLabel(m.deliver),
        "status": messageStatusLabel(m.status),
        "hop_count": m.hopCount,
        "created_at": m.createdAt,
    ]
    if let replyTo = m.replyTo { d["reply_to"] = replyTo }
    if let fromTabId = m.fromTabId { d["from_tab_id"] = fromTabId }
    if let toTabId = m.toTabId { d["to_tab_id"] = toTabId }
    if let channel = m.channel { d["channel"] = channel }
    if let deliveredAt = m.deliveredAt { d["delivered_at"] = deliveredAt }
    if let readAt = m.readAt { d["read_at"] = readAt }
    return d
}

private func printJSON(_ object: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else {
        return
    }
    print(String(decoding: data, as: UTF8.self))
}

private func printTable(_ rows: [[String]]) {
    guard let first = rows.first else { return }
    var widths = Array(repeating: 0, count: first.count)
    for row in rows {
        for (i, col) in row.enumerated() where i < widths.count - 1 {
            widths[i] = max(widths[i], col.count)
        }
    }
    for row in rows {
        let line = row.enumerated().map { i, col in
            if i == row.count - 1 { return col }
            let pad = max(0, widths[i] - col.count)
            return col + String(repeating: " ", count: pad)
        }.joined(separator: "  ")
        print(line)
    }
}

private func writeErr(_ s: String) {
    FileHandle.standardError.write(Data(s.utf8))
}

private struct MsgCLIError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
