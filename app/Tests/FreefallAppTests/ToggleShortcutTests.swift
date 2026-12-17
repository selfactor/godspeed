import Foundation
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

/// The on/off toggle shortcut's action: off parks Freefall (session closed,
/// own brain stopped, buddy hidden, no reconnect), on brings it back. The
/// hotkey registration itself (AppDelegate) is exercised live by the app;
/// here the state transitions use the same fakes as the other AppState tests.
@MainActor
@Test func toggleOffStopsBrainClosesSessionAndHidesBuddy() {
    let state = onboardingState()
    state.session = ClientSession(config: SessionConfig())  // an open session
    state.status = .connected
    var stopped = false
    state.brainIsRunning = { true }
    state.stopOwnBrain = { stopped = true }
    state.overlay.model.visible = true
    state.toggleEnabled()
    #expect(state.session == nil)
    #expect(state.status == .off)
    #expect(stopped)
    #expect(!state.overlay.model.visible)
}

@MainActor
@Test func toggleOffWithOnlyTheBrainRunningStopsIt() {
    let state = onboardingState()
    var stopped = false
    state.brainIsRunning = { true }
    state.stopOwnBrain = { stopped = true }
    state.toggleEnabled()
    #expect(stopped)
    #expect(state.status == .off)
}

@MainActor
@Test func toggleOnWithAutoStartOffStartsOwnBrain() {
    let state = onboardingState()
    state.autoStartBrain = false
    state.brainURL = "ws://127.0.0.1:8765/v1/session"
    var ensured = false
    state.ensureBrain = { _, done in ensured = true; done(.started) }
    state.brainIsRunning = { false }
    state.showBuddy = true
    state.toggleEnabled()
    #expect(ensured)  // auto-start off did not stop a toggle-on from starting our brain
    #expect(state.overlay.model.visible)
    // No real brain exists in tests, so its proof is missing: no session.
    #expect(state.session == nil)
    #expect(state.status == .unreachable(BrainLaunch.ownBrainMissingNote))
}

@MainActor
@Test func toggleOnWithAutoStartOnStillRefusesAForeignListener() {
    let state = onboardingState()
    state.autoStartBrain = true
    state.brainURL = "ws://127.0.0.1:8765/v1/session"
    state.ensureBrain = { _, done in done(.alreadyRunning) }
    state.brainIsRunning = { false }
    state.toggleEnabled()
    let why = BrainLaunch.foreignListenerNote(url: "ws://127.0.0.1:8765/v1/session")
    #expect(state.session == nil)
    #expect(state.status == .unreachable(why))
}
