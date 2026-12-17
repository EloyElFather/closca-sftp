// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch

/// Which requests go first when several wait to be written.
public enum RequestPriority: Int, Comparable, Sendable {
    /// What the panes ask: browsing and the operations of a pane.
    case interactive
    /// What a transfer asks that carries no file data: opening, closing, renaming, listing.
    case control
    /// What the editing lane asks, data or not: it goes before the data of transfers, with room of its own.
    case editing
    /// File data: READ and WRITE, which also wait for the in-flight budget.
    case data

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Keeps the requests of one session: which go next, which are in flight, and whose each reply is.
///
/// It does no input or output and takes the time from whoever calls it, so it is tested without threads.
struct RequestScheduler<Token> {
    private struct Queued {
        let id: UInt32
        let request: Request
        let token: Token
    }

    private struct InFlight {
        let request: Request
        let token: Token
        let priority: RequestPriority
        let sent: DispatchTime
        let deliveredAtSend: Int
        var isAbandoned = false
    }

    // One queue per priority; `heads` says where each one starts, so taking from the front costs nothing.
    private var queues: [[Queued?]] = [[], [], [], []]
    private var heads = [0, 0, 0, 0]
    private var queuedIDs: Set<UInt32> = []
    private var inFlight: [UInt32: InFlight] = [:]

    // Not private so that a test can start near the largest id and check that it wraps.
    var nextID: UInt32

    /// The data bytes asked for or sent that have no reply yet, but for those of the editing lane.
    private(set) var dataInFlight = 0

    /// The data bytes of the editing lane asked for or sent that have no reply yet.
    private(set) var editingInFlight = 0

    /// The data bytes of the editing lane that may always be in flight, however full the budget is.
    static var editingReserve: Int {
        InFlightBudget.minimum
    }

    /// How many data bytes may be in flight; it learns from each reply.
    private(set) var budget = InFlightBudget()

    init(firstID: UInt32 = 1) {
        nextID = firstID
    }

    /// Queues a request and returns the id it was given; no id still in use is given twice.
    mutating func enqueue(_ make: (UInt32) -> Request, priority: RequestPriority, token: Token) -> UInt32 {
        var id = nextID
        while inFlight[id] != nil || queuedIDs.contains(id) {
            id &+= 1
        }
        nextID = id &+ 1
        queues[priority.rawValue].append(Queued(id: id, request: make(id), token: token))
        queuedIDs.insert(id)
        return id
    }

    /// Returns the next packet to write, without its length, or `nil` if nothing may be written now.
    ///
    /// Data waits while the budget is full, but one data request always goes when none is in flight. What the
    /// editing lane has in flight counts in that budget too, and the lane has a reserve of its own besides: its
    /// data waits only once both are full, and then data of transfers that fits the budget may go first.
    mutating func nextPacket(now: DispatchTime) -> [UInt8]? {
        for priority in [RequestPriority.interactive, .control, .editing, .data] {
            let index = priority.rawValue
            compact(index)
            guard heads[index] < queues[index].count, let next = queues[index][heads[index]] else {
                continue
            }
            let cost = next.request.dataCost
            let total = dataInFlight + editingInFlight
            if priority == .editing, cost > 0, editingInFlight > 0, editingInFlight + cost > Self.editingReserve,
               total + cost > budget.limit(at: now) {
                continue
            }
            if priority == .data, total > 0, total + cost > budget.limit(at: now) {
                return nil
            }
            heads[index] += 1
            compact(index)
            queuedIDs.remove(next.id)
            inFlight[next.id] = InFlight(
                request: next.request, token: next.token, priority: priority, sent: now, deliveredAtSend: budget.delivered
            )
            if priority == .editing {
                editingInFlight += cost
            } else {
                dataInFlight += cost
            }
            return next.request.encoded()
        }
        return nil
    }

    /// Matches a reply to its request and returns whose it is, or `nil` if that request was abandoned.
    ///
    /// - Throws: `SFTPError.unknownID` if no request waits for that id, or `SFTPError.unexpectedResponse`
    ///   if the reply has no id or cannot answer its request, abandoned or not.
    mutating func received(_ response: Response, now: DispatchTime) throws -> (token: Token, response: Response)? {
        guard let id = response.id else {
            throw SFTPError.unexpectedResponse
        }
        // A reply that breaks the protocol leaves its request in place, to be failed with the rest.
        guard let request = inFlight[id] else {
            throw SFTPError.unknownID(id)
        }
        guard request.request.allows(response) else {
            throw SFTPError.unexpectedResponse
        }
        let cost = request.request.dataCost
        var delivered = 0
        if case .data(_, let data) = response {
            guard data.count <= cost else {
                throw SFTPError.unexpectedResponse
            }
            delivered = data.count
        } else if case .write = request.request {
            delivered = cost
        }
        inFlight[id] = nil
        if request.priority == .editing {
            editingInFlight -= cost
        } else {
            dataInFlight -= cost
        }
        budget.record(sent: request.sent, answered: now, bytes: delivered, deliveredAtSend: request.deliveredAtSend)
        return request.isAbandoned ? nil : (request.token, response)
    }

    /// Abandons the requests whose token matches: those not sent are dropped, and the replies of the rest will be checked and dropped.
    mutating func abandon(where drops: (Token) -> Bool) {
        for index in queues.indices {
            for position in heads[index]..<queues[index].count {
                if let queued = queues[index][position], drops(queued.token) {
                    queues[index][position] = nil
                    queuedIDs.remove(queued.id)
                }
            }
        }
        for (id, request) in inFlight where drops(request.token) {
            inFlight[id]?.isAbandoned = true
        }
    }

    /// Takes out every request, queued or in flight, and returns the tokens of those not abandoned.
    mutating func drainAll() -> [Token] {
        var tokens: [Token] = []
        for index in queues.indices {
            for position in heads[index]..<queues[index].count {
                if let queued = queues[index][position] {
                    tokens.append(queued.token)
                }
            }
            queues[index] = []
            heads[index] = 0
        }
        for request in inFlight.values where !request.isAbandoned {
            tokens.append(request.token)
        }
        queuedIDs = []
        inFlight = [:]
        dataInFlight = 0
        editingInFlight = 0
        return tokens
    }

    // Drops what has been taken from the front once it is most of the queue, and skips the holes left by abandoning.
    private mutating func compact(_ index: Int) {
        while heads[index] < queues[index].count, queues[index][heads[index]] == nil {
            heads[index] += 1
        }
        if heads[index] == queues[index].count {
            queues[index] = []
            heads[index] = 0
        } else if heads[index] > 1_024, heads[index] * 2 > queues[index].count {
            queues[index].removeFirst(heads[index])
            heads[index] = 0
        }
    }
}
