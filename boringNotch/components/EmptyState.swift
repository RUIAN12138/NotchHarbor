//
//  EmptyState.swift
//
// Created by Harsh Vardhan  Goswami  on  04/08/24.
//

import SwiftUI

struct EmptyStateView: View {
    var message: String
    @State private var isVisible = true
    
    var body: some View {
        HStack {
            MinimalFaceFeatures(
                height: 70, width: 80)
            Text(message)
                .harborFont(14)
                .foregroundColor(.gray)
        }.transition(.blurReplace.animation(HarborMotion.respecting(.spring(.bouncy(duration: 0.3)))))
    }
}

#Preview {
    EmptyStateView(message: "Play some music babies")
}
