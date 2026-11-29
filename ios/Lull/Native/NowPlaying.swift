import MediaPlayer

/// Tracks whether Lull is playing. Lull deliberately does NOT register as a "Now Playing" app:
/// that's what put the plain sound bubble in the Dynamic Island. The lava Live Activity (LiveSession)
/// takes its place, with its own play/pause on the Lock Screen and in the island.
@MainActor
final class NowPlaying {
    static let shared = NowPlaying()
    var onToggle: ((Bool) -> Void)?
    var session: String?
    var playing = false { didSet { if playing != oldValue { LiveSession.shared.playing = playing } } }
    var scapeName = "Drone"

    func setUpRemoteCommands() {
        // clear anything an earlier version registered, so iOS forgets Lull as a media player
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        let rc = MPRemoteCommandCenter.shared()
        for c in [rc.playCommand, rc.pauseCommand, rc.togglePlayPauseCommand] { c.removeTarget(nil); c.isEnabled = false }
    }
}
