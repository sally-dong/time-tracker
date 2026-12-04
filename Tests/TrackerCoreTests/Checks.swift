import Foundation
import TrackerCore

// A tiny test runner that also works with Command Line Tools, without full Xcode.
struct CheckFailure: Error { let message: String }
func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw CheckFailure(message: message) }
}
func expectFailure(_ operation: () throws -> Void) throws {
    do { try operation() } catch { return }
    throw CheckFailure(message: "Expected validation to fail")
}

@main
enum Checks {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static func main() throws {
        let tests: [(String, () throws -> Void)] = [
            ("Switching projects and pausing", transitions),
            ("Interrupted timer recovery", recovery),
            ("Editing and overlap validation", editing),
            ("Merging overlapping project blocks", merging),
            ("Merging short gaps and existing history", nearby),
            ("Midnight and daylight saving totals", totals),
            ("Persistence, backup, and damaged data", persistence),
            ("Including idle time", idle)
        ]
        for (name, test) in tests { try test(); print("PASS  \(name)") }
        print("\(tests.count) checks passed.")
    }

    static func transitions() throws {
        var data = TrackerData()
        let firstID = data.selectedProjectID
        let second = Project(name: "Second", color: "green")
        try data.saveProject(second)
        data.start(at: start)
        data.select(second.id, at: start.addingTimeInterval(60))
        data.pause(at: start.addingTimeInterval(180))
        data.pause(at: start.addingTimeInterval(200))
        try check(data.active == nil, "Pause must stop timer")
        try check(data.entries.map(\.duration) == [60, 120], "Incorrect session durations")
        try check(data.entries.map(\.projectID) == [firstID, second.id], "Incorrect project assignment")
        try check(data.entries[0].end == data.entries[1].start, "Switch must not leave a gap")
    }

    static func recovery() throws {
        var data = TrackerData()
        data.start(at: start)
        data.active?.checkpoint = start.addingTimeInterval(30)
        data.recoverInterruptedSession()
        data.recoverInterruptedSession()
        try check(data.active == nil, "Recovered timer must stay paused")
        try check(data.entries.map(\.duration) == [30], "Must only recover through checkpoint, once")
    }

    static func editing() throws {
        var data = TrackerData()
        let id = data.selectedProjectID
        let now = start.addingTimeInterval(1000)
        let original = TimeEntry(projectID: id, start: start, end: start.addingTimeInterval(60))
        let other = Project(name: "Other", color: "green")
        try data.saveProject(other)
        try data.saveEntry(original, now: now)
        try expectFailure { try data.saveEntry(TimeEntry(projectID: id, start: start, end: start), now: now) }
        try expectFailure { try data.saveEntry(TimeEntry(projectID: other.id, start: start.addingTimeInterval(30), end: start.addingTimeInterval(90)), now: now) }
        try expectFailure { try data.saveEntry(TimeEntry(projectID: id, start: now, end: now.addingTimeInterval(60)), now: now) }
        var changed = original
        changed.end = start.addingTimeInterval(90)
        try data.saveEntry(changed, now: now)
        data.start(at: start.addingTimeInterval(300))
        let runningID = data.active!.id
        try data.saveEntry(TimeEntry(id: runningID, projectID: id, start: start.addingTimeInterval(300), end: now), now: now)
        try check(data.active == nil && data.entries.count == 2, "Active edit must pause and save exactly one block")
        data.deleteEntry(original.id)
        try check(data.entries.count == 1, "Delete must remove the selected block")
    }

    static func totals() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let day = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let interval = calendar.dateInterval(of: .day, for: day)!
        try check(interval.duration == 25 * 3600, "Fixture must span the fall daylight saving transition")
        var data = TrackerData()
        try data.saveEntry(TimeEntry(projectID: data.selectedProjectID,
                                    start: day.addingTimeInterval(-3600), end: interval.end.addingTimeInterval(3600)),
                           now: interval.end.addingTimeInterval(3600))
        try check(data.duration(in: interval, now: interval.end) == 25 * 3600, "Totals must clip to the actual day")
    }

    static func merging() throws {
        let at = { (seconds: Double) in start.addingTimeInterval(seconds) }
        var data = TrackerData()
        let projectID = data.selectedProjectID
        let entry = { (from: Double, to: Double) in
            TimeEntry(projectID: projectID, start: at(from), end: at(to))
        }
        try data.saveEntry(entry(0, 60), now: at(1000))
        try data.saveEntry(entry(300, 360), now: at(1000))
        try data.saveEntry(entry(30, 330), now: at(1000))
        try check(data.entries.count == 1 && data.entries[0].start == at(0) && data.entries[0].end == at(360),
                  "A bridging entry must merge all intersecting blocks without double-counting")
        try data.saveEntry(entry(45, 90), now: at(1000))
        try check(data.entries.map(\.duration) == [360], "A contained entry must leave one block with the full duration")

        let adjacent = entry(360, 420)
        try data.saveEntry(adjacent, now: at(1000))
        try check(data.entries.count == 1, "Touching blocks for the same project must merge")
        var edited = data.entries[0]
        edited.start = at(-60)
        try data.saveEntry(edited, now: at(1000))
        try check(data.entries.count == 1 && data.entries[0].id == edited.id && data.entries[0].duration == 480,
                  "Editing into a same-project block must merge without duplicating the edited entry")

        let other = Project(name: "Other", color: "green")
        try data.saveProject(other)
        try data.saveEntry(TimeEntry(projectID: other.id, start: at(460), end: at(500)), now: at(1000))
        let beforeConflict = data
        try expectFailure { try data.saveEntry(entry(400, 480), now: at(1000)) }
        try check(data == beforeConflict, "A different-project conflict must leave every block unchanged")

        data.start(at: at(700))
        let runningID = data.active!.id
        try data.saveEntry(entry(650, 750), now: at(800))
        try check(data.active?.id == runningID && data.active?.start == at(650) && data.entries.count == 2,
                  "Merging missed time into an active block must preserve its running timer")
        let beforeRunningConflict = data
        try expectFailure {
            try data.saveEntry(TimeEntry(projectID: other.id, start: at(750), end: at(780)), now: at(800))
        }
        try check(data == beforeRunningConflict, "A conflict must not pause or change an active block")
        try data.saveEntry(TimeEntry(id: runningID, projectID: projectID, start: at(650), end: at(800)), now: at(800))
        try check(data.active == nil && data.entries.count == 3,
                  "Explicitly editing the active block must still save and pause")
    }

    static func nearby() throws {
        let at = { (seconds: Double) in start.addingTimeInterval(seconds) }
        var data = TrackerData()
        data.start(at: at(0))
        data.pause(at: at(60))
        data.start(at: at(180))
        let runningID = data.active!.id
        try check(data.entries.isEmpty && data.active?.start == at(0), "Resuming after exactly two minutes must rejoin the block")
        data.pause(at: at(240))
        try check(data.entries.count == 1 && data.entries[0].id == runningID && data.entries[0].duration == 240,
                  "Pausing must retain the running ID and include the short gap")
        data.start(at: at(361))
        try check(data.entries.count == 1 && data.active?.start == at(361), "A gap longer than two minutes must stay separate")
        data.pause(at: at(400))

        let other = Project(name: "Other", color: "green")
        try data.saveProject(other)
        data.select(other.id, at: at(401)); data.start(at: at(401)); data.pause(at: at(402))
        data.select(data.projects[0].id, at: at(403)); data.start(at: at(403)); data.pause(at: at(420))
        try check(data.entries.count == 4, "A different project between two nearby blocks must prevent a merge")

        let projectID = data.projects[0].id
        data.entries = [
            TimeEntry(projectID: projectID, start: at(300), end: at(360)),
            TimeEntry(projectID: projectID, start: at(0), end: at(60)),
            TimeEntry(projectID: projectID, start: at(180), end: at(240))
        ]
        data.mergeNearbyEntries(at: at(500))
        try check(data.entries.count == 1 && data.entries[0].duration == 360, "Existing unsorted history must merge transitively")
        let merged = data
        data.mergeNearbyEntries(at: at(500))
        try check(data == merged, "Normalizing history twice must not change IDs or durations")
        try data.validate()
    }

    static func idle() throws {
        let at = { (seconds: Double) in start.addingTimeInterval(seconds) }
        // Same project resumes: including the gap merges everything into one block.
        var data = TrackerData()
        data.start(at: at(0))
        let first = data.active!.id
        data.pause(at: at(600))
        data.start(at: at(2400))
        try data.includeIdleTime(after: first, until: at(2400), now: at(2401))
        try data.includeIdleTime(after: first, until: at(2400), now: at(2401))
        data.pause(at: at(3000))
        try check(data.entries.map(\.duration) == [3000], "Included idle time must merge into one block")

        // Something else already resumed: the earlier block extends up to it instead.
        let other = Project(name: "Other", color: "green")
        try data.saveProject(other)
        data.start(at: at(4000))
        let second = data.active!.id
        data.pause(at: at(4600))
        data.select(other.id, at: at(6000))
        data.start(at: at(6000))
        try data.includeIdleTime(after: second, until: at(6000), now: at(6001))
        try check(data.entries.last?.end == at(6000) && data.active?.start == at(6000), "Gap must end where tracking resumed")

        // A block added inside the gap must not be overlapped.
        var gap = TrackerData()
        gap.start(at: at(0))
        let id = gap.active!.id
        gap.pause(at: at(600))
        try gap.saveEntry(TimeEntry(projectID: gap.selectedProjectID, start: at(1000), end: at(1200)), now: at(2000))
        try expectFailure { try gap.includeIdleTime(after: id, until: at(2000), now: at(2000)) }
    }

    static func persistence() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = DataFile(url: folder.appendingPathComponent("data.json"))
        var data = TrackerData()
        data.start(at: start.addingTimeInterval(0.125))
        data.pause(at: start.addingTimeInterval(0.5))
        try file.save(data)
        try check(try file.load() == data, "Persistence must retain subsecond entries")
        data.start(at: start.addingTimeInterval(1))
        try file.save(data)
        try check(FileManager.default.fileExists(atPath: file.url.appendingPathExtension("backup").path), "Missing backup")
        try Data("not valid JSON".utf8).write(to: file.url)
        try expectFailure { _ = try file.load() }
        try check(try String(contentsOf: file.url) == "not valid JSON", "Damaged source must be untouched")
    }
}
