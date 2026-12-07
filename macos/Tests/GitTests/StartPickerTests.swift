import Foundation
import AgentzCore
import Testing
@testable import agentz

struct StartPickerTests {
    @Test func homeIsFirstWithNoRecentFoldersAndTheCurrentFolderStaysSelected() throws {
        let here = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let (places, picked) = startPlaces(here: here, recents: [])
        let home = try #require(places.first)
        guard case let .folder(dir, repo) = home.choice else {
            Issue.record("Home must start a session in a folder")
            return
        }
        #expect(dir == NSHomeDirectory())
        #expect(repo == dir)
        #expect(home.always)
        #expect(home.matches(["~"]))
        #expect(picked == here)
    }

    @Test func aRecentAliasOfHomeSelectsTheSingleHomeRow() throws {
        let fm = FileManager.default
        let alias = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let home = NSHomeDirectory()
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: home)
        defer { try? fm.removeItem(at: alias) }

        let (places, picked) = startPlaces(here: alias.path, recents: [home, alias.path])
        #expect(places.first?.id == home)
        #expect(picked == home)
        let homeRows = places.filter { place in
            guard case let .folder(dir, _) = place.choice else { return false }
            return URL(fileURLWithPath: dir).resolvingSymlinksInPath().path
                == URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        }
        #expect(homeRows.count == 1)
    }

    @Test func projectsRootAppearsRightAfterHomeAndStaysPinned() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("Projects")
        let here = base.appendingPathComponent("Other")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: here, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let (places, picked) = startPlaces(here: here.path, recents: [], projectsRoot: root.path)
        #expect(places.count >= 3)
        #expect(places[0].id == NSHomeDirectory())
        #expect(places[0].pinned)
        #expect(places[1].id == root.standardizedFileURL.path)
        #expect(places[1].title == "Projects")
        #expect(places[1].always)
        #expect(places[1].pinned)
        #expect(places[1].matches(["projects"]))
        #expect(places[2].id == here.path)
        #expect(!places[2].pinned)
        #expect(picked == here.path)
    }

    @Test func aRecentAliasOfProjectsRootSelectsTheSingleProjectsRootRow() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("Projects")
        let alias = base.appendingPathComponent("ProjectsLink")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: root.path)
        defer { try? fm.removeItem(at: base) }

        let (places, picked) = startPlaces(here: alias.path, recents: [root.path, alias.path], projectsRoot: root.path)
        #expect(places[0].id == NSHomeDirectory())
        #expect(places[1].id == root.standardizedFileURL.path)
        #expect(picked == root.standardizedFileURL.path)
        let rootRows = places.filter { place in
            guard case let .folder(dir, _) = place.choice else { return false }
            return URL(fileURLWithPath: dir).resolvingSymlinksInPath().path
                == root.resolvingSymlinksInPath().path
        }
        #expect(rootRows.count == 1)
    }

    @Test func projectsRootEqualToHomeOrMissingIsNotAdded() throws {
        let fm = FileManager.default
        let here = fm.temporaryDirectory.resolvingSymlinksInPath().path
        let missing = fm.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)").path

        let (sameAsHome, _) = startPlaces(here: here, recents: [], projectsRoot: "~")
        #expect(sameAsHome.filter(\.pinned).count == 1)
        #expect(sameAsHome[0].id == NSHomeDirectory())

        let (missingPlaces, _) = startPlaces(here: here, recents: [], projectsRoot: missing)
        #expect(missingPlaces.filter(\.pinned).count == 1)
        #expect(missingPlaces[0].id == NSHomeDirectory())
    }

    @Test func normalizeDirectoryPathExpandsTildeAndTrims() {
        #expect(normalizeDirectoryPath(nil) == nil)
        #expect(normalizeDirectoryPath("   \n") == nil)
        #expect(normalizeDirectoryPath("~") == NSHomeDirectory())
        #expect(normalizeDirectoryPath("  ~/Projects/  ") == NSHomeDirectory() + "/Projects")
    }

    @Test func libraryReposFindsNestedReposButNotInsideThem() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let dirs = [
            "a/.git",                // a repo
            "a/sub/.git",            // inside a repo: not looked at
            "org/b/.git",            // nested one level
            "org/c",                 // not a repo
            ".hidden/d/.git",        // hidden: skipped
            "x/node_modules/e/.git", // node_modules: skipped
            "1/2/3/4/5/.git",        // too deep
        ]
        for dir in dirs {
            try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        // A linked worktree has a .git file.
        try fm.createDirectory(at: root.appendingPathComponent("wt"), withIntermediateDirectories: true)
        try "gitdir: /nowhere".write(to: root.appendingPathComponent("wt/.git"), atomically: true, encoding: .utf8)

        let repos = libraryRepos(under: root.path).map { String($0.dropFirst(root.path.count + 1)) }
        #expect(repos == ["a", "org/b", "wt"])
    }

    @Test func libraryRowsShowOnlyWhenSearchedAndSkipListedFolders() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let listed = base.appendingPathComponent("listed")
        let other = base.appendingPathComponent("other")
        try fm.createDirectory(at: listed, withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let (places, _) = startPlaces(here: listed.path, recents: [listed.path])
        let rows = libraryPlaces([listed.path, other.path], besides: places)
        #expect(rows.map(\.id) == [other.path])
        #expect(rows[0].searchOnly)
        #expect(!rows[0].always)
        #expect(rows[0].matches(["oth"]))
        if case let .folder(dir, repo) = rows[0].choice {
            #expect(dir == other.path)
            #expect(repo == other.path)
        } else {
            Issue.record("A library row starts a session in its folder")
        }
    }

    @Test func removingARecentRepoDropsEveryFolderOfItsWorktrees() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let root = base.appendingPathComponent("repo")
        let linked = base.appendingPathComponent("repo-linked")
        let other = base.appendingPathComponent("other")
        try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try git(["init", "-q", "-b", "main"], at: root)
        try git(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "one"], at: root)
        try git(["worktree", "add", "-q", "-b", "side", linked.path], at: root)

        let recents = [root.path, other.path, linked.path, root.appendingPathComponent("sub").path]
        let (places, _) = startPlaces(here: other.path, recents: recents)
        let repoRows = places.filter { $0.recent.map { realPath($0.root) } == realPath(root.path) }
        // The main checkout, the linked worktree and New Worktree….
        #expect(repoRows.count == 3)
        let otherRow = try #require(places.first { $0.id == other.path })
        #expect(otherRow.recent?.dir == other.path)
        #expect(places.first { $0.id == NSHomeDirectory() }?.recent == nil)
        #expect(places.first { $0.id == StartPlace.openFolder.id }?.recent == nil)

        let repo = try #require(repoRows.first?.recent)
        #expect(removingRecents(of: repo, from: recents) == [other.path])
        #expect(removingRecents(of: otherRow.recent!, from: recents) == [root.path, linked.path, root.appendingPathComponent("sub").path])
    }

    private func git(_ args: [String], at dir: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        process.currentDirectoryURL = dir
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "git \(args.joined(separator: " "))")
    }
}
