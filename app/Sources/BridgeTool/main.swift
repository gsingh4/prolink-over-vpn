import BridgeCore
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
var feed: StatusFeed?

func fail(_ error: Error) -> Never {
    feed?.send(.error(error.localizedDescription))
    FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
    exit(1)
}

/// Cleans up on Ctrl-C, on `kill`, and when `feed`'s app closes.
func stopCleanly(_ cleanUp: @escaping () -> Void) -> [DispatchSourceSignal] {
    let stop = {
        cleanUp()
        exit(0)
    }
    feed?.whenAppCloses { DispatchQueue.main.async(execute: stop) }
    return [SIGINT, SIGTERM, SIGHUP].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler(handler: stop)
        source.resume()
        return source
    }
}

do {
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    if options.action == .help {
        print(Options.usage)
        exit(0)
    }
    feed = try options.statusSocket.map(StatusFeed.init)
    Log.output = { time, text in
        print(time, text)
        feed?.send(.log(time: time, text: text))
    }
    guard geteuid() == 0 else { throw BridgeError("Run this with sudo; it needs access to the network adapter.") }
    let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                      reason: "Carrying deck traffic")

    let signals: [DispatchSourceSignal]
    switch options.action {
    case .help:
        exit(0)
    case .rehearse:
        let rehearsal = Rehearsal()
        signals = stopCleanly(rehearsal.cleanUp)
        Thread.detachNewThread {
            do { exit(try rehearsal.run() ? 0 : 1) } catch { fail(error) }
        }
    case .rekordbox, .decks:
        let side: BridgeSide
        if case .decks(let peer, let interface, let dhcp, let record, let readAhead) = options.action {
            side = DecksSide(to: peer, interface: interface, dhcp: dhcp, record: record, readAhead: readAhead)
        } else {
            side = RekordboxSide()
        }
        side.feed = feed
        signals = stopCleanly(side.stop)
        Thread.detachNewThread {
            // Returns only when stopped, and then stopCleanly exits.
            do { try side.run() } catch { fail(error) }
        }
    }
    withExtendedLifetime((awake, signals)) { dispatchMain() }
} catch {
    fail(error)
}
