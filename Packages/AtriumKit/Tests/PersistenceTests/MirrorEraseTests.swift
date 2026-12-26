import Foundation
import GRDB
import Sealing
import Testing

@testable import Persistence

@Suite("Rows that outlive their list")
struct MirrorEraseTests {
    /// Who erases a list, or brings it back.
    enum Device: CaseIterable, Sendable {
        case thisOne
        case another
    }

    let fixture: MirrorFixture
    let groceries = UUID()
    let errands = UUID()
    let milk = UUID()
    let recipe = UUID()

    init() throws {
        fixture = try MirrorFixture()
    }

    @Test(
        "A note that refers to a list stays, with no list, and its sealed copy isn't touched",
        arguments: Device.allCases)
    func noteStays(erasedOn device: Device) throws {
        try addList(groceries)
        try addNote(recipe, about: groceries)
        var expected = try #require(try fixture.values("notes", recipe))
        let sealed = try fixture.values("sealedNotes", recipe)
        try fixture.logWrites(to: "sealedNotes")

        try erase(groceries, on: device)

        #expect(try fixture.count("lists") == 0)
        #expect(try fixture.count("sealedLists") == 0)
        expected["listID"] = .null
        #expect(try fixture.values("notes", recipe) == expected)
        #expect(sealed?["listID"] == .text(groceries.lowercased))
        #expect(try fixture.values("sealedNotes", recipe) == sealed)
        #expect(try fixture.writes(to: "sealedNotes").isEmpty)
        #expect(try fixture.waitingRows().isEmpty)
        #expect(try fixture.erasedRows() == ["sealedLists \(groceries.lowercased)"])
    }

    @Test("A task that arrives after its list was erased opens with no list", arguments: [true, false])
    func taskArrivesLater(hadList: Bool) throws {
        if hadList { try addList(groceries) }
        try erase(groceries, on: .another)
        try fixture.logWrites(to: "sealedTasks")

        try syncTask(milk, in: groceries)

        #expect(try fixture.values("tasks", milk)?["listID"] == .null)
        #expect(try fixture.values("tasks", milk)?["title"] == .text("Milk"))
        #expect(try fixture.values("sealedTasks", milk)?["listID"] == .text(groceries.lowercased))
        #expect(try fixture.writes(to: "sealedTasks") == ["INSERT while syncing"])
        #expect(try fixture.waitingRows().isEmpty)
    }

    @Test(
        "A task that waits for its list opens with no list once the list is erased",
        arguments: [true, false]
    )
    func taskWaits(listArrived: Bool) throws {
        if listArrived { try fixture.fromSync("sealedLists", groceries, asIs: ["title": "not sealed"]) }
        try syncTask(milk, in: groceries)
        #expect(try fixture.openWaitingRows() == 0)
        #expect(try fixture.count("tasks") == 0)
        try fixture.logWrites(to: "sealedTasks")

        try erase(groceries, on: .another)

        #expect(try fixture.openWaitingRows() == 1)
        #expect(try fixture.values("tasks", milk)?["listID"] == .null)
        #expect(try fixture.values("tasks", milk)?["title"] == .text("Milk"))
        #expect(try fixture.values("sealedTasks", milk)?["listID"] == .text(groceries.lowercased))
        #expect(try fixture.writes(to: "sealedTasks").isEmpty)
        #expect(try fixture.waitingRows().isEmpty)
    }

    @Test(
        "When the list comes back, everything that named it names it again",
        arguments: Device.allCases, Device.allCases
    )
    func listComesBack(erasedOn eraser: Device, backOn returner: Device) throws {
        let link = UUID()
        try addList(groceries)
        try addNote(recipe, about: groceries)
        try fixture.edit(
            #"INSERT INTO "links" ("id", "toID") VALUES (?, ?)"#, [link.lowercased, groceries.lowercased]
        )
        try erase(groceries, on: eraser)
        // The owner edits the note while it shows no list.
        try fixture.edit(#"UPDATE "notes" SET "title" = 'Pancakes' WHERE "id" = ?"#, [recipe.lowercased])
        #expect(try fixture.values("sealedNotes", recipe)?["listID"] == .text(groceries.lowercased))

        try bringBack(groceries, on: returner)
        try fixture.logWrites(to: "sealedNotes")

        #expect(try fixture.openWaitingRows() == 2)
        #expect(try fixture.values("notes", recipe)?["listID"] == .text(groceries.lowercased))
        #expect(try fixture.values("notes", recipe)?["title"] == .text("Pancakes"))
        #expect(try fixture.values("links", link)?["toID"] == .text(groceries.lowercased))
        #expect(try fixture.writes(to: "sealedNotes").isEmpty)
        #expect(try fixture.waitingRows().isEmpty)
        #expect(try fixture.erasedRows().isEmpty)
    }

    @Test(
        "A task the owner moved to another list stays there when its old list comes back",
        arguments: [true, false]
    )
    func movedMeanwhile(beforeListIsBack: Bool) throws {
        try addList(groceries)
        try addList(errands)
        try addTask(milk, in: groceries)
        try erase(groceries, on: .another)

        let move = #"UPDATE "tasks" SET "listID" = ? WHERE "id" = ?"#
        if beforeListIsBack { try fixture.edit(move, [errands.lowercased, milk.lowercased]) }
        try bringBack(groceries, on: .another)
        if !beforeListIsBack { try fixture.edit(move, [errands.lowercased, milk.lowercased]) }
        try fixture.openWaitingRows()

        #expect(try fixture.values("tasks", milk)?["listID"] == .text(errands.lowercased))
        #expect(try fixture.values("sealedTasks", milk)?["listID"] == .text(errands.lowercased))
        #expect(try fixture.waitingRows().isEmpty)
    }

    @Test("A task whose newest copy waits for the key still waits when its list is erased", arguments: Device.allCases)
    func waitsForAnotherReason(erasedOn device: Device) throws {
        try addList(groceries)
        try addTask(milk, in: groceries)
        try fixture.moveToTrash(SyncedItem("lists", groceries))
        fixture.keys.update(nil)
        try fixture.fromSync("sealedTasks", milk, sealing: ["title": .text("Oat milk"), "isDone": .integer(1)])

        try erase(groceries, on: device)

        #expect(try fixture.values("tasks", milk)?["listID"] == .null)
        #expect(try fixture.values("tasks", milk)?["title"] == .text("Milk"))
        #expect(try fixture.waitingRows() == ["sealedTasks \(milk.lowercased)"])

        fixture.keys.update(fixture.keyring)

        #expect(try fixture.openWaitingRows() == 1)
        #expect(
            try fixture.values("tasks", milk) == [
                "id": .text(milk.lowercased), "listID": .null, "title": .text("Oat milk"), "isDone": .integer(1),
                "deletedAt": .null,
            ]
        )
        #expect(try fixture.waitingRows().isEmpty)
    }

    @Test("A link between two lists loses only the one that's erased, until it comes back", arguments: Device.allCases)
    func twoParents(erasedOn device: Device) throws {
        let link = UUID()
        let loop = UUID()
        let addLink = #"INSERT INTO "links" ("id", "fromID", "toID") VALUES (?, ?, ?)"#
        try addList(groceries)
        try addList(errands)
        try fixture.edit(addLink, [link.lowercased, groceries.lowercased, errands.lowercased])
        try fixture.edit(addLink, [loop.lowercased, groceries.lowercased, groceries.lowercased])
        try fixture.logWrites(to: "sealedLinks")

        try erase(groceries, on: device)

        #expect(try fixture.values("links", link)?["fromID"] == .null)
        #expect(try fixture.values("links", link)?["toID"] == .text(errands.lowercased))
        #expect(try fixture.values("links", loop)?["fromID"] == .null)
        #expect(try fixture.values("links", loop)?["toID"] == .null)

        try bringBack(groceries, on: device)

        #expect(try fixture.openWaitingRows() == 2)
        #expect(try fixture.opened("sealedLinks", link) == fixture.values("links", link))
        #expect(try fixture.opened("sealedLinks", loop) == fixture.values("links", loop))
        #expect(try fixture.values("links", loop)?["toID"] == .text(groceries.lowercased))
        #expect(try fixture.writes(to: "sealedLinks").isEmpty)
    }

    @Test("A link waits while either of its lists hasn't arrived, even if the other was erased")
    func oneParentErasedOneMissing() throws {
        let link = UUID()
        try erase(groceries, on: .another)
        try fixture.fromSync(
            "sealedLinks", link, sealing: ["label": .text("Next")],
            asIs: ["fromID": groceries.lowercased, "toID": errands.lowercased]
        )
        #expect(try fixture.waitingRows() == ["sealedLinks \(link.lowercased)"])

        try fixture.fromSync("sealedLists", errands, sealing: ["title": .text("Errands")])

        #expect(try fixture.openWaitingRows() == 1)
        #expect(try fixture.values("links", link)?["fromID"] == .null)
        #expect(try fixture.values("links", link)?["toID"] == .text(errands.lowercased))
    }

    // MARK: - Helpers

    /// Adds a list as the owner does.
    private func addList(_ id: UUID) throws {
        try fixture.edit(#"INSERT INTO "lists" ("id", "title") VALUES (?, 'List')"#, [id.lowercased])
    }

    /// Adds a task titled "Milk" to `list`, as the owner does.
    private func addTask(_ id: UUID, in list: UUID) throws {
        try fixture.edit(
            #"INSERT INTO "tasks" ("id", "listID", "title") VALUES (?, ?, 'Milk')"#, [id.lowercased, list.lowercased]
        )
    }

    /// Adds a note that refers to `list`, as the owner does.
    private func addNote(_ id: UUID, about list: UUID) throws {
        try fixture.edit(
            #"INSERT INTO "notes" ("id", "listID", "title") VALUES (?, ?, 'Recipe')"#, [id.lowercased, list.lowercased]
        )
    }

    /// Brings a task titled "Milk" in `list` from another device.
    private func syncTask(_ id: UUID, in list: UUID) throws {
        try fixture.fromSync("sealedTasks", id, sealing: ["title": .text("Milk")], asIs: ["listID": list.lowercased])
    }

    private func erase(_ list: UUID, on device: Device) throws {
        switch device {
        case .thisOne:
            try fixture.moveToTrash(SyncedItem("lists", list))
            try fixture.erase(SyncedItem("lists", list))
        case .another: try fixture.eraseFromSync("sealedLists", list)
        }
    }

    private func bringBack(_ list: UUID, on device: Device) throws {
        switch device {
        case .thisOne: try addList(list)
        case .another: try fixture.fromSync("sealedLists", list, sealing: ["title": .text("List")])
        }
    }
}
