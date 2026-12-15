import AgentzCore
import Foundation
import XCTest

final class MailboxTests: XCTestCase {
    private var tempDir: URL!
    private var previousDbEnv: String?

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentz-mailbox-swift-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        previousDbEnv = ProcessInfo.processInfo.environment[mailboxDbEnv()]
        let dbPath = tempDir.appendingPathComponent("mailbox.db").path
        setenv(mailboxDbEnv(), dbPath, 1)
    }

    override func tearDown() {
        if let previousDbEnv {
            setenv(mailboxDbEnv(), previousDbEnv, 1)
        } else {
            unsetenv(mailboxDbEnv())
        }
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testPeerSyncSendWakeAndInboxRoundTrip() throws {
        let pid = UInt32(getpid())
        let now = Int64(Date().timeIntervalSince1970)
        let repo = "/tmp/demo-repo"
        let claude = Peer(
            tabId: "aaaa1111",
            appPid: pid,
            agent: .claude,
            sessionId: "sess-claude",
            title: "Auth",
            cwd: repo,
            repoRoot: repo,
            branch: "main",
            status: .idle,
            action: nil,
            updatedAt: now,
            splitGroup: "\(pid):shown"
        )
        let codex = Peer(
            tabId: "bbbb2222",
            appPid: pid,
            agent: .codex,
            sessionId: "sess-codex",
            title: "JWT",
            cwd: repo,
            repoRoot: repo,
            branch: "fix/jwt",
            status: .idle,
            action: nil,
            updatedAt: now,
            splitGroup: "\(pid):shown"
        )

        try mailboxSyncPeers(pid, [claude, codex])
        let listed = try mailboxListPeers(repo, false)
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed[0].splitGroup, "\(pid):shown")

        let sent = try mailboxSend(
            "codex",
            "Check token expiry",
            "aaaa1111",
            nil,
            repo,
            nil,
            mailboxMaxHops()
        )
        XCTAssertFalse(sent.hopLimitReached)
        XCTAssertEqual(sent.target.tabId, "bbbb2222")
        XCTAssertEqual(sent.message.status, .queued)

        let wakes = try mailboxPendingWakes(pid)
        XCTAssertEqual(wakes.map(\.id), [sent.message.id])

        let thread = sent.message.threadId
        try mailboxSetThreadPaused(thread, true)
        XCTAssertEqual(try mailboxPausedThreads(), [thread])
        let threads = try mailboxTabThreads(pid)
        XCTAssertEqual(Set(threads.map(\.tabId)), ["aaaa1111", "bbbb2222"])
        XCTAssertTrue(threads.allSatisfy { $0.threadId == thread && $0.paused })
        XCTAssertTrue(try mailboxPendingWakes(pid).isEmpty)
        try mailboxSetThreadPaused(thread, false)
        XCTAssertTrue(try mailboxPausedThreads().isEmpty)
        XCTAssertEqual(try mailboxPendingWakes(pid).map(\.id), [sent.message.id])

        try mailboxMarkInjected([sent.message.id], false)
        XCTAssertTrue(try mailboxPendingWakes(pid).isEmpty)

        let unread = try mailboxReadInbox("bbbb2222", true, nil, true)
        XCTAssertEqual(unread.count, 1)
        XCTAssertEqual(unread[0].body, "Check token expiry")
        XCTAssertEqual(unread[0].status, .read)

        XCTAssertTrue(try mailboxReadInbox("bbbb2222", true, nil, true).isEmpty)

        // Verify paused counts, resume, and inlined mark-read round-trip across UniFFI.
        let paused = try mailboxSend(
            "claude",
            "Over limit",
            "bbbb2222",
            nil,
            repo,
            sent.message.id,
            1
        )
        XCTAssertTrue(paused.hopLimitReached)
        let countsBefore = try mailboxTabCounts(pid)
        XCTAssertEqual(countsBefore["aaaa1111"], TabMessageCounts(unread: 0, paused: 1))

        let resumed = try mailboxResumePaused("aaaa1111")
        XCTAssertEqual(resumed, 1)
        let countsAfter = try mailboxTabCounts(pid)
        XCTAssertEqual(countsAfter["aaaa1111"], TabMessageCounts(unread: 1, paused: 0))

        try mailboxMarkInjected([paused.message.id], true)
        XCTAssertNil(try mailboxTabCounts(pid)["aaaa1111"])
    }

    func testDefaultPathUsesTmpUid() {
        unsetenv(mailboxDbEnv())
        let path = mailboxDefaultPath()
        XCTAssertEqual(path, "/tmp/agentz-\(geteuid())/mailbox.db")
    }
}
