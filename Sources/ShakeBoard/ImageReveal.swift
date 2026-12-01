//
//  ImageReveal.swift
//  Test seam for choosing where the strip lands after a copied shelf image.
//

import Foundation

enum ImageRevealOutcome: Equatable {
    case openedHome
    case showedNewImage
    case leftAlone
}

@MainActor
extension StripState {
    @discardableResult
    func revealForNewShelfImage(_ itemID: UUID?, stripWasShown: Bool, summoned: Bool,
                                isPreviewing: Bool, isDragging: Bool) -> ImageRevealOutcome {
        if !stripWasShown { dismissTransientPrompts() }
        if summoned { return .leftAlone }

        let hasRememberedView = board != nil || filter != .all
        let isBusy = !query.isEmpty || editing != nil || isPreviewing || !picks.isEmpty || isDragging
        if stripWasShown && (hasRememberedView || isBusy) { return .leftAlone }

        let hidesImageCopies = hideImageClips() && !shelf.isReadOnly
        if !hasRememberedView, !isBusy, hidesImageCopies,
           let itemID, file(itemID) != nil {
            goHome(target: .file(itemID))
            return .showedNewImage
        }

        goHome()
        return .openedHome
    }
}
