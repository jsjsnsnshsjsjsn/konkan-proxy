//
//  DocumentPickerModifier.swift
//  ApexAgent
//
//  `fileImporter` is a View modifier, not a method — wrapping it keeps the call
//  site in ChatView declarative and lets us own the result decoding in one place.
//

import SwiftUI
import UniformTypeIdentifiers

struct DocumentPickerModifier: ViewModifier {

    @Binding var isPresented: Bool
    var onPick: ([URL]) -> Void

    func body(content: Content) -> some View {
        content.fileImporter(
            isPresented: $isPresented,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                onPick(urls)
            case .failure:
                Haptics.error()
            }
        }
    }
}
