import AppKit
import SwiftUI
import XCTest
@testable import Pausa
@testable import PausaCore

@MainActor
final class BreakViewsLayoutTests: XCTestCase {
    private func mountAndLayout<V: View>(_ view: V, size: NSSize) {
        _ = NSApplication.shared
        let rect = NSRect(origin: .zero, size: size)
        let w = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        host.frame = rect
        w.contentView = host
        w.contentView?.layoutSubtreeIfNeeded()
        w.displayIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        w.contentView = nil
        w.close()
    }

    /// Regression test for v0.7.7/v0.7.8 crash: ShortBreakCapsule previously mounted a nested
    /// NSHostingView inside NSViewRepresentable.sizeThatFits and called layoutSubtreeIfNeeded(),
    /// triggering re-entrant AttributeGraph precondition failure (SIGABRT) on every short break.
    func testLiveShortAndLongBreakViewsLayoutWithoutCrashing() {
        Pausa.Settings.dryRun = true
        defer { Pausa.Settings.dryRun = false }

        let hold = HoldToSkip()
        let shortCountdown = Countdown(total: 20, publishesSeconds: false) {}
        shortCountdown.startForTest()

        // Must exercise the live path (flatBackground: false, fixedRemaining: nil).
        mountAndLayout(
            ShortBreakCapsule(countdown: shortCountdown, hold: hold, prompt: "Look away", referenceHeight: 900),
            size: NSSize(width: 1440, height: 324)
        )
        mountAndLayout(
            ShortBreakControls(countdown: shortCountdown, hold: hold),
            size: NSSize(width: 240, height: 60)
        )

        let longCountdown = Countdown(total: 300, publishesSeconds: true) {}
        longCountdown.startForTest()
        mountAndLayout(
            LongBreakView(countdown: longCountdown, showControls: true, onSnooze: { _ in },
                          theme: .forest, animate: true, hold: hold, quote: "Rest your eyes"),
            size: NSSize(width: 1440, height: 900)
        )
        mountAndLayout(
            LongBreakView(countdown: longCountdown, showControls: true, onSnooze: { _ in },
                          theme: .softDesktop, animate: true, hold: nil, quote: "Rest your eyes", locked: true),
            size: NSSize(width: 1440, height: 900)
        )
    }
}
