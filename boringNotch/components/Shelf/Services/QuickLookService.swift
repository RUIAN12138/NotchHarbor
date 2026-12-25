//
//  QuickLookService.swift
//  boringNotch
//
//  Created by Alexander on 2025-10-07.
//

import Foundation
import UniformTypeIdentifiers
import SwiftUI
import QuickLookUI
import AppKit

/// Owns just the observer and successful security-scope acquisitions of one
/// preview session. Idempotent release also covers service destruction.
private final class QuickLookSessionResources {
    var observer: NSObjectProtocol?
    private(set) var accessingURLs: [URL]

    init(urls: [URL]) {
        accessingURLs = urls.filter { url in
            !url.isFileURL || url.startAccessingSecurityScopedResource()
        }
    }

    func release() {
        guard observer != nil || !accessingURLs.isEmpty else { return }
        let oldObserver = observer
        observer = nil
        let oldURLs = accessingURLs
        accessingURLs.removeAll()
        if let oldObserver { NotificationCenter.default.removeObserver(oldObserver) }
        NSLog("Stopping access to \(oldURLs.count) URLs")
        for url in oldURLs where url.isFileURL {
            url.stopAccessingSecurityScopedResource()
        }
    }

    deinit { release() }
}

@MainActor
final class QuickLookService: ObservableObject {
    @Published var urls: [URL] = []
    @Published var selectedURL: URL?
    @Published var isQuickLookOpen: Bool = false

    private var previewPanel: QLPreviewPanel?
    private var previewSession: UUID?
    private var resources: QuickLookSessionResources?

    // Main-actor publication can synchronously call another lifecycle operation.
    // Finish the current state mutation first so a willSet from the old
    // operation cannot overwrite a newer show/hide.
    private enum Action {
        case show([URL], selectFirst: Bool)
        case updateSelection([URL])
        case hide
        case panelClosed(UUID, QLPreviewPanel)
    }
    private var pendingActions: [Action] = []
    private var applyingAction = false

    func show(urls: [URL], selectFirst: Bool = true, slideshow: Bool = false) {
        guard !urls.isEmpty else { return }
        perform(.show(urls, selectFirst: selectFirst))
    }

    func hide() {
        perform(.hide)
    }

    private func perform(_ action: Action) {
        pendingActions.append(action)
        guard !applyingAction else { return }
        applyingAction = true
        defer { applyingAction = false }
        while !pendingActions.isEmpty {
            switch pendingActions.removeFirst() {
            case let .show(urls, selectFirst):
                applyShow(urls: urls, selectFirst: selectFirst)
            case let .updateSelection(urls):
                if isQuickLookOpen { applyShow(urls: urls, selectFirst: true) }
            case .hide:
                clearPreview()
            case let .panelClosed(session, panel):
                guard previewSession == session, previewPanel === panel else { continue }
                clearPreview()
            }
        }
    }

    private func applyShow(urls: [URL], selectFirst: Bool) {
        releaseCurrentSession()
        let session = UUID()
        let owned = QuickLookSessionResources(urls: urls)
        resources = owned
        previewSession = session
        self.urls = owned.accessingURLs
        self.isQuickLookOpen = true
        if selectFirst { self.selectedURL = owned.accessingURLs.first }

        // The shared panel may be reused by later logical preview sessions.
        // Capture this session at registration, before the asynchronous hop.
        if let panel = QLPreviewPanel.shared() {
            previewPanel = panel
            owned.observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: panel, queue: nil
            ) { [weak self, weak panel] _ in
                Task { @MainActor [weak self, weak panel] in
                    guard let self, let panel else { return }
                    self.perform(.panelClosed(session, panel))
                }
            }
        }
    }

    private func releaseCurrentSession() {
        previewSession = nil
        previewPanel = nil
        let owned = resources
        resources = nil
        owned?.release()
    }

    private func clearPreview() {
        releaseCurrentSession()
        // Presentation is driven by the existing SwiftUI selectedURL binding.
        selectedURL = nil
        urls.removeAll()
        isQuickLookOpen = false
    }

    func showQuickLook(urls: [URL]) {
        show(urls: urls, selectFirst: true, slideshow: false)
    }

    func updateSelection(urls: [URL]) {
        guard !urls.isEmpty else { return }
        perform(.updateSelection(urls))
    }
}

struct QuickLookPresenter: ViewModifier {
    @ObservedObject var service: QuickLookService

    func body(content: Content) -> some View {
        content
            .quickLookPreview($service.selectedURL, in: service.urls)
    }
}

extension View {
    func quickLookPresenter(using service: QuickLookService) -> some View {
        self.modifier(QuickLookPresenter(service: service))
    }
}


final class QuickLookDataSource: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private let urls: [URL]

    init(urls: [URL]) {
        self.urls = urls
        super.init()
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        return urls.count
    }
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        guard index >= 0 && index < urls.count else { return nil }
        return urls[index] as QLPreviewItem
    }
}
