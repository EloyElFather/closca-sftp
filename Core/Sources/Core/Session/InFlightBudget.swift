// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch

/// How many data bytes may be in flight at once: twice what the link holds, between a quarter of a mebibyte and four.
///
/// What the link holds is its speed by its shortest round trip, counted as `shortestRoundTrip` at
/// least. Each data reply measures a speed: what was delivered while it was in flight, by how long it
/// was in flight. The fastest of the last second counts, so the limit can double each round trip while
/// the link has room, and nothing more is left waiting in front of what the panes ask for.
struct InFlightBudget {
    /// The fewest bytes allowed, which fills a slow or near link.
    static let minimum = 256 * 1_024

    /// The shortest round trip counted. On Wi-Fi a short answer comes back in a few milliseconds while
    /// the data of a full link waits longer (measured to a Raspberry Pi: 4 ms; a limit made with them
    /// copied a large file 10 to 25 % slower than the sftp of OpenSSH, and with this one as fast). What
    /// waits in front of a pane is then at most about twice this much time of data.
    static let shortestRoundTrip = 0.012

    /// The most bytes allowed; one ssh channel carries no more than about two mebibytes per round trip.
    static let maximum = 4 * 1_024 * 1_024

    private static let speedWindow: UInt64 = 1_000_000_000
    private static let roundTripWindow: UInt64 = 10_000_000_000

    /// The data bytes answered so far.
    private(set) var delivered = 0

    // Kept in the order they were taken; each queue only keeps samples that could still be the best one.
    private var speeds: [(time: UInt64, bytesPerSecond: Double)] = []
    private var roundTrips: [(time: UInt64, seconds: Double)] = []

    /// Records a reply: its round trip and, for data, the bytes it carried and what had been delivered when it was sent.
    mutating func record(sent: DispatchTime, answered: DispatchTime, bytes: Int, deliveredAtSend: Int) {
        let now = answered.uptimeNanoseconds
        let elapsed = now > sent.uptimeNanoseconds ? now - sent.uptimeNanoseconds : 0
        delivered += bytes
        guard elapsed > 0 else {
            return
        }
        let seconds = Double(elapsed) / 1e9
        while let last = roundTrips.last, last.seconds >= seconds {
            roundTrips.removeLast()
        }
        roundTrips.append((now, seconds))
        if bytes > 0 {
            let speed = Double(delivered - deliveredAtSend) / seconds
            while let last = speeds.last, last.bytesPerSecond <= speed {
                speeds.removeLast()
            }
            speeds.append((now, speed))
        }
    }

    /// Returns the bytes that may be in flight now, forgetting what has grown too old to count.
    mutating func limit(at time: DispatchTime) -> Int {
        let now = time.uptimeNanoseconds
        speeds.removeAll { now >= $0.time &+ Self.speedWindow }
        roundTrips.removeAll { now >= $0.time &+ Self.roundTripWindow }
        guard let speed = speeds.first?.bytesPerSecond, let roundTrip = roundTrips.first?.seconds else {
            return Self.minimum
        }
        let wanted = (2 * speed * max(roundTrip, Self.shortestRoundTrip)).rounded()
        guard wanted < Double(Self.maximum) else {
            return Self.maximum
        }
        return max(Self.minimum, Int(wanted))
    }
}
