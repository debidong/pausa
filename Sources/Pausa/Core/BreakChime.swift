import AppKit
import PausaCore

/// 提示音 (spec §5): the four bundled sounds (Contents/Resources/sounds/, App/build-app.sh; file = Chime.name + ".caf").
/// Loads on demand and releases the `NSSound` player as soon as playback finishes so CoreAudio /
/// AudioDSP buffers are not retained in memory during the 20–60 minutes between breaks.
final class BreakChime: NSObject, NSSoundDelegate {
    private var activeSound: NSSound?
    private var releaseWorkItem: DispatchWorkItem?
    private var urlCache: [Chime: URL?] = [:]

    override init() { super.init() }

    static func url(_ name: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: "caf", subdirectory: "sounds")
    }

    private func resolvedURL(for chime: Chime) -> URL? {
        if let hit = urlCache[chime] { return hit }
        let u = Self.url(chime.name)
        urlCache[chime] = u
        return u
    }

    /// Plays the chime `command` calls for under the current setting and these reasons (read now).
    func play(for command: Command, sound: BreakSound = Settings.shared.breakSound, reasons: Set<PausaCore.PauseReason>) {
        guard let c = Chime.pick(command, sound: sound, reasons: reasons),
              let url = resolvedURL(for: c),
              let player = NSSound(contentsOf: url, byReference: true) else { return }
        releaseWorkItem?.cancel()
        activeSound?.delegate = nil
        activeSound?.stop()
        player.volume = 1
        player.delegate = self
        activeSound = player
        player.play()
        // Fallback cleanup in case playback is interrupted externally without firing the delegate.
        let item = DispatchWorkItem { [weak self, weak player] in
            guard let self, self.activeSound === player else { return }
            self.releaseActiveSound()
        }
        releaseWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(5.0, player.duration + 1.0), execute: item)
    }

    func sound(_ sound: NSSound, didFinishPlaying flag: Bool) {
        if activeSound === sound {
            releaseActiveSound()
        }
    }

    private func releaseActiveSound() {
        releaseWorkItem?.cancel()
        releaseWorkItem = nil
        activeSound?.delegate = nil
        activeSound = nil
    }
}
