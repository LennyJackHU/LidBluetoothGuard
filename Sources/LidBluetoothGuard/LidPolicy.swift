import Foundation

enum LidState {
    case open
    case closed
    case unavailable
}

// All callbacks run on the main run loop. No background polling.
final class LidPolicy {
    private let read: () -> Bool?
    private let write: (Bool) -> Void
    private let save: (Bool) -> Void
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    private var lastLid: LidState = .unavailable
    private var generation = 0
    private var checking = false
    private(set) var pending: Bool {
        didSet { if pending != oldValue { save(pending) } }
    }
    var currentLid: () -> LidState = { .unavailable }
    var restoreOnOpen: Bool {
        didSet { if !restoreOnOpen { cancelRestore() } }
    }

    init(restoreOnOpen: Bool, read: @escaping () -> Bool?, write: @escaping (Bool) -> Void,
         pending: Bool = false, save: @escaping (Bool) -> Void = { _ in },
         schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, action in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
         }) {
        self.restoreOnOpen = restoreOnOpen
        self.read = read
        self.write = write
        self.pending = pending && restoreOnOpen
        self.save = save
        self.schedule = schedule
        if pending && !restoreOnOpen { save(false) }
    }

    func reset() {
        lastLid = .unavailable
        cancelRestore()
    }

    private func cancelRestore() {
        generation += 1
        checking = false
        pending = false
    }

    func woke() {
        guard pending else { return }
        handle(currentLid())
        // On wake, the registry can still contain the pre-sleep lid state.
        guard lastLid == .closed, !checking else { return }
        schedule(0.7) { [weak self, generation] in
            guard let self, self.generation == generation, self.pending else { return }
            self.handle(self.currentLid())
        }
    }

    func handle(_ lid: LidState) {
        switch lid {
        case .closed:
            guard lastLid != .closed else { return }
            lastLid = .closed
            generation += 1
            checking = false
            guard read() == true else { return }
            // The controller can still report "on" immediately after the request.
            pending = restoreOnOpen
            write(false)
        case .open, .unavailable:
            if lid == .open { lastLid = .open }
            guard pending, !checking else { return }
            checking = true
            checkRestore(lid, attempt: 0)
        }
    }

    private func checkRestore(_ lid: LidState, attempt: Int) {
        let delays: [TimeInterval] = [0.4, 1, 2]
        if lid == .closed {
            checking = false
            lastLid = .closed
            return
        }
        if lid == .open {
            lastLid = .open
            switch read() {
            case true where attempt > 0:
                cancelRestore()
                return
            case false where attempt < delays.count:
                write(true)
            default:
                break
            }
        }
        guard attempt < delays.count else {
            cancelRestore()
            return
        }
        schedule(delays[attempt]) { [weak self, generation] in
            guard let self, self.generation == generation else { return }
            self.checkRestore(self.currentLid(), attempt: attempt + 1)
        }
    }
}
