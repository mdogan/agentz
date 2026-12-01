import Foundation
import Testing
@testable import agentz

struct EditorLauncherTests {
    @Test
    func targetsZedApplicationWithRepositoryRoot() {
        let root = URL(fileURLWithPath: "/tmp/My Repository", isDirectory: true)
        let request = EditorLaunchRequest(editor: .zed, repositoryRoot: root)
        let application = URL(fileURLWithPath: "/Applications/Zed.app", isDirectory: true)

        #expect(DefaultEditor.zed.displayName == "Zed")
        #expect(DefaultEditor.zed.command == "zed")
        #expect(DefaultEditor.zed.menuTitle == "Zed (zed)")
        #expect(DefaultEditor.zed.openTitle == "Open in Zed")
        #expect(DefaultEditor.zed.bundleIdentifier == "dev.zed.Zed")
        #expect(request.repositoryRoot == root)
        #expect(request.arguments == ["--new", "/tmp/My Repository"])
        #expect(
            request.bundledExecutableURL(in: application)?.path
                == "/Applications/Zed.app/Contents/MacOS/cli"
        )
    }

    @Test
    func targetsOpenIDEAWithRepositoryRoot() {
        let root = URL(fileURLWithPath: "/tmp/My Repository", isDirectory: true)
        let request = EditorLaunchRequest(editor: .openidea, repositoryRoot: root)
        let application = URL(fileURLWithPath: "/Applications/IntelliJ IDEA.app", isDirectory: true)

        #expect(DefaultEditor.openidea.displayName == "OpenIDEA")
        #expect(DefaultEditor.openidea.command == "openidea")
        #expect(DefaultEditor.openidea.menuTitle == "OpenIDEA (openidea)")
        #expect(DefaultEditor.openidea.openTitle == "Open in OpenIDEA")
        #expect(DefaultEditor.openidea.bundleIdentifier == nil)
        #expect(request.arguments == ["/tmp/My Repository"])
        #expect(request.bundledExecutableURL(in: application) == nil)
    }

    @Test
    func targetsVSCodeWithRepositoryRoot() {
        let root = URL(fileURLWithPath: "/tmp/My Repository", isDirectory: true)
        let request = EditorLaunchRequest(editor: .code, repositoryRoot: root)
        let application = URL(fileURLWithPath: "/Applications/Visual Studio Code.app", isDirectory: true)

        #expect(DefaultEditor.code.displayName == "VSCode")
        #expect(DefaultEditor.code.command == "code")
        #expect(DefaultEditor.code.menuTitle == "VSCode (code)")
        #expect(DefaultEditor.code.openTitle == "Open in VSCode")
        #expect(DefaultEditor.code.bundleIdentifier == "com.microsoft.VSCode")
        #expect(request.arguments == ["/tmp/My Repository"])
        #expect(
            request.bundledExecutableURL(in: application)?.path
                == "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"
        )
    }

    @Test
    func describesMissingEditor() {
        #expect(
            EditorNotInstalledError(editor: .zed).errorDescription
                == "Zed is not installed. Install Zed and try again."
        )
        #expect(
            EditorNotInstalledError(editor: .code).errorDescription
                == "VSCode is not installed. Install VSCode and try again."
        )
        #expect(
            EditorNotInstalledError(editor: .openidea).errorDescription
                == "OpenIDEA (openidea) was not found. Make sure openidea is installed and on your PATH."
        )
    }

    @Test
    func describesLaunchFailure() {
        #expect(
            EditorLaunchError(editor: .zed, detail: "permission denied").errorDescription
                == "Agentz could not open Zed: permission denied"
        )
        #expect(
            EditorLaunchError(editor: .openidea, detail: "not executable").errorDescription
                == "Agentz could not open OpenIDEA: not executable"
        )
    }

    @Test
    @MainActor
    func persistsDefaultEditorSetting() {
        let suite = "EditorLauncherTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = EditorSettings(store: defaults)
        #expect(initial.editor == .zed)

        initial.set(.openidea)
        #expect(initial.editor == .openidea)
        #expect(defaults.string(forKey: EditorSettings.defaultEditorKey) == "openidea")

        let reloaded = EditorSettings(store: defaults)
        #expect(reloaded.editor == .openidea)

        reloaded.set(.code)
        #expect(EditorSettings(store: defaults).editor == .code)

        defaults.set("unknown-editor", forKey: EditorSettings.defaultEditorKey)
        #expect(EditorSettings(store: defaults).editor == .zed)
    }
}
