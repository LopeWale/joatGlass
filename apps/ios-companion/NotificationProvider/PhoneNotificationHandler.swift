import AccessoryNotifications
import AccessoryTransportExtension
import Foundation
import Synchronization

// iOS supplies only sources the user authorized in the system picker.
// Never match on display names, persist content, or feed alerts back into Shortcuts.
@available(iOS 26.5, *)
struct ForwardedCard: Sendable, Equatable, Codable {
    let id: AccessoryNotification.Identifier
    let app: String
    let date: Date
    let title: String?
    let subtitle: String?
    let body: String?

    init(_ notification: AccessoryNotification) {
        id = notification.identifier
        app = notification.sourceName
        date = notification.deliveryDate
        title = notification.title
        subtitle = notification.subtitle
        body = notification.body?.string
    }
}

@available(iOS 26.5, *)
enum ForwardedChange: Sendable, Equatable, Codable {
    case add(ForwardedCard, mayAlert: Bool)
    case update(ForwardedCard)
    case remove(AccessoryNotification.Identifier)
    case clear
}

// The device codec must implement the accessory's approved format. A successful
// send to Apple's transport is not proof that the accessory alerted.
@available(iOS 26.5, *)
protocol NotificationAccessoryCodec: Sendable {
    func encode(_ change: ForwardedChange) throws -> AccessoryMessage
    func invalidate()
}

// JOAT's application payload for Apple's encrypted accessory transport.
// This is not an Even G2 Bluetooth packet. It requires a compatible receiver.
@available(iOS 26.5, *)
struct PhoneNotificationPayload: NotificationAccessoryCodec {
    func encode(_ change: ForwardedChange) throws -> AccessoryMessage {
        let data = try JSONEncoder().encode(change)
        return AccessoryMessage { AccessoryMessage.Payload(data: data) }
    }
    func invalidate() {}
}

@available(iOS 26.5, *)
final class PhoneNotificationHandler: NotificationsForwarding.AccessoryNotificationsHandler {
    typealias Session = any NotificationsForwarding.AccessoryNotificationsSession
    typealias MakeCodec = @Sendable () -> any NotificationAccessoryCodec

    private struct Connection: Sendable {
        let id = UUID()
        let session: Session
        let codec: any NotificationAccessoryCodec
        var active: (Request, Task<Void, Never>)?
        var waiting = [Request]()

        func stop() {
            active?.0.cancel()
            active?.1.cancel()
            for request in waiting { request.cancel() }
            codec.invalidate()
        }
    }
    private let connection = Mutex<Connection?>(nil)
    private let makeCodec: MakeCodec
    private let activated = Mutex(false)
    var waitingCount: Int { connection.withLock { $0?.waiting.count ?? 0 } }

    private let preferences: @Sendable () -> ForwardingPreferences

    init(preferences: @escaping @Sendable () -> ForwardingPreferences,
         makeCodec: @escaping MakeCodec) {
        self.preferences = preferences
        self.makeCodec = makeCodec
    }

    func didActivate(for session: NotificationsForwarding.Session) {
        activate(session)
    }

    func activate(_ session: Session) {
        // A handler belongs to exactly one Apple session. Untagged callbacks
        // from a previous session must never be rebound to another device.
        let accepted = activated.withLock { used in
            guard !used else { return false }
            used = true
            connection.withLock { $0 = Connection(session: session, codec: makeCodec()) }
            return true
        }
        if !accepted { didInvalidate() }
    }

    func didInvalidate() {
        activated.withLock { $0 = true }
        let old = connection.withLock { state in
            let prior = state
            state = nil
            return prior
        }
        old?.stop()
    }

    func addNotification(_ notification: AccessoryNotification,
                         alertingContext: AlertingContext) async throws -> Bool {
        try Task.checkCancellation()
        let settings = preferences()
        guard settings.enabled else { return false }
        let mayAlert = settings.popups && alertingContext.shouldAlert && !alertingContext.isSuppressedByFocus
        let (stream, completion) = AsyncThrowingStream<Void, Error>.makeStream()
        let request = Request(.add(ForwardedCard(notification), mayAlert: mayAlert), completion)
        guard enqueue(request) else { throw CancellationError() }
        try await withTaskCancellationHandler {
            for try await _ in stream {}
            try Task.checkCancellation()
        } onCancel: {
            self.cancel(request)
        }
        // No affirmative display receipt. Preserve the iPhone alert.
        return false
    }

    func updateNotification(_ notification: AccessoryNotification) {
        guard preferences().enabled else { return }
        enqueue(Request(.update(ForwardedCard(notification))))
    }

    func removeNotification(identifier: AccessoryNotification.Identifier) {
        enqueue(Request(.remove(identifier)))
    }

    func removeAllNotifications() {
        enqueue(Request(.clear))
    }

    func messageHandler(_ message: TransportMessage) {
        // Display only. No replies or dismissals without verified session ownership.
    }

    // Cancellation releases queued card content even if transport is blocked.
    private final class Request: Sendable {
        let content: Mutex<ForwardedChange?>
        let withdrawal: Bool
        let completion: AsyncThrowingStream<Void, Error>.Continuation?
        init(_ change: ForwardedChange, _ completion: AsyncThrowingStream<Void, Error>.Continuation? = nil) {
            switch change {
            case .remove, .clear: withdrawal = true
            case .add, .update: withdrawal = false
            }
            content = Mutex(change)
            self.completion = completion
        }
        func cancel() {
            content.withLock { $0 = nil }
            completion?.finish(throwing: CancellationError())
        }
    }

    private func run(_ request: Request, id: UUID) async throws {
        try Task.checkCancellation()
        let (session, codec) = try connection.withLock { state in
            guard let state, state.id == id else { throw CancellationError() }
            return (state.session, state.codec)
        }
        guard let change = request.content.withLock({ value in
            defer { value = nil }
            return value
        }) else { throw CancellationError() }
        let isWithdrawal = request.withdrawal
        do {
            // Replacing or withdrawing an existing ID is idempotent. Never
            // retry a new alert, since the first send may have reached the user.
            let retryable: Bool
            switch change {
            case .add: retryable = false
            case .update, .remove, .clear: retryable = true
            }
            // Recheck after queueing. A withdrawal must pass even when muted.
            let settings = preferences()
            guard isWithdrawal || settings.enabled else { return }
            let outgoing: ForwardedChange
            if case let .add(card, alert) = change {
                outgoing = .add(card, mayAlert: alert && settings.popups)
            } else {
                outgoing = change
            }
            let message = try codec.encode(outgoing)
            var delay = 150
            while true {
                try Task.checkCancellation()
                do {
                    try await session.send(message: message)
                    try Task.checkCancellation()
                    return
                } catch let failure as AccessoryMessage.Error where retryable && delay <= 1200 {
                    switch failure {
                    case .transportFailed, .transportUnavailable: break
                    @unknown default: throw failure
                    }
                    try await Task.sleep(for: .milliseconds(delay))
                    if !isWithdrawal && !preferences().enabled { return }
                    delay *= 2
                }
            }
        } catch {
            if isWithdrawal { didInvalidate() }
            throw error
        }
    }

    private func cancel(_ request: Request) {
        let task = connection.withLock { state -> Task<Void, Never>? in
            if state?.active?.0 === request { return state?.active?.1 }
            state?.waiting.removeAll { $0 === request }
            return nil
        }
        request.cancel()
        task?.cancel()
    }

    // Only the active send owns a task. Waiting requests can be removed without
    // breaking ordering, even if the transport ignores task cancellation.
    private func startNext(_ state: inout Connection?) {
        guard let id = state?.id, state?.active == nil, state?.waiting.isEmpty == false,
              let request = state?.waiting.removeFirst() else { return }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { request.cancel(); return }
            do {
                try await self.run(request, id: id)
                request.completion?.finish()
            } catch {
                request.completion?.finish(throwing: error)
            }
            self.connection.withLock { state in
                guard state?.id == id else { return }
                state?.active = nil
                self.startNext(&state)
            }
        }
        state?.active = (request, task)
    }

    @discardableResult
    private func enqueue(_ request: Request) -> Bool {
        let accepted = connection.withLock { state in
            // Limit queued content, but allow identifier-only withdrawals
            // through even when all content slots are occupied.
            guard let waiting = state?.waiting else { return false }
            let limit = request.withdrawal ? 64 : 32
            if waiting.lazy.filter({ $0.withdrawal == request.withdrawal }).count >= limit {
                // At capacity, supersede only an unsent update for the same
                // source and notification. Preserve the order of other IDs.
                guard case .update(let latest) = request.content.withLock({ $0 }) else { return false }
                for i in waiting.indices.reversed() {
                    switch waiting[i].content.withLock({ $0 }) {
                    case .clear, nil: return false
                    case .remove(let id) where id == latest.id: return false
                    case .add(let card, _) where card.id == latest.id: return false
                    case .update(let card) where card.id == latest.id:
                        state?.waiting.remove(at: i)
                        state?.waiting.append(request)
                        return true
                    default: continue
                    }
                }
                return false
            }
            state?.waiting.append(request)
            startNext(&state)
            return true
        }
        if !accepted {
            request.cancel()
            // Once a withdrawal cannot be queued, this session can no
            // longer safely accept new content. Never dismiss phone alerts.
            if request.withdrawal { didInvalidate() }
        }
        return accepted
    }
}
