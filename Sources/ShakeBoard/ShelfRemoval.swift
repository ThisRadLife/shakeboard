//
//  ShelfRemoval.swift
//  Test seam for deciding whether removing one shelf item needs confirmation.
//

import Foundation

@MainActor
extension StripController {
    func requestShelfRemoval(_ item: ShelfItem) {
        let needsConfirmation = item.ownedCopy && StripState.isImageFile(item)
            && FileManager.default.fileExists(atPath: item.url.path)
        if needsConfirmation {
            state.pendingShelfRemoval = item.id
        } else {
            state.pendingShelfRemoval = nil
            state.shelf.remove(item)
        }
    }

    func confirmShelfRemoval() {
        guard let id = state.pendingShelfRemoval, let item = state.file(id) else {
            state.pendingShelfRemoval = nil
            return
        }
        state.pendingShelfRemoval = nil
        state.shelf.remove(item)
    }

    func cancelShelfRemoval() {
        state.pendingShelfRemoval = nil
    }
}
