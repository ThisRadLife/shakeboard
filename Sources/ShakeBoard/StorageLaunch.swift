//
//  StorageLaunch.swift
//  ShakeBoard -- ordered clipboard-storage launch seam.
//

import Foundation

@MainActor
enum StorageLaunch {
    static func run(hold: RecoveryHold, pinboards: PinboardStore, stack: PasteStack,
                    clipStore: ClipStore, configure: () -> Void = {}) {
        hold.load()
        pinboards.load()
        stack.load()
        if let setAside = pinboards.setAsideFileName { _ = hold.place(setAside) }
        else if pinboards.readOnly { _ = hold.place("pinboards.json (unreadable)") }
        if let setAside = stack.setAsideFileName { _ = hold.place(setAside) }
        else if stack.readOnly { _ = hold.place("stacks.json (unreadable)") }
        clipStore.pinned = { [weak pinboards, weak stack] in
            (stack?.pinnedIDs ?? []).union(pinboards?.allClipIDs ?? [])
        }
        let retentionHeld = { [weak hold, weak pinboards, weak stack] in
            (hold?.isHeld ?? true) || (pinboards?.readOnly ?? false) || (stack?.readOnly ?? false)
        }
        clipStore.retentionHeld = retentionHeld
        pinboards.pruneHeld = retentionHeld
        stack.pruneHeld = retentionHeld
        configure()
        clipStore.load()
        if let setAside = clipStore.quarantinedOnLastLoad { _ = hold.place(setAside) }
        guard !clipStore.isDegraded, !retentionHeld() else { return }
        let existing = Set(clipStore.clips.map(\.id))
        pinboards.prune(keeping: existing)
        stack.prune(keeping: existing)
    }

    @discardableResult
    static func resumeNormalRetention(hold: RecoveryHold, pinboards: PinboardStore,
                                      stack: PasteStack, clipStore: ClipStore) -> Bool {
        guard hold.release() else { return false }
        pinboards.acknowledgeSetAside()
        clipStore.prune()
        pruneReferences(hold: hold, pinboards: pinboards, stack: stack, clipStore: clipStore)
        return true
    }

    static func pruneReferences(hold: RecoveryHold, pinboards: PinboardStore,
                                stack: PasteStack, clipStore: ClipStore) {
        guard !clipStore.isDegraded else { return }
        let existing = Set(clipStore.clips.map(\.id))
        pinboards.prune(keeping: existing)
        stack.prune(keeping: existing)
    }
}
