import Foundation
import Network
import SafariServices
import UIKit

/// The published OSS redirect uses 127.0.0.1. Safari stays presented in Appwright while the callback is in flight.
@MainActor
final class ChatGPTLoopback: NSObject, SFSafariViewControllerDelegate {
    private enum Event {
        case ready(UInt16)
        case callback(Result<ChatGPTAuthorization.Callback, ChatGPTConnectionError>, UInt16)
    }

    private let attempt: ChatGPTAuthorization
    private let listener: NWListener
    private let events = AsyncThrowingStream<Event, Error>.makeStream(bufferingPolicy: .bufferingNewest(2))
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var browser: SFSafariViewController?
    private var finished = false

    init(attempt: ChatGPTAuthorization) throws {
        self.attempt = attempt
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        super.init()
    }

    func run() async throws -> (ChatGPTAuthorization.Callback, UInt16) {
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in self?.changed(state) }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.finished, self.connections.count < 8 else { connection.cancel(); return }
                self.connections[ObjectIdentifier(connection)] = connection
                connection.start(queue: .main)
                self.read(connection, Data())
            }
        }
        listener.start(queue: .main)
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            events.continuation.finish(throwing: ChatGPTConnectionError.cancelled)
        }
        defer {
            timeout.cancel()
            stop()
            browser?.dismiss(animated: true)
        }
        for try await event in events.stream {
            try Task.checkCancellation()
            switch event {
            case .ready(let port): try showBrowser(attempt.url(port: port))
            case .callback(let result, let port): return (try result.get(), port)
            }
        }
        throw ChatGPTConnectionError.cancelled
    }

    func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        events.continuation.finish(throwing: ChatGPTConnectionError.cancelled)
    }

    private func changed(_ state: NWListener.State) {
        switch state {
        case .ready:
            if let port = listener.port?.rawValue, !finished { events.continuation.yield(.ready(port)) }
        case .failed, .cancelled:
            if !finished { events.continuation.finish(throwing: ChatGPTConnectionError.callback) }
        default: break
        }
    }

    private func showBrowser(_ url: URL) throws {
        guard browser == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard var presenter = scenes.first(where: { $0.activationState == .foregroundActive })?
            .keyWindow?.rootViewController else { throw ChatGPTConnectionError.foregroundOnly }
        while let shown = presenter.presentedViewController { presenter = shown }
        let controller = SFSafariViewController(url: url)
        controller.delegate = self
        browser = controller
        presenter.present(controller, animated: true)
    }

    private func read(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self else { connection.cancel(); return }
                let buffer = received + (data ?? Data())
                if self.finished || error != nil || buffer.count > 8192 {
                    self.remove(connection)
                } else if let end = buffer.range(of: Data("\r\n\r\n".utf8))?.lowerBound {
                    self.respond(connection, request: String(decoding: buffer[..<end], as: UTF8.self))
                } else if complete {
                    self.remove(connection)
                } else {
                    self.read(connection, buffer)
                }
            }
        }
    }

    private func respond(_ connection: NWConnection, request: String) {
        let line = request.split(separator: "\r\n", maxSplits: 1).first?.split(separator: " ") ?? []
        let port = listener.port?.rawValue ?? 0
        let result = line.count == 3 && line[0] == "GET" && port > 0
            ? attempt.callback(String(line[1]), port: port) : nil
        let body = result == nil ? "Invalid Appwright callback." : "Return to Appwright to finish signing in."
        let status = result == nil ? "400 Bad Request" : "200 OK"
        let reply = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
            + body
        if result != nil { finished = true; listener.cancel() }
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in
                guard let self else { connection.cancel(); return }
                self.remove(connection)
                if let result {
                    self.events.continuation.yield(.callback(result, port))
                    self.events.continuation.finish()
                }
            }
        })
    }

    private func remove(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }

    private func stop() {
        finished = true
        listener.cancel()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }
}
