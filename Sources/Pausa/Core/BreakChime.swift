import AppKit
import PausaCore

/// 提示音 (spec §5): the four bundled sounds (Contents/Resources/sounds/, App/build-app.sh; file = Chime.name + ".caf"), loaded
/// once. Volume is fixed at 1.0: loudness is in the files, the system volume and mute do the rest.
/// When to play is PausaCore's Chime.pick; a missing file just stays silent.
final class BreakChime {
    private var sounds: [Chime: NSSound] = [:]
    private var missing: Set<Chime> = []

    init() {}

    static func url(_ name: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: "caf", subdirectory: "sounds")
    }

    private func loadSound(for chime: Chime) -> NSSound? {
        if let existing = sounds[chime] { return existing }
        if missing.contains(chime) { return nil }
        guard let url = Self.url(chime.name),
              let sound = NSSound(contentsOf: url, byReference: true) else {
            missing.insert(chime)
            return nil
        }
        sound.volume = 1
        sounds[chime] = sound
        return sound
    }

    /// Plays the chime `command` calls for under the current setting and these reasons (read now).
    func play(for command: Command, sound: BreakSound = Settings.shared.breakSound, reasons: Set<PausaCore.PauseReason>) {
        guard let c = Chime.pick(command, sound: sound, reasons: reasons),
              let player = loadSound(for: c) else { return }
        player.stop()
        player.play()
    }
}
