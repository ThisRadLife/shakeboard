import Foundation

struct CaptureHealth {
    enum Event: Equatable {
        case captured
        case secureInputBlocked
        case unstableRead
        case oversizeImageDropped
        case neutralRead
    }

    enum Warning: Equatable, CaseIterable {
        case secureInput
        case unstableReads
        case oversizeImage
        case pasteboardDenied
    }

    private var enabled = true
    private var firstSecureInputBlock: Date?
    private var secureInputBlocks = 0
    private var consecutiveUnstableReads = 0
    private var secureInputWarning = false
    private var unstableReadWarning = false
    private var oversizeImageWarning = false

    mutating func record(_ event: Event, at time: Date) {
        guard enabled else { return }
        switch event {
        case .captured:
            resetEventState()
        case .secureInputBlocked:
            secureInputBlocks += 1
            if firstSecureInputBlock == nil { firstSecureInputBlock = time }
            if secureInputBlocks >= 2, let firstSecureInputBlock,
               time.timeIntervalSince(firstSecureInputBlock) > 60 {
                secureInputWarning = true
            }
        case .unstableRead:
            consecutiveUnstableReads += 1
            if consecutiveUnstableReads >= 3 { unstableReadWarning = true }
        case .oversizeImageDropped:
            oversizeImageWarning = true
        case .neutralRead:
            consecutiveUnstableReads = 0
        }
    }

    mutating func reset() {
        resetEventState()
    }

    mutating func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        if !enabled { resetEventState() }
    }

    func warnings(at time: Date, accessStatus: PasteboardAccessStatus,
                  isEnabled: Bool = true) -> [Warning] {
        guard enabled, isEnabled else { return [] }
        var result: [Warning] = []
        if secureInputWarning { result.append(.secureInput) }
        if unstableReadWarning { result.append(.unstableReads) }
        if oversizeImageWarning { result.append(.oversizeImage) }
        if accessStatus == .alwaysDeny { result.append(.pasteboardDenied) }
        return result
    }

    private mutating func resetEventState() {
        firstSecureInputBlock = nil
        secureInputBlocks = 0
        consecutiveUnstableReads = 0
        secureInputWarning = false
        unstableReadWarning = false
        oversizeImageWarning = false
    }
}
