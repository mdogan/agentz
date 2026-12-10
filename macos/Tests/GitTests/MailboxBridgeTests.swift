import AgentzCore
import Testing
@testable import agentz

struct MailboxBridgeTests {
    @Test func sanitizeForPTYStripsControlAndBidiCharacters() {
        let malicious = "hello\u{001B}[201~rm -rf\u{0007}\u{007F}\u{009B}2J\u{202E}world\t!"
        let cleaned = MailboxBridge.sanitizeForPTY(malicious)
        #expect(cleaned == "hello[201~rm -rf2Jworld !")
    }

    @Test func formatWakeLineSanitizesSenderAndInlinesShortBody() {
        let msg = MailboxMessage(
            id: 7,
            threadId: "t1",
            replyTo: nil,
            fromTabId: "abcd1234-5678",
            fromLabel: "claude\u{001B}[31m [abcd1234]",
            toTabId: "ffff9999-0000",
            channel: nil,
            body: "Review\u{001B}[201~ ready",
            deliver: .wake,
            status: .queued,
            hopCount: 0,
            createdAt: 0,
            deliveredAt: nil,
            readAt: nil
        )
        let (line, inlined) = MailboxBridge.formatWakeLine([msg])
        #expect(inlined == true)
        #expect(!line.contains("\u{001B}"))
        #expect(line.contains("[agentz msg #7 from claude[31m [abcd1234]]: Review[201~ ready"))
    }
}
