import Foundation
@testable import zWhisper

/// Waits for the condition itself, not for a guessed time: CI runners stall
/// the main actor for a second or more. Returns at once when it holds; after
/// the timeout the caller's own #expect reports what was wrong.
///
/// A fixed sleep belongs only before asserting that something did NOT happen.
@MainActor
@discardableResult
func waitUntil(timeout: Duration = .seconds(20), _ condition: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while await !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

extension AppState {
    func waitForRecording() async {
        await waitUntil { if case .recording = phase { true } else { false } }
    }

    /// The pipeline has ended: pasted, waiting for review, or back to idle.
    func waitForResult() async {
        await waitUntil {
            switch phase {
            case .idle, .reviewing, .pasted: true
            case .recording, .transcribing, .processing, .pasting: false
            }
        }
    }

    func waitForPasted() async {
        await waitUntil { if case .pasted = phase { true } else { false } }
    }

    /// One whole dictation, start to result.
    func dictateOnce() async {
        startDictation()
        await waitForRecording()
        stopDictation()
        await waitForResult()
    }
}
