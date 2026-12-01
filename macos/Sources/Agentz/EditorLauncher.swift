import AppKit
import Foundation
import Observation

enum DefaultEditor: String, CaseIterable, Identifiable, Sendable {
    case zed
    case openidea
    case code

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .zed: "Zed"
        case .openidea: "OpenIDEA"
        case .code: "VSCode"
        }
    }

    var command: String { rawValue }

    var menuTitle: String {
        "\(displayName) (\(command))"
    }

    var openTitle: String {
        "Open in \(displayName)"
    }

    var openRepositoryHelp: String {
        "Open the repository in \(displayName)"
    }

    var bundleIdentifier: String? {
        switch self {
        case .zed: "dev.zed.Zed"
        case .openidea: nil
        case .code: "com.microsoft.VSCode"
        }
    }

    func bundledExecutableURL(in applicationURL: URL) -> URL? {
        switch self {
        case .zed:
            applicationURL
                .appendingPathComponent("Contents/MacOS")
                .appendingPathComponent("cli")
        case .openidea:
            nil
        case .code:
            applicationURL
                .appendingPathComponent("Contents/Resources/app/bin")
                .appendingPathComponent("code")
        }
    }

    func arguments(for repositoryRoot: URL) -> [String] {
        switch self {
        case .zed:
            ["--new", repositoryRoot.path]
        case .openidea, .code:
            [repositoryRoot.path]
        }
    }
}

@MainActor
@Observable
final class EditorSettings {
    static let shared = EditorSettings()
    static let defaultEditorKey = "defaultEditor"

    private(set) var editor: DefaultEditor
    @ObservationIgnored private let store: UserDefaults?

    convenience init() {
        self.init(store: SmokeTest.logPath == nil ? .standard : nil)
    }

    init(store: UserDefaults?) {
        self.store = store
        let raw = store?.string(forKey: Self.defaultEditorKey)
        self.editor = raw.flatMap(DefaultEditor.init(rawValue:)) ?? .zed
    }

    func set(_ editor: DefaultEditor) {
        self.editor = editor
        store?.set(editor.rawValue, forKey: Self.defaultEditorKey)
    }
}

struct EditorLaunchRequest: Equatable, Sendable {
    let editor: DefaultEditor
    let repositoryRoot: URL

    var arguments: [String] {
        editor.arguments(for: repositoryRoot)
    }

    func bundledExecutableURL(in applicationURL: URL) -> URL? {
        editor.bundledExecutableURL(in: applicationURL)
    }
}

struct EditorNotInstalledError: LocalizedError, Sendable {
    let editor: DefaultEditor

    var errorDescription: String? {
        if editor.bundleIdentifier != nil {
            return "\(editor.displayName) is not installed. Install \(editor.displayName) and try again."
        }
        return "\(editor.displayName) (\(editor.command)) was not found. Make sure \(editor.command) is installed and on your PATH."
    }
}

struct EditorLaunchError: LocalizedError, Sendable {
    let editor: DefaultEditor
    let detail: String

    var errorDescription: String? {
        "Agentz could not open \(editor.displayName): \(detail)"
    }
}

@MainActor
struct EditorLauncher {
    func openRepository(
        at root: URL,
        in editor: DefaultEditor? = nil
    ) async throws {
        let editor = editor ?? EditorSettings.shared.editor
        let request = EditorLaunchRequest(editor: editor, repositoryRoot: root)
        let searchPath = GitClient.commandSearchPath(
            inheritedPath: ProcessInfo.processInfo.environment["PATH"]
        )
        let executableURL = try resolveExecutable(for: request, searchPath: searchPath)

        try await Task.detached(priority: .userInitiated) {
            try await request.run(executableURL: executableURL, searchPath: searchPath)
        }.value
    }

    private func resolveExecutable(
        for request: EditorLaunchRequest,
        searchPath: String
    ) throws -> URL {
        if let onPath = GitClient.executableURL(
            named: request.editor.command,
            searchPath: searchPath,
            workingDirectory: request.repositoryRoot
        ) {
            return onPath
        }

        if let bundleIdentifier = request.editor.bundleIdentifier,
           let applicationURL = NSWorkspace.shared.urlForApplication(
               withBundleIdentifier: bundleIdentifier
           ) {
            guard let bundled = request.bundledExecutableURL(in: applicationURL),
                  FileManager.default.isExecutableFile(atPath: bundled.path) else {
                throw EditorLaunchError(
                    editor: request.editor,
                    detail: "The \(request.editor.displayName) command-line tool is missing."
                )
            }
            return bundled
        }

        throw EditorNotInstalledError(editor: request.editor)
    }
}

private extension EditorLaunchRequest {
    func run(executableURL: URL, searchPath: String) async throws {
        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = repositoryRoot
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = searchPath
        process.environment = environment
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        try process.run()

        let outputTask = Task.detached {
            outputPipe.fileHandleForReading.readDataToEndOfFile()
        }
        let errorTask = Task.detached {
            errorPipe.fileHandleForReading.readDataToEndOfFile()
        }

        process.waitUntilExit()
        let output = String(decoding: await outputTask.value, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let error = String(decoding: await errorTask.value, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard process.terminationStatus == 0 else {
            let detail = error.isEmpty ? output : error
            throw EditorLaunchError(
                editor: editor,
                detail: detail.isEmpty ? "The \(editor.displayName) command-line tool failed." : detail
            )
        }
    }
}
