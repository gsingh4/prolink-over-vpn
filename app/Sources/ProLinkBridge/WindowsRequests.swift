import BridgeCore
import BridgeKit
import Foundation
import Network

/// Control only. The Mac still sends the usual version 3 UDP hello.
/// All state and Network callbacks run on the main queue.
final class WindowsRequests {
    private var listener: NWListener?
    private var address: String?
    private var pending: NWConnection?
    private var active: NWConnection?
    private var owner: UUID?
    private static let request = Data("PLB-START-1\n".utf8)

    func update(_ model: AppModel) {
        if let active, !model.phase.isActive || owner != model.requestOwner {
            self.active = nil
            owner = nil
            // The Mac stopped or failed independently of the Windows session.
            finish(active, "E")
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
                    model?.requestError = "Can't listen for Windows on TCP 47801. \(error.localizedDescription)"
                    server.cancel()
                    self.listener = nil
                }
            }
            server.newConnectionHandler = { [weak self, weak model, weak server] connection in
                guard let self, let model, let server, server === self.listener,
                      case .hostPort(.ipv4(let source), _) = connection.endpoint,
                      let pc = model.requestingPC, IPv4Address(pc.ip)?.rawValue == source.rawValue,
                      self.pending == nil else { return connection.cancel() }
                self.receive(connection, from: pc.ip, model: model)
            }
            server.start(queue: .main)
        } catch {
            model.requestError = "Can't listen for Windows on TCP 47801. \(error.localizedDescription)"
        }
    }

    private func receive(_ connection: NWConnection, from ip: String, model: AppModel) {
        pending = connection
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            guard let self, let connection, connection === self.pending else { return }
            self.pending = nil
            connection.cancel()
        }
        let size = Self.request.count
        connection.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self, weak model] data, _, done, error in
            guard let self, connection === self.pending else { return connection.cancel() }
            self.pending = nil
            guard let model, !done, error == nil, data == Self.request,
                  model.requestingPC?.ip == ip else { return connection.cancel() }
            guard !model.phase.isActive, self.active == nil else { return self.finish(connection, "B") }
            let id = UUID()
            guard model.acceptRequest(from: ip, owner: id) else { return self.finish(connection, "N") }
            self.owner = id
            self.active = connection
            connection.send(content: Data("A".utf8), completion: .contentProcessed { _ in })
            // Only this stream can release its own session. A transport drop
            // alone must not interrupt music or the UDP reconnect loop.
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak model] data, _, _, _ in
                defer { connection.cancel() }
                guard let self, self.active === connection else { return }
                self.active = nil
                self.owner = nil
                if data == Data("D".utf8) { model?.stopRequest(id) }
            }
        }
    }

    private func finish(_ connection: NWConnection, _ reply: String) {
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
