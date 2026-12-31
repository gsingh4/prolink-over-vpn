import BridgeCore
import BridgeKit
import Foundation
import Network

/// All control state and callbacks stay on the main queue. The decks computer
/// is still the caller for the version 3 UDP connection in either direction.
final class ConnectionRequests {
    private static let decks = Data("PLB-START-1\n".utf8)
    private static let library = Data("PLB-SHARE-1\n".utf8)
    private var listener: NWListener?
    private var address: String?
    private var pending: NWConnection?
    private var active: NWConnection?
    private var owner: UUID?
    private var attempt: UUID?
    private var outgoing: [String: NWConnection] = [:]
    private var sent: Set<String> = []

    func update(_ model: AppModel) {
        if let active, !model.phase.isActive || owner != model.requestOwner {
            self.active = nil
            owner = nil
            finish(active, "E")
        }
        let session = model.phase.isActive && model.requestOwner == nil ? model.sessionID : nil
        if attempt != session {
            for connection in outgoing.values {
                finish(connection, "D")
            }
            outgoing.removeAll()
            sent.removeAll()
            attempt = session
        }
        if attempt != nil, let status = model.status, !status.waiting, !status.links.isEmpty,
           let settings = model.bridge.settings, let local = model.localIP.flatMap({ IPv4Address($0) }) {
            let targets = settings.role == .decks ? [settings.peerIP, settings.otherIP] : [settings.allowedPeerIP]
            for ip in targets.compactMap({ $0 }) where outgoing[ip] == nil && !sent.contains(ip) {
                if status.links.contains(where: { $0.ip == ip && $0.up }) {
                    sent.insert(ip) // Already connected independently.
                } else {
                    invite(ip, from: local, library: settings.role == .decks, model: model)
                }
            }
        }

        let wanted = model.requestingPC == nil ? nil : model.localIP
        guard wanted != address else { return }
        listener?.cancel()
        listener = nil
        pending?.cancel()
        pending = nil
        address = wanted
        model.requestError = nil
        guard let wanted, let ip = IPv4Address(wanted) else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: 47801)
            let server = try NWListener(using: parameters, on: 47801)
            listener = server
            server.stateUpdateHandler = { [weak self, weak server, weak model] state in
                guard let self, let server, server === self.listener else { return }
                if case .failed(let error) = state {
                    model?.requestError = "Can't accept starts on TCP 47801. \(error.localizedDescription)"
                    server.cancel()
                    self.listener = nil
                }
            }
            server.newConnectionHandler = { [weak self, weak model, weak server] connection in
                guard let self, let model, let server, server === self.listener,
                      case .hostPort(.ipv4(let source), _) = connection.endpoint,
                      let peer = model.requestingPC, IPv4Address(peer.ip)?.rawValue == source.rawValue,
                      self.pending == nil else { return connection.cancel() }
                self.receive(connection, from: peer, model: model)
            }
            server.start(queue: .main)
        } catch {
            model.requestError = "Can't accept starts on TCP 47801. \(error.localizedDescription)"
        }
    }

    private func receive(_ connection: NWConnection, from peer: Peer, model: AppModel) {
        pending = connection
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak connection] in
            guard let self, let connection, connection === self.pending else { return }
            self.pending = nil
            connection.cancel()
        }
        let size = Self.decks.count
        connection.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self, weak model] data, _, done, error in
            guard let self, let data, connection === self.pending, !done, error == nil,
                  data == Self.decks || data == Self.library else { return connection.cancel() }
            let role: Role = data == Self.decks ? .decks : .rekordbox
            // Recheck the stable node ID at the time of use, not just when the menu opened.
            DispatchQueue.global(qos: .userInitiated).async {
                let inventory = Tailscale.current()
                DispatchQueue.main.async { [weak self, weak model] in
                    guard let self, let model, connection === self.pending else { return connection.cancel() }
                    self.pending = nil
                    guard let inventory, inventory.isRunning, inventory.localIP == self.address,
                          inventory.peers.contains(where: { $0.online && $0.ip == peer.ip && $0.nodeID == peer.nodeID }),
                          model.requestingPC?.nodeID == peer.nodeID, model.requestingPC?.ip == peer.ip
                    else { return connection.cancel() }
                    guard model.role == role else { return self.finish(connection, "R") }
                    guard !model.phase.isActive, self.active == nil else { return self.finish(connection, "B") }
                    let id = UUID()
                    guard model.acceptRequest(from: peer.ip, owner: id) else { return self.finish(connection, "N") }
                    self.owner = id
                    self.active = connection
                    connection.send(content: Data("A".utf8), completion: .contentProcessed { _ in })
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak model] data, _, _, _ in
                        defer { connection.cancel() }
                        guard let self, self.active === connection else { return }
                        self.active = nil
                        self.owner = nil
                        if data == Data("D".utf8) { model?.stopRequest(id) }
                    }
                }
            }
        }
    }

    private func invite(_ ip: String, from local: IPv4Address, library: Bool, model: AppModel) {
        guard let remote = IPv4Address(ip), Tailscale.isAddress(ip) else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(local), port: .any)
        let connection = NWConnection(host: .ipv4(remote), port: 47801, using: parameters)
        outgoing[ip] = connection
        let fallback = "On \(ip), allow starts from this computer or click Connect."
        let end: (String) -> Void = { [weak self, weak model, weak connection] text in
            guard let self, let connection, self.outgoing[ip] === connection else { return }
            self.outgoing[ip] = nil
            self.sent.insert(ip)
            connection.cancel()
            model?.invitationNotice = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak connection, weak model] in
            guard let self, let connection, self.outgoing[ip] === connection, !self.sent.contains(ip) else { return }
            self.outgoing[ip] = nil
            self.sent.insert(ip)
            self.finish(connection, "D")
            model?.invitationNotice = fallback
        }
        connection.start(queue: .main)
        connection.send(content: library ? Self.library : Self.decks, completion: .contentProcessed { error in
            if error != nil { end(fallback) }
        })
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] data, _, _, _ in
            guard let self, let connection, self.outgoing[ip] === connection else { return }
            switch data?.first {
            case 65: // A
                self.sent.insert(ip)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, _ in
                    end(data == Data("E".utf8) ? "The other computer stopped. Check Activity there." : fallback)
                }
            case 66: end("The other computer is already busy.")
            case 78: end("Check remote start permissions on the other computer.")
            case 82: end("The computers have the same role. Change one in General.")
            default: end(fallback)
            }
        }
    }

    private func finish(_ connection: NWConnection, _ reply: String) {
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
