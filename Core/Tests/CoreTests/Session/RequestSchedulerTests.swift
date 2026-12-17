// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Testing
@testable import Core

private let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
private let path: [UInt8] = [0x2F, 0x61]

private func ok(_ id: UInt32) -> Response {
    .status(id: id, code: .ok, message: [], languageTag: [])
}

private func typeAndID(_ packet: [UInt8]) -> (UInt8, UInt32) {
    (packet[0], UInt32(packet[1]) << 24 | UInt32(packet[2]) << 16 | UInt32(packet[3]) << 8 | UInt32(packet[4]))
}

private func drain(_ scheduler: inout RequestScheduler<Int>) -> [[UInt8]] {
    var packets: [[UInt8]] = []
    while let packet = scheduler.nextPacket(now: start) {
        packets.append(packet)
    }
    return packets
}

@Test("Writes what the panes ask before transfer control, and that before data")
func writesByPriority() {
    var scheduler = RequestScheduler<Int>()
    _ = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .data, token: 1)
    _ = scheduler.enqueue({ .close(id: $0, handle: [0x68]) }, priority: .control, token: 2)
    _ = scheduler.enqueue({ .stat(id: $0, path: path) }, priority: .interactive, token: 3)
    let types = drain(&scheduler).map { typeAndID($0).0 }
    #expect(types == [MessageType.stat.rawValue, MessageType.close.rawValue, MessageType.remove.rawValue])
}

@Test("Sends data only within the budget, and always one when none is in flight")
func sendsDataWithinTheBudget() {
    var scheduler = RequestScheduler<Int>()
    for token in 0..<3 {
        _ = scheduler.enqueue({ .read(id: $0, handle: [0x68], offset: 0, length: 300 * 1_024) }, priority: .data, token: token)
    }
    #expect(drain(&scheduler).count == 1)
    #expect(scheduler.dataInFlight == 300 * 1_024)

    var big = RequestScheduler<Int>()
    _ = big.enqueue({ .read(id: $0, handle: [0x68], offset: 0, length: 8 * 1_024 * 1_024) }, priority: .data, token: 0)
    #expect(drain(&big).count == 1)
}

@Test("Hands each reply to its own request, in any order, once")
func matchesRepliesByID() throws {
    var scheduler = RequestScheduler<Int>()
    var ids: [UInt32] = []
    for token in 0..<5 {
        ids.append(scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .interactive, token: token))
    }
    _ = drain(&scheduler)
    var tokens: [Int] = []
    for id in ids.reversed() {
        let delivered = try #require(try scheduler.received(ok(id), now: start))
        tokens.append(delivered.token)
    }
    #expect(tokens == [4, 3, 2, 1, 0])
}

@Test("Refuses a reply for an id that waits for nothing, and the same reply twice")
func refusesUnknownIDs() throws {
    var scheduler = RequestScheduler<Int>()
    let id = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .interactive, token: 0)
    _ = drain(&scheduler)
    #expect(throws: SFTPError.unknownID(99)) { try scheduler.received(ok(99), now: start) }
    _ = try scheduler.received(ok(id), now: start)
    #expect(throws: SFTPError.unknownID(id)) { try scheduler.received(ok(id), now: start) }
}

@Test("Refuses a reply that cannot answer its request")
func refusesTheWrongKindOfReply() {
    var scheduler = RequestScheduler<Int>()
    let id = scheduler.enqueue({ .stat(id: $0, path: path) }, priority: .interactive, token: 0)
    _ = drain(&scheduler)
    #expect(throws: SFTPError.unexpectedResponse) { try scheduler.received(ok(id), now: start) }
    #expect(throws: SFTPError.unexpectedResponse) {
        try scheduler.received(.version(3, extensions: []), now: start)
    }
}

@Test("Refuses more data than a READ asked for")
func refusesTooMuchData() {
    var scheduler = RequestScheduler<Int>()
    let id = scheduler.enqueue({ .read(id: $0, handle: [0x68], offset: 0, length: 4) }, priority: .data, token: 0)
    _ = drain(&scheduler)
    #expect(throws: SFTPError.unexpectedResponse) {
        try scheduler.received(.data(id: id, data: [1, 2, 3, 4, 5]), now: start)
    }
}

@Test("Counts what a READ brought back, short or not, as delivered")
func countsDeliveredData() throws {
    var scheduler = RequestScheduler<Int>()
    let id = scheduler.enqueue({ .read(id: $0, handle: [0x68], offset: 0, length: 4) }, priority: .data, token: 0)
    _ = drain(&scheduler)
    #expect(scheduler.dataInFlight == 4)
    _ = try scheduler.received(.data(id: id, data: [1, 2]), now: start)
    #expect(scheduler.dataInFlight == 0)
    #expect(scheduler.budget.delivered == 2)
}

@Test("Drops the replies of an abandoned request, but still checks them")
func dropsAbandonedReplies() throws {
    var scheduler = RequestScheduler<Int>()
    let kept = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .interactive, token: 1)
    let dropped = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .interactive, token: 2)
    let wrong = scheduler.enqueue({ .stat(id: $0, path: path) }, priority: .interactive, token: 2)
    let unsent = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .data, token: 2)
    #expect(scheduler.nextPacket(now: start) != nil)
    #expect(scheduler.nextPacket(now: start) != nil)
    #expect(scheduler.nextPacket(now: start) != nil)
    scheduler.abandon { $0 == 2 }
    #expect(scheduler.nextPacket(now: start) == nil)
    #expect(try scheduler.received(ok(dropped), now: start) == nil)
    #expect(try scheduler.received(ok(kept), now: start)?.token == 1)
    #expect(throws: SFTPError.unexpectedResponse) { try scheduler.received(ok(wrong), now: start) }
    #expect(throws: SFTPError.unknownID(unsent)) { try scheduler.received(ok(unsent), now: start) }
}

@Test("Skips the ids still in use when the counter wraps")
func skipsIDsInUseWhenWrapping() {
    var scheduler = RequestScheduler<Int>(firstID: 1)
    _ = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .interactive, token: 0)
    _ = drain(&scheduler)
    scheduler.nextID = .max
    var ids: [UInt32] = []
    for token in 1...3 {
        ids.append(scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .interactive, token: token))
    }
    #expect(ids == [.max, 0, 2])
}

@Test("Gives back every token queued or in flight, and keeps nothing")
func drainsEverything() {
    var scheduler = RequestScheduler<Int>()
    _ = scheduler.enqueue({ .read(id: $0, handle: [0x68], offset: 0, length: 1_024) }, priority: .data, token: 1)
    _ = scheduler.nextPacket(now: start)
    _ = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .control, token: 2)
    #expect(Set(scheduler.drainAll()) == [1, 2])
    #expect(scheduler.dataInFlight == 0)
    #expect(scheduler.nextPacket(now: start) == nil)
    #expect(scheduler.drainAll().isEmpty)
}

@Test("Keeps a request whose reply breaks the protocol, so that it is failed with the rest")
func keepsTheRequestOfABrokenReply() {
    var scheduler = RequestScheduler<Int>()
    let stat = scheduler.enqueue({ .stat(id: $0, path: path) }, priority: .interactive, token: 1)
    let read = scheduler.enqueue({ .read(id: $0, handle: [0x68], offset: 0, length: 4) }, priority: .data, token: 2)
    _ = drain(&scheduler)
    #expect(throws: SFTPError.unexpectedResponse) { try scheduler.received(ok(stat), now: start) }
    #expect(throws: SFTPError.unexpectedResponse) {
        try scheduler.received(.data(id: read, data: [1, 2, 3, 4, 5]), now: start)
    }
    #expect(Set(scheduler.drainAll()) == [1, 2])
}

@Test("Writes what was queued behind an abandoned request")
func writesWhatFollowsAnAbandonedRequest() {
    var scheduler = RequestScheduler<Int>()
    _ = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .interactive, token: 1)
    let kept = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .interactive, token: 2)
    scheduler.abandon { $0 == 1 }
    let packets = drain(&scheduler)
    #expect(packets.map { typeAndID($0).1 } == [kept])
}

// MARK: The editing lane

private func readRequest(_ length: Int) -> (UInt32) -> Request {
    { .read(id: $0, handle: [0x68], offset: 0, length: UInt32(length)) }
}

private let kibibyte = 1_024

@Test("Writes what the panes and transfer control ask before the editing lane, and the editing lane before data")
func writesEditingBetweenControlAndData() {
    var scheduler = RequestScheduler<Int>()
    let data = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .data, token: 1)
    let editing = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .editing, token: 2)
    let control = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .control, token: 3)
    let interactive = scheduler.enqueue({ .remove(id: $0, path: path) }, priority: .interactive, token: 4)
    #expect(drain(&scheduler).map { typeAndID($0).1 } == [interactive, control, editing, data])
}

@Test("Writes a small editing request next while data fills the budget without replies")
func writesEditingPastAFullBudget() {
    var scheduler = RequestScheduler<Int>()
    for token in 0..<3 {
        _ = scheduler.enqueue(readRequest(256 * kibibyte), priority: .data, token: token)
    }
    #expect(drain(&scheduler).count == 1)
    let editing = scheduler.enqueue({ .write(id: $0, handle: [0x65], offset: 0, data: [UInt8](repeating: 1, count: 4 * kibibyte)) }, priority: .editing, token: 9)

    let next = scheduler.nextPacket(now: start)

    #expect(next.map { typeAndID($0).1 } == editing)
    #expect(scheduler.nextPacket(now: start) == nil)
    #expect(scheduler.editingInFlight == 4 * kibibyte)
    #expect(scheduler.dataInFlight == 256 * kibibyte)
}

@Test("Keeps the reserve of the editing lane free of what data has in flight")
func keepsTheReserveForEditing() {
    var scheduler = RequestScheduler<Int>()
    _ = scheduler.enqueue(readRequest(256 * kibibyte), priority: .data, token: 0)
    #expect(drain(&scheduler).count == 1)
    _ = scheduler.enqueue(readRequest(256 * kibibyte), priority: .data, token: 1)
    _ = scheduler.enqueue(readRequest(128 * kibibyte), priority: .editing, token: 2)
    _ = scheduler.enqueue(readRequest(128 * kibibyte), priority: .editing, token: 3)
    _ = scheduler.enqueue(readRequest(4 * kibibyte), priority: .editing, token: 4)

    #expect(drain(&scheduler).count == 2)
    #expect(scheduler.editingInFlight == RequestScheduler<Int>.editingReserve)
}

@Test("Holds the editing lane once past its reserve with the budget full, and lets no data pass either")
func holdsEditingPastItsReserve() {
    var scheduler = RequestScheduler<Int>()
    _ = scheduler.enqueue(readRequest(256 * kibibyte), priority: .data, token: 0)
    #expect(drain(&scheduler).count == 1)
    _ = scheduler.enqueue(readRequest(300 * kibibyte), priority: .editing, token: 1)
    #expect(drain(&scheduler).count == 1)
    _ = scheduler.enqueue(readRequest(4 * kibibyte), priority: .editing, token: 2)
    _ = scheduler.enqueue(readRequest(4 * kibibyte), priority: .data, token: 3)

    #expect(scheduler.nextPacket(now: start) == nil)
    #expect(scheduler.editingInFlight == 300 * kibibyte)
}

@Test("Writes what the editing lane asks without data however full its reserve and the budget are")
func writesEditingControlPastBothLimits() {
    var scheduler = RequestScheduler<Int>()
    _ = scheduler.enqueue(readRequest(256 * kibibyte), priority: .data, token: 0)
    #expect(drain(&scheduler).count == 1)
    _ = scheduler.enqueue(readRequest(300 * kibibyte), priority: .editing, token: 1)
    #expect(drain(&scheduler).count == 1)
    let close = scheduler.enqueue({ .close(id: $0, handle: [0x65]) }, priority: .editing, token: 2)

    #expect(drain(&scheduler).map { typeAndID($0).1 } == [close])
}

private let trainedAt = start + .milliseconds(10)

// A scheduler whose budget learned from one reply of 256 KiB, sent with a priority, that took 10 ms: about 600 KiB.
private func trained(_ priority: RequestPriority) throws -> RequestScheduler<Int> {
    var scheduler = RequestScheduler<Int>()
    let first = scheduler.enqueue(readRequest(256 * kibibyte), priority: priority, token: 0)
    _ = scheduler.nextPacket(now: start)
    _ = try scheduler.received(.data(id: first, data: [UInt8](repeating: 1, count: 256 * kibibyte)), now: trainedAt)
    return scheduler
}

@Test("Lets the editing lane alone fill the budget data would fill, as it learns from its own replies")
func letsEditingAloneUseTheWholeBudget() throws {
    var sent: [RequestPriority: Int] = [:]
    for priority in [RequestPriority.data, .editing] {
        var scheduler = try trained(priority)
        for token in 1...20 {
            _ = scheduler.enqueue(readRequest(64 * kibibyte), priority: priority, token: token)
        }
        var count = 0
        while scheduler.nextPacket(now: trainedAt) != nil {
            count += 1
        }
        sent[priority] = count
    }
    #expect((sent[.data] ?? 0) > RequestScheduler<Int>.editingReserve / (64 * kibibyte))
    #expect(sent[.editing] == sent[.data])
}

@Test("Counts what data has in flight once the editing lane is past its reserve")
func countsDataPastTheReserve() throws {
    var scheduler = try trained(.data)
    _ = scheduler.enqueue(readRequest(256 * kibibyte), priority: .data, token: 1)
    _ = scheduler.enqueue(readRequest(256 * kibibyte), priority: .data, token: 2)
    #expect(scheduler.nextPacket(now: trainedAt) != nil)
    #expect(scheduler.nextPacket(now: trainedAt) != nil)
    _ = scheduler.enqueue(readRequest(300 * kibibyte), priority: .editing, token: 3)
    #expect(scheduler.nextPacket(now: trainedAt) != nil)
    _ = scheduler.enqueue(readRequest(64 * kibibyte), priority: .editing, token: 4)

    #expect(scheduler.nextPacket(now: trainedAt) == nil)
    #expect(scheduler.editingInFlight == 300 * kibibyte)
}

@Test("Lets data that fits the budget go while the editing lane waits past its reserve")
func letsDataPassAWaitingEditingLane() {
    var scheduler = RequestScheduler<Int>()
    _ = scheduler.enqueue(readRequest(200 * kibibyte), priority: .editing, token: 0)
    #expect(drain(&scheduler).count == 1)
    _ = scheduler.enqueue(readRequest(100 * kibibyte), priority: .editing, token: 1)
    let data = scheduler.enqueue(readRequest(50 * kibibyte), priority: .data, token: 2)

    #expect(drain(&scheduler).map { typeAndID($0).1 } == [data])
    #expect(scheduler.editingInFlight == 200 * kibibyte)
}

@Test("Counts what the editing lane has in flight in the budget data waits for")
func countsEditingInTheBudgetOfData() {
    var scheduler = RequestScheduler<Int>()
    _ = scheduler.enqueue(readRequest(200 * kibibyte), priority: .editing, token: 0)
    #expect(drain(&scheduler).count == 1)
    _ = scheduler.enqueue(readRequest(100 * kibibyte), priority: .data, token: 1)

    #expect(scheduler.nextPacket(now: start) == nil)
    #expect(scheduler.dataInFlight == 0)
}

@Test("Takes the reply of an editing request off the count of the editing lane, and that of data off its own")
func countsRepliesByLane() throws {
    var scheduler = RequestScheduler<Int>()
    let editing = scheduler.enqueue(readRequest(4), priority: .editing, token: 0)
    let data = scheduler.enqueue(readRequest(8), priority: .data, token: 1)
    #expect(drain(&scheduler).count == 2)
    #expect(scheduler.editingInFlight == 4 && scheduler.dataInFlight == 8)

    _ = try scheduler.received(.data(id: editing, data: [1, 2, 3, 4]), now: start)
    #expect(scheduler.editingInFlight == 0 && scheduler.dataInFlight == 8)
    _ = try scheduler.received(.data(id: data, data: [1, 2]), now: start)
    #expect(scheduler.editingInFlight == 0 && scheduler.dataInFlight == 0)
}

@Test("Abandons and drains the editing lane as the rest, and keeps nothing of either in flight")
func abandonsAndDrainsTheEditingLane() throws {
    var scheduler = RequestScheduler<Int>()
    let abandoned = scheduler.enqueue(readRequest(4), priority: .editing, token: 1)
    _ = scheduler.enqueue(readRequest(8), priority: .data, token: 2)
    #expect(drain(&scheduler).count == 2)
    _ = scheduler.enqueue(readRequest(16), priority: .editing, token: 1)
    scheduler.abandon { $0 == 1 }
    #expect(scheduler.nextPacket(now: start) == nil)

    #expect(try scheduler.received(.data(id: abandoned, data: [1, 2, 3, 4]), now: start) == nil)
    #expect(scheduler.editingInFlight == 0)
    _ = scheduler.enqueue(readRequest(32), priority: .editing, token: 3)
    #expect(drain(&scheduler).count == 1)
    #expect(Set(scheduler.drainAll()) == [2, 3])
    #expect(scheduler.editingInFlight == 0 && scheduler.dataInFlight == 0)
}

@Test("Gives each request its own id, whatever its priority")
func givesUniqueIDsAcrossPriorities() {
    var scheduler = RequestScheduler<Int>()
    let priorities: [RequestPriority] = [.interactive, .control, .editing, .data]
    var ids: [UInt32] = []
    for token in 0..<40 {
        ids.append(scheduler.enqueue({ .remove(id: $0, path: path) }, priority: priorities[token % 4], token: token))
    }
    let written = drain(&scheduler).map { typeAndID($0).1 }
    #expect(Set(ids).count == 40)
    #expect(Set(written) == Set(ids))
}
