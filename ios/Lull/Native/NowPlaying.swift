import MediaPlayer

/// Tracks whether Lull is playing.
///
/// Normally Lull does NOT register as a "Now Playing" app: that's what put the plain sound bubble in the
/// Dynamic Island, and the lava Live Activity (LiveSession) does that job instead.
/// With Lock Screen lava on (Premium, iOS 26+), Lull does register while it plays, so iOS can show the
/// user's own lava full screen on the Lock Screen as animated artwork. The Live Activity steps aside then,
/// so the two don't stack up.
@MainActor
final class NowPlaying {
    static let shared = NowPlaying()
    var onToggle: ((Bool) -> Void)?
    var session: String? { didSet { if session != oldValue { publish() } } }
    var playing = false { didSet { if playing != oldValue { route() } } }
    var scapeName = "Drone" { didSet { if scapeName != oldValue { publish() } } }

    private var lockArtMode: Bool {
        #if DEBUG
        let premium = true
        #else
        let premium = Store.shared.premium
        #endif
        return premium && LockArt.shared.enabled && LockArt.shared.hasLoop
    }

    func setUpRemoteCommands() {
        // clear anything an earlier version registered, so iOS forgets Lull as a media player
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        let rc = MPRemoteCommandCenter.shared()
        for c in [rc.playCommand, rc.pauseCommand, rc.togglePlayPauseCommand] { c.removeTarget(nil); c.isEnabled = false }
        rc.playCommand.addTarget { _ in LullAudio.shared.setPlaying(true); return .success }
        rc.pauseCommand.addTarget { _ in LullAudio.shared.setPlaying(false); return .success }
        rc.togglePlayPauseCommand.addTarget { [weak self] _ in LullAudio.shared.setPlaying(!(self?.playing ?? false)); return .success }
        route()
    }

    /// called when Lock Screen lava is switched or a new loop is ready
    func lockArtChanged() { route() }

    private func route() {
        LiveSession.shared.playing = playing && !lockArtMode
        let rc = MPRemoteCommandCenter.shared()
        let media = lockArtMode && playing
        for c in [rc.playCommand, rc.pauseCommand, rc.togglePlayPauseCommand] { c.isEnabled = lockArtMode }
        if media { publish() }
        else if lockArtMode { publish(paused: true) }
        else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
    }

    private func publish(paused: Bool = false) {
        guard lockArtMode else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: session ?? scapeName,
            MPMediaItemPropertyArtist: "Lull",
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: (paused || !playing) ? 0.0 : 1.0,
        ]
        if let still = LockArt.shared.staticArtwork() { info[MPMediaItemPropertyArtwork] = still }
        if #available(iOS 26.0, *), let anim = LockArt.shared.artwork() {
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = anim
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = (paused || !playing) ? .paused : .playing
    }
}
