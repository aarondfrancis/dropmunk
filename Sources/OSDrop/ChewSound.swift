import AVFoundation
import os

@MainActor
protocol ChewSound: AnyObject {
    /// Seconds into the clip once it's audible, nil before that.
    var elapsed: Float? { get }
    func play()
    func stop()
}

/// Waking the audio hardware can take a second, so the main thread never touches
/// the player. A clip that starts late joins at the bite already on screen.
final class ChompPlayer: ChewSound {
    private struct Playback {
        var id = 0
        var audibleFrom: CFTimeInterval?
    }

    /// Only `queue` uses the player.
    private final class Deck: @unchecked Sendable {
        var player: AVAudioPlayer?
    }

    private let queue = DispatchQueue(label: "com.aarondfrancis.osdrop.chomp", qos: .userInitiated)
    private let playback = OSAllocatedUnfairLock(initialState: Playback())
    private let deck = Deck()

    init() {
        queue.async { [deck] in
            guard let url = Bundle.dropmunkResources.url(forResource: "Chomp", withExtension: "wav") else { return }
            deck.player = try? AVAudioPlayer(contentsOf: url)
            // Load the audio system now, then let go of the hardware until a drop.
            deck.player?.prepareToPlay()
            deck.player?.stop()
        }
    }

    var elapsed: Float? {
        playback.withLock { $0.audibleFrom }.map { Float(CACurrentMediaTime() - $0) }
    }

    func play() {
        let began = CACurrentMediaTime()
        let id = supersede()
        queue.async { [deck, playback] in
            func current() -> Bool { playback.withLock { $0.id == id } }
            guard current(), let player = deck.player else { return }
            player.volume = 0
            player.currentTime = 0
            guard player.play() else { return }
            let late = CACurrentMediaTime() - began
            guard current(), late < player.duration else {
                player.stop()
                return
            }
            player.currentTime = late
            player.volume = 0.58
            let audibleFrom = CACurrentMediaTime() - player.currentTime
            playback.withLock { if $0.id == id { $0.audibleFrom = audibleFrom } }
        }
    }

    func stop() {
        _ = supersede()
        queue.async { [deck] in deck.player?.stop() }
    }

    private func supersede() -> Int {
        playback.withLock {
            $0.id += 1
            $0.audibleFrom = nil
            return $0.id
        }
    }
}
