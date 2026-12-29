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
    var options = try Options(Array(CommandLine.arguments.dropFirst()))
    if case .serve(let user, let app) = options.action {
        guard let program = Bundle.main.executableURL else { throw BridgeError("Can't find this program.") }
        let server = try HelperServer(NSXPCListener(machServiceName: Helper.label), user: user, app: app, program: program)
        withExtendedLifetime(server) { dispatchMain() }
    }
    if options.action == .answer { // Started by the helper, for one connection.
        let request = try Helper.accept()
        feed = StatusFeed(connection: request.connection)
        options = try Options(request: request.arguments)
    }
    if options.action == .help {
        print(Options.usage)
        exit(0)
    }
    if let path = options.statusSocket { feed = try StatusFeed(path: path) }
    Log.output = { time, text in
        print(time, text)
        feed?.send(.log(time: time, text: text))
    }
    guard geteuid() == 0 else { throw BridgeError("Run this with sudo; it needs access to the network adapter.") }
    switch options.action {
    case .installHelper(let user, let app):
        guard let program = Bundle.main.executableURL else { throw BridgeError("Can't find this program.") }
        try Helper().install(from: program, user: user, app: app)
        exit(0)
    case .removeHelper:
        try Helper().remove()
        exit(0)
    default: break
    }
    // Tracks on disk stay open, and launchd only allows 256 files.
    var files = rlimit()
    if getrlimit(RLIMIT_NOFILE, &files) == 0 {
        files.rlim_cur = max(files.rlim_cur, min(files.rlim_max, rlim_t(OPEN_MAX)))
        setrlimit(RLIMIT_NOFILE, &files)
    }
    let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                      reason: "Carrying deck traffic")

    let signals: [DispatchSourceSignal]
    switch options.action {
    case .help, .serve, .answer, .installHelper, .removeHelper:
        exit(0)
    case .rehearse:
        let rehearsal = Rehearsal()
        signals = stopCleanly(rehearsal.cleanUp)
        Thread.detachNewThread {
            do { exit(try rehearsal.run() ? 0 : 1) } catch { fail(error) }
        }
    case .rekordbox, .decks:
        let side: BridgeSide
        if case .decks(let decks) = options.action {
            side = DecksSide(decks, feed: feed)
        } else {
            side = RekordboxSide(feed: feed)
        }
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
