import AVFoundation
import os

enum ChewSoundState: Equatable {
    case asleep
    /// Bluetooth headphones can take three seconds, longer than the clip itself.
    case waking
    case awake
    /// Seconds into the clip.
    case playing(Float)
    case unavailable
}

@MainActor
protocol ChewSound: AnyObject {
    var state: ChewSoundState { get }
    /// Get the speakers ready without making a sound.
    func wake()
    func play(from seconds: Float)
    func stop()
}

/// Starting audio blocks until the speakers answer, so the main thread never touches the player.
final class ChompPlayer: ChewSound {
    private enum Status {
        case asleep, waking, awake, unavailable
        case playing(since: CFTimeInterval)
    }

    private struct Session {
        var id = 0
        var status = Status.asleep
    }

    /// Only `queue` uses the player.
    private final class Deck: @unchecked Sendable {
        var player: AVAudioPlayer?
    }

    private let queue = DispatchQueue(label: "com.aarondfrancis.osdrop.chomp", qos: .userInitiated)
    private let session = OSAllocatedUnfairLock(initialState: Session())
    private let deck = Deck()

    init() {
        queue.async { [deck] in
            guard let url = Bundle.dropmunkResources.url(forResource: "Chomp", withExtension: "wav") else { return }
            deck.player = try? AVAudioPlayer(contentsOf: url)
            // Load the audio system now, then let go of the hardware until a drag.
            deck.player?.prepareToPlay()
            deck.player?.stop()
        }
    }

    var state: ChewSoundState {
        switch session.withLock({ $0.status }) {
        case .asleep: .asleep
        case .waking: .waking
        case .awake: .awake
        case .unavailable: .unavailable
        case .playing(let since): .playing(Float(CACurrentMediaTime() - since))
        }
    }

    func wake() {
        let id = begin(.waking)
        queue.async { [deck, session] in
            guard session.withLock({ $0.id == id }) else { return }
            // Loop silently. The speakers go back to sleep soon after the last sound.
            deck.player?.volume = 0
            deck.player?.numberOfLoops = -1
            deck.player?.currentTime = 0
            let started = deck.player?.play() ?? false
            session.withLock { if $0.id == id { $0.status = started ? .awake : .unavailable } }
        }
    }

    func play(from seconds: Float) {
        let since = CACurrentMediaTime() - Double(seconds)
        let id = begin(.playing(since: since))
        queue.async { [deck, session] in
            guard session.withLock({ $0.id == id }), let player = deck.player else { return }
            player.numberOfLoops = 0
            player.currentTime = min(player.duration, CACurrentMediaTime() - since)
            player.volume = 0.58
            let audible = CACurrentMediaTime() - player.currentTime
            session.withLock { if $0.id == id { $0.status = .playing(since: audible) } }
        }
    }

    func stop() {
        _ = begin(.asleep)
        queue.async { [deck] in deck.player?.stop() }
    }

    private func begin(_ status: Status) -> Int {
        session.withLock {
            $0.id += 1
            $0.status = status
            return $0.id
        }
    }
}
