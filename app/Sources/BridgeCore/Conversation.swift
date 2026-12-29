import Foundation

/// What the decks and rekordbox say to each other.
///
/// Every frame between them goes in through `fromDeck` or `fromRekordbox`, and
/// comes out of `toRekordbox` or `toDeck`. On the way, this learns what each
/// player has loaded and why a track isn't loading. With read-ahead, it also
/// asks rekordbox for more than the decks do, and answers some of what they ask.
///
/// Both sides of the bridge have one. Not thread-safe; use it on a side's
/// `state` queue.
final class Conversation {
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var toDeck: (Bytes) -> Void = { _ in }
    var toRekordbox: (Bytes) -> Void = { _ in }
    /// Whether the rekordbox with this address can answer now.
    var isReachable: (IPv4) -> Bool = { _ in true }
    /// How many rekordbox computers there are, whether or not we've seen them yet.
    var computers: () -> Int = { 1 }
    /// What to call the computer with this network card. It has to stay the same
    /// for as long as saved tracks are kept.
    var computer: (MAC) -> String = { "\($0)" }

    let readAhead: ReadAhead?
    private var loads = LoadWatch()
    private var watch = PlayerWatch()

    /// PROTOTYPE: comes after everything else on the way to a deck, and before rekordbox.
    var database: PrototypeDatabaseAhead? {
        didSet {
            database?.toDeck = { [weak self] in self?.toDeck($0) }
            database?.toRekordbox = { [weak self] in self?.toRekordbox($0) }
        }
    }
    private func sendToDeck(_ frame: Bytes) { if let database { database.fromRekordbox(frame, now: clock()) } else { toDeck(frame) } }
    private func sendToRekordbox(_ frame: Bytes) { if let database { database.fromDeck(frame, now: clock()) } else { toRekordbox(frame) } }

    init(readAhead: ReadAhead? = nil) {
        self.readAhead = readAhead
        readAhead?.toDeck = { [weak self] frame in
            guard let self else { return }
            loads.fromRekordbox(frame, now: clock()) // It may be our own answer, which nothing else has seen.
            sendToDeck(frame)
        }
        readAhead?.toRekordbox = { [weak self] in self?.sendToRekordbox($0) }
        readAhead?.isReachable = { [weak self] in self?.isReachable($0) ?? false }
        readAhead?.computers = { [weak self] in self?.computers() ?? 1 }
        readAhead?.computer = { [weak self] in self?.computer($0) ?? "\($0)" }
    }

    func fromDeck(_ frame: Bytes) {
        let now = clock()
        loads.fromDeck(frame, now: now)
        watch.fromDeck(frame, now: now)
        if let readAhead { readAhead.fromDeck(frame, now: now) } else { sendToRekordbox(frame) }
    }

    func fromRekordbox(_ frame: Bytes) {
        let now = clock()
        loads.fromRekordbox(frame, now: now)
        watch.fromRekordbox(frame)
        if let readAhead { readAhead.fromRekordbox(frame, now: now) } else { sendToDeck(frame) }
    }

    /// Counts a deck's message that was repeated for it as heard, without passing it on.
    func repeated(fromDeck frame: Bytes) { watch.fromDeck(frame, now: clock()) }

    /// Fetches what will be needed next. Call it often, but not while no computer
    /// can answer, when requests would run out of retries.
    func tick() {
        database?.tick(now: clock())
        guard let readAhead else { return }
        let now = clock()
        readAhead.keep(watch.current(now: now).compactMap { watch.track(on: $0.number) })
        readAhead.tick(now: now)
    }

    /// Call it while a link is down, so that what got lost with it doesn't count as a failed load.
    func linkDropped() { loads.linkDropped { [self] in !isReachable($0) } }

    /// Players that have a track, in order, and how much of it is here.
    var players: [BridgeStatus.Player] {
        watch.current(now: clock()).map { player in
            var player = player
            player.fetched = watch.track(on: player.number).flatMap { readAhead?.progress(of: $0) }
            return player
        }
    }

    /// Why a track isn't loading, if one isn't.
    ///
    /// - Parameter roundTrip: To the computer that is furthest away, so that distance never counts as a problem.
    func failure(roundTrip: TimeInterval) -> LoadWatch.Failure? {
        loads.roundTrip = roundTrip
        return loads.failure(now: clock())
    }
}
