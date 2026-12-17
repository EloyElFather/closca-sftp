// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Testing
@testable import Core

private func at(_ seconds: Double) -> DispatchTime {
    DispatchTime(uptimeNanoseconds: 1_000_000_000 + UInt64((seconds * 1e9).rounded()))
}

// Replies every 10 ms of a link that is always full: each one carries what the link
// delivered in those 10 ms, and was sent one round trip before it came back.
private func runSteadyLink(_ budget: inout InFlightBudget, roundTrip: Double, bytesPerSecond: Double, from start: Double, to end: Double) {
    let chunk = Int(bytesPerSecond / 100)
    let stepsInFlight = Int((roundTrip * 100).rounded())
    let steps = Int(((end - start) * 100).rounded())
    for step in stepsInFlight...steps {
        budget.record(
            sent: at(start + Double(step - stepsInFlight) / 100),
            answered: at(start + Double(step) / 100),
            bytes: chunk,
            deliveredAtSend: max(0, budget.delivered + chunk - chunk * stepsInFlight)
        )
    }
}

@Test("Starts with a quarter of a mebibyte of data in flight")
func startsAtTheMinimum() {
    var budget = InFlightBudget()
    #expect(budget.limit(at: at(0)) == 262_144)
}

@Test("Keeps the minimum on a slow, near link")
func keepsTheMinimumOnASlowLink() {
    var budget = InFlightBudget()
    runSteadyLink(&budget, roundTrip: 0.02, bytesPerSecond: 5_000_000, from: 0, to: 2)
    #expect(budget.limit(at: at(2)) == 262_144)
}

@Test("Allows twice what a far, fast link holds")
func allowsTwiceTheLinkOnAFarLink() {
    var budget = InFlightBudget()
    runSteadyLink(&budget, roundTrip: 0.06, bytesPerSecond: 30_000_000, from: 0, to: 2)
    #expect(budget.limit(at: at(2)) == 3_600_000)
}

@Test("Never allows more than four mebibytes")
func neverPassesTheMaximum() {
    var budget = InFlightBudget()
    runSteadyLink(&budget, roundTrip: 0.1, bytesPerSecond: 100_000_000, from: 0, to: 2)
    #expect(budget.limit(at: at(2)) == 4_194_304)
}

@Test("Forgets a speed measured more than a second ago")
func forgetsAnOldSpeed() {
    var budget = InFlightBudget()
    runSteadyLink(&budget, roundTrip: 0.06, bytesPerSecond: 30_000_000, from: 0, to: 2)
    #expect(budget.limit(at: at(4)) == 262_144)
}

@Test("Takes the shortest round trip of the last ten seconds")
func takesTheShortestRecentRoundTrip() {
    var recent = InFlightBudget()
    recent.record(sent: at(0), answered: at(0.02), bytes: 0, deliveredAtSend: 0)
    runSteadyLink(&recent, roundTrip: 0.06, bytesPerSecond: 30_000_000, from: 7, to: 9)
    #expect(recent.limit(at: at(9)) == 1_200_000)

    var old = InFlightBudget()
    old.record(sent: at(0), answered: at(0.02), bytes: 0, deliveredAtSend: 0)
    runSteadyLink(&old, roundTrip: 0.06, bytesPerSecond: 30_000_000, from: 11, to: 13)
    #expect(old.limit(at: at(13)) == 3_600_000)
}

@Test("Doubles each round trip on a link without a cap until the maximum")
func doublesEachRoundTrip() {
    var budget = InFlightBudget()
    var time = 0.0
    var rounds = 0
    while budget.limit(at: at(time)) < InFlightBudget.maximum && rounds < 10 {
        let bytes = budget.limit(at: at(time))
        budget.record(sent: at(time), answered: at(time + 0.05), bytes: bytes, deliveredAtSend: budget.delivered)
        time += 0.05
        rounds += 1
    }
    #expect(budget.limit(at: at(time)) == 4_194_304)
    #expect(rounds <= 4)
}

@Test("Counts a round trip as at least twelve milliseconds, so a fast, near link whose data waits longer fills")
func countsAShortestRoundTrip() {
    // Wi-Fi: a short answer comes back in 4 ms, while the data of a full link takes 30 ms.
    var budget = InFlightBudget()
    budget.record(sent: at(0), answered: at(0.004), bytes: 0, deliveredAtSend: 0)
    runSteadyLink(&budget, roundTrip: 0.03, bytesPerSecond: 90_000_000, from: 1, to: 3)
    #expect(budget.limit(at: at(3)) == 2_160_000)

    // Near and slow, it still keeps the minimum.
    var slow = InFlightBudget()
    slow.record(sent: at(0), answered: at(0.004), bytes: 0, deliveredAtSend: 0)
    runSteadyLink(&slow, roundTrip: 0.03, bytesPerSecond: 5_000_000, from: 1, to: 3)
    #expect(slow.limit(at: at(3)) == 262_144)
}
