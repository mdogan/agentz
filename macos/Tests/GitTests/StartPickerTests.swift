import Foundation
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
}
