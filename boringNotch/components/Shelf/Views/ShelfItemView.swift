//
//  ShelfItemView.swift
//  boringNotch
//
//  Created by Alexander on 2025-09-24.
//

import AppKit
import SwiftUI
import Defaults

import QuickLook

struct ShelfItemView: View {
    let item: ShelfItem
    let fillsColumn: Bool
    let tileWidth: CGFloat
    @ObservedObject var selection = ShelfSelectionModel.shared
    @StateObject private var viewModel: ShelfItemViewModel
    @EnvironmentObject private var quickLookService: QuickLookService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var cachedPreviewImage: NSImage?
    @State private var debouncedDropTarget = false
    @State private var dropTargetDebounceTask: Task<Void, Never>?
    @State private var isHovering = false

    private var isSelected: Bool { viewModel.isSelected }
    private var isSweepAnchor: Bool { selection.isSweepSelecting && selection.sweepAnchorID == item.id }
    private var shouldHideDuringDrag: Bool { selection.isDragging && selection.isSelected(item.id) && false }
    
    init(item: ShelfItem, fillsColumn: Bool = false, tileWidth: CGFloat = 94) {
        self.item = item
        self.fillsColumn = fillsColumn
        self.tileWidth = tileWidth
        _viewModel = StateObject(wrappedValue: ShelfItemViewModel(item: item))
    }

    var body: some View {
        ZStack {
            if !shouldHideDuringDrag {
                VStack(alignment: .center, spacing: 5) {
                    if viewModel.isRenaming {
                        renameEditor
                    } else {
                        iconView
                        textView
                    }
                }
                .padding(.vertical, 7)
                .padding(.horizontal, 6)
                .frame(maxWidth: fillsColumn ? .infinity : tileWidth)
                .frame(width: fillsColumn ? nil : tileWidth)
                .background(backgroundView)
                .overlay(alignment: .topTrailing) {
                    if isSelected && !viewModel.isRenaming {
                        ZStack {
                            Circle()
                                .fill(Color.primary)
                                .frame(width: 15, height: 15)
                            Image(systemName: "checkmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                        }
                        .padding(5)
                        .transition(.scale(scale: 0.35).combined(with: .opacity))
                        .allowsHitTesting(false)
                    }
                }
                .scaleEffect(
                    reduceMotion || viewModel.isRenaming
                    ? 1.0
                    : (isSweepAnchor ? 1.04 : (isHovering ? 1.025 : 1.0))
                )
                .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .harborAnimation(HarborMotion.quick, value: debouncedDropTarget)
                .harborAnimation(HarborMotion.quick, value: isSelected)
                .harborAnimation(HarborMotion.quick, value: isSweepAnchor)
                .harborAnimation(HarborMotion.quick, value: isHovering)

                if !viewModel.isRenaming {
                    DraggableClickHandler(
                        item: item,
                        viewModel: viewModel,
                        cachedPreviewImage: $cachedPreviewImage,
                        dragPreviewContent: {
                            DragPreviewView(thumbnail: viewModel.thumbnail ?? item.icon, displayName: item.displayName)
                        },
                        onRightClick: viewModel.handleRightClick,
                        onClick: { event, nsview in
                            viewModel.handleClick(event: event, view: nsview)
                        }
                    )
                }
            } else {
                Color.clear
                    .frame(maxWidth: fillsColumn ? .infinity : tileWidth)
                    .frame(width: fillsColumn ? nil : tileWidth)
                    .padding(.vertical, 7)
            }
        }
        .onHover { hovering in
            isHovering = hovering
        }
        .onChange(of: viewModel.isDropTargeted) { _, targeted in
            dropTargetDebounceTask?.cancel()
            dropTargetDebounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                debouncedDropTarget = targeted
            }
        }
        .onDisappear {
            dropTargetDebounceTask?.cancel()
            dropTargetDebounceTask = nil
        }
        .onAppear {
            Task { 
                await viewModel.loadThumbnail()
                // Pre-render drag preview once on appear
                if cachedPreviewImage == nil {
                    cachedPreviewImage = await renderDragPreview()
                }
            }
            viewModel.onQuickLookRequest = { urls in
                quickLookService.show(urls: urls, selectFirst: true)
            }
        }
        .onChange(of: item) { _, _ in
            Task { cachedPreviewImage = await renderDragPreview() }
        }
        .onChange(of: viewModel.thumbnail) { _, _ in
            // Invalidate cached preview when thumbnail changes
            Task {
                cachedPreviewImage = await renderDragPreview()
            }
        }
        .quickLookPresenter(using: quickLookService)
    }

    // MARK: - View Components

    private var renameEditor: some View {
        VStack(spacing: 3) {
            Group {
                if viewModel.renameNeedsFolderAccess {
                    Button("授权文件夹") { viewModel.requestRenameFolderAccess() }
                        .buttonStyle(HarborSystemButtonStyle(.bordered))
                        .controlSize(.small)
                } else if let error = viewModel.renameError {
                    Text(error)
                        .harborFont(10)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .help(error)
                } else {
                    HarborIcon(systemName: "pencil")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 29)

            ShelfRenameField(name: viewModel.draftTitle, submit: viewModel.commitRename,
                             cancel: viewModel.cancelRename)
                .frame(height: 22)
                .padding(.horizontal, 2)
        }
        .frame(height: 68)
    }

    private var iconView: some View {
        Image(nsImage: viewModel.thumbnail ?? item.icon)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 42, height: 42)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.16), radius: 3, x: 0, y: 1.5)
    }

    private var textView: some View {
        Text(item.displayName)
            .harborFont(11, weight: .medium)
            .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.88))
            .lineLimit(2)
            .truncationMode(.middle)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .top)
    }

    private var backgroundView: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(backgroundColor)
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        strokeColor,
                        lineWidth: strokeWidth
                    )
            )
    }

    private var backgroundColor: Color {
        if debouncedDropTarget {
            return Color.primary.opacity(0.20)
        } else if isSelected {
            return Color.primary.opacity(0.13)
        } else if isHovering {
            return Color.primary.opacity(0.065)
        } else {
            return Color.clear
        }
    }

    private var strokeColor: Color {
        if debouncedDropTarget {
            return Color.primary.opacity(0.78)
        } else if isSelected {
            return Color.primary.opacity(0.54)
        } else if isHovering {
            return Color.primary.opacity(0.16)
        } else {
            return Color.clear
        }
    }

    private var strokeWidth: CGFloat {
        if debouncedDropTarget {
            return 1.75
        } else if isSelected {
            return 1.25
        } else if isHovering {
            return 0.75
        } else {
            return 0.5
        }
    }
    
    // MARK: - Drag Preview Rendering
    
    @MainActor
    private func renderDragPreview() async -> NSImage {
        let content = DragPreviewView(thumbnail: viewModel.thumbnail ?? item.icon, displayName: item.displayName)
        let renderer = ImageRenderer(content: content)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2.0
        return renderer.nsImage ?? (viewModel.thumbnail ?? item.icon)
    }

    
}

private struct ShelfRenameField: NSViewRepresentable {
    let name: String
    let submit: (String) -> Void
    let cancel: () -> Void

    final class Input: NSTextField {
        weak var editingPanel: BoringNotchSkyLightWindow?

        override var needsPanelToBecomeKey: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.beginEditing(selectBasename: true) }
        }

        override func mouseDown(with event: NSEvent) {
            beginEditing(selectBasename: false)
            super.mouseDown(with: event)
        }

        private func beginEditing(selectBasename: Bool) {
            guard let panel = window as? BoringNotchSkyLightWindow,
                  panel.beginShelfRenameEditing(self) else { return }
            editingPanel = panel
            guard selectBasename, let editor = currentEditor() else { return }
            let fileExtension = (stringValue as NSString).pathExtension
            let basename = fileExtension.isEmpty ? stringValue : (stringValue as NSString).deletingPathExtension
            editor.selectedRange = NSRange(location: 0, length: basename.utf16.count)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: ShelfRenameField
        init(_ field: ShelfRenameField) { self.field = field }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if command == #selector(NSResponder.insertNewline(_:)) {
                field.submit(textView.string)
                return true
            }
            if command == #selector(NSResponder.cancelOperation(_:)) {
                field.cancel()
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let input = notification.object as? Input else { return }
            DispatchQueue.main.async { [weak input] in
                guard let input, input.currentEditor() == nil else { return }
                input.editingPanel?.endPanelTextEditing(input)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Input {
        let input = Input()
        input.delegate = context.coordinator
        input.stringValue = name
        input.font = .systemFont(ofSize: 12)
        input.usesSingleLineMode = true
        input.setAccessibilityLabel(String(localized: "文件名"))
        input.setAccessibilityIdentifier("shelf-rename-input")
        input.toolTip = String(localized: "按回车保存，按 Escape 取消")
        return input
    }

    func updateNSView(_ input: Input, context: Context) {
        context.coordinator.field = self
    }

    static func dismantleNSView(_ input: Input, coordinator: Coordinator) {
        let panel = input.editingPanel
        DispatchQueue.main.async { [weak panel] in panel?.endPanelTextEditing(input) }
    }
}

// MARK: - Draggable Click Handler with NSDraggingSource
private struct DraggableClickHandler<Content: View>: NSViewRepresentable {
    let item: ShelfItem
    let viewModel: ShelfItemViewModel
    @Binding var cachedPreviewImage: NSImage?
    @ViewBuilder let dragPreviewContent: () -> Content
    let onRightClick: (NSEvent, NSView) -> Void
    let onClick: (NSEvent, NSView) -> Void
    
    func makeNSView(context: Context) -> DraggableClickView {
        let view = DraggableClickView()
        view.item = item
        view.viewModel = viewModel
        view.dragPreviewImage = cachedPreviewImage
        view.onRightClick = onRightClick
        view.onClick = onClick
        return view
    }
    
    func updateNSView(_ nsView: DraggableClickView, context: Context) {
        let oldID = nsView.registeredItemID
        nsView.item = item
        nsView.viewModel = viewModel
        if oldID != item.id {
            if let oldID {
                ShelfSelectionModel.shared.unregisterItemView(nsView, for: oldID)
            }
            nsView.registeredItemID = item.id
            if nsView.window != nil {
                ShelfSelectionModel.shared.registerItemView(nsView, for: item.id)
            }
        }
        // Only update preview if cached version is available
        if let cached = cachedPreviewImage {
            nsView.dragPreviewImage = cached
        }
        nsView.onRightClick = onRightClick
        nsView.onClick = onClick
    }

    static func dismantleNSView(_ nsView: DraggableClickView, coordinator: ()) {
        nsView.teardown()
    }
    
    private func renderDragPreview() -> NSImage {
        let content = dragPreviewContent()
        let renderer = ImageRenderer(content: content)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2.0
        
        if let nsImage = renderer.nsImage {
            return nsImage
        }
        
        // Fallback to icon if rendering fails
        return viewModel.thumbnail ?? item.icon
    }
    
    final class DraggableClickView: NSView, NSDraggingSource {
        var item: ShelfItem!
        var registeredItemID: UUID?
        weak var viewModel: ShelfItemViewModel?
        var dragPreviewImage: NSImage?
        var onRightClick: ((NSEvent, NSView) -> Void)?
        var onClick: ((NSEvent, NSView) -> Void)?

        private var mouseDownEvent: NSEvent?
        private var lastSweepPoint: NSPoint = .zero
        private var initialWasSelected: Bool = false
        private var mouseDownAdditive: Bool = false
        private var didEnterSweep: Bool = false
        private var longPressWorkItem: DispatchWorkItem?
        private let dragThreshold: CGFloat = 4.0
        private let longPressDuration: TimeInterval = 0.28
        private var draggedURLs: [URL] = []
        private var draggedItems: [ShelfItem] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let id = item?.id else { return }
            registeredItemID = id
            if window != nil {
                ShelfSelectionModel.shared.registerItemView(self, for: id)
            } else {
                ShelfSelectionModel.shared.unregisterItemView(self, for: id)
            }
        }

        func teardown() {
            longPressWorkItem?.cancel()
            longPressWorkItem = nil
            if didEnterSweep {
                didEnterSweep = false
                ShelfSelectionModel.shared.endSweepSelection()
            }
            if let id = registeredItemID {
                ShelfSelectionModel.shared.unregisterItemView(self, for: id)
                registeredItemID = nil
            }
        }

        deinit {
            longPressWorkItem?.cancel()
        }
        
        override func rightMouseDown(with event: NSEvent) {
            longPressWorkItem?.cancel()
            longPressWorkItem = nil
            onRightClick?(event, self)
        }
        
        override func mouseDown(with event: NSEvent) {
            longPressWorkItem?.cancel()
            longPressWorkItem = nil
            didEnterSweep = false
            mouseDownEvent = event
            lastSweepPoint = event.locationInWindow
            initialWasSelected = ShelfSelectionModel.shared.isSelected(item.id)
            mouseDownAdditive = event.modifierFlags.contains(.command)

            onClick?(event, self)

            // 长按 0.28s 未拖出文件 → 进入滑动多选模式（与立即拖拽文件外出零冲突）
            if event.clickCount == 1 && !event.modifierFlags.contains(.control) {
                let work = DispatchWorkItem { [weak self] in
                    guard let self,
                          self.mouseDownEvent != nil,
                          !self.didEnterSweep,
                          !ShelfSelectionModel.shared.isDragging,
                          (NSEvent.pressedMouseButtons & 1) != 0 else { return }
                    self.didEnterSweep = true
                    if Defaults[.enableHaptics] {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    }
                    ShelfSelectionModel.shared.beginSweepSelection(
                        anchor: self.item,
                        additive: self.mouseDownAdditive,
                        initialSelected: self.initialWasSelected
                    )
                }
                longPressWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + longPressDuration, execute: work)
            }
        }
        
        override func mouseDragged(with event: NSEvent) {
            if didEnterSweep {
                if let window {
                    let current = event.locationInWindow
                    ShelfSelectionModel.shared.updateSweepSelection(from: lastSweepPoint, to: current, in: window)
                    lastSweepPoint = current
                    autoScrollEnclosingScrollViewIfNeeded(at: current)
                }
                return
            }

            guard let mouseDownEvent = mouseDownEvent else {
                super.mouseDragged(with: event)
                return
            }
            
            let dragDistance = hypot(
                event.locationInWindow.x - mouseDownEvent.locationInWindow.x,
                event.locationInWindow.y - mouseDownEvent.locationInWindow.y
            )
            
            if dragDistance > dragThreshold {
                longPressWorkItem?.cancel()
                longPressWorkItem = nil
                startDragSession(with: event)
                self.mouseDownEvent = nil
            } else {
                super.mouseDragged(with: event)
            }
        }

        override func mouseUp(with event: NSEvent) {
            longPressWorkItem?.cancel()
            longPressWorkItem = nil
            mouseDownEvent = nil
            if didEnterSweep {
                didEnterSweep = false
                ShelfSelectionModel.shared.endSweepSelection()
                return
            }
            super.mouseUp(with: event)
        }

        private func autoScrollEnclosingScrollViewIfNeeded(at windowPoint: NSPoint) {
            guard let scrollView = enclosingScrollView,
                  let docView = scrollView.documentView else { return }
            let clipBounds = scrollView.contentView.bounds
            let pointInScroll = scrollView.convert(windowPoint, from: nil)
            let scrollIsFlipped = scrollView.isFlipped
            let clipIsFlipped = scrollView.contentView.isFlipped
            let edgeBand: CGFloat = 24
            let step: CGFloat = 10
            var nextOrigin = clipBounds.origin

            if docView.bounds.height > clipBounds.height + 1 {
                let nearTop = scrollIsFlipped ? (pointInScroll.y < edgeBand) : (pointInScroll.y > scrollView.bounds.height - edgeBand)
                let nearBottom = scrollIsFlipped ? (pointInScroll.y > scrollView.bounds.height - edgeBand) : (pointInScroll.y < edgeBand)
                let maxY = max(0, docView.bounds.height - clipBounds.height)
                if nearTop {
                    nextOrigin.y = clipIsFlipped ? max(0, clipBounds.origin.y - step) : min(maxY, clipBounds.origin.y + step)
                } else if nearBottom {
                    nextOrigin.y = clipIsFlipped ? min(maxY, clipBounds.origin.y + step) : max(0, clipBounds.origin.y - step)
                }
            }
            if docView.bounds.width > clipBounds.width + 1 {
                let maxX = max(0, docView.bounds.width - clipBounds.width)
                if pointInScroll.x < edgeBand {
                    nextOrigin.x = max(0, clipBounds.origin.x - step)
                } else if pointInScroll.x > scrollView.bounds.width - edgeBand {
                    nextOrigin.x = min(maxX, clipBounds.origin.x + step)
                }
            }
            if nextOrigin != clipBounds.origin {
                scrollView.contentView.scroll(to: nextOrigin)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
        
        private func startDragSession(with event: NSEvent) {
            // Prepare dragging items
            let selectedItems = ShelfSelectionModel.shared.selectedItems(in: ShelfStateViewModel.shared.items)
            let itemsToDrag: [ShelfItem]

            if selectedItems.count > 1 && selectedItems.contains(where: { $0.id == item.id }) {
                itemsToDrag = selectedItems
            } else {
                itemsToDrag = [item]
            }

            // Store items being dragged for auto-remove feature
            draggedItems = itemsToDrag

            // Create dragging items for AppKit
            var draggingItems: [NSDraggingItem] = []

            for dragItem in itemsToDrag {
                if let pasteboardItem = createPasteboardItem(for: dragItem) {
                    let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)

                    // Use the drag preview image
                    let image = dragPreviewImage ?? dragItem.icon
                    let imageFrame = NSRect(
                        x: 0,
                        y: 0,
                        width: image.size.width,
                        height: image.size.height
                    )
                    draggingItem.setDraggingFrame(imageFrame, contents: image)

                    draggingItems.append(draggingItem)
                }
            }

            guard !draggingItems.isEmpty else { return }

            beginDraggingSession(with: draggingItems, event: event, source: self)
        }
        
        private func createPasteboardItem(for item: ShelfItem) -> NSPasteboardItem? {
            let pasteboardItem = NSPasteboardItem()

            switch item.kind {
            case .file:
                guard let url = ShelfStateViewModel.shared.resolveAndUpdateBookmark(for: item) else {
                    pasteboardItem.setString(item.displayName, forType: .string)
                    return pasteboardItem
                }
                
                // Start accessing security-scoped resource and keep it active during drag
                if url.startAccessingSecurityScopedResource() {
                    draggedURLs.append(url)
                    NSLog("🔐 Started security-scoped access for drag: \(url.path)")
                }
                
                pasteboardItem.setString(url.absoluteString, forType: .fileURL)
                pasteboardItem.setString(url.path, forType: .string)
                return pasteboardItem

            case .text(let string):
                pasteboardItem.setString(string, forType: .string)
                return pasteboardItem

            case .link(let url):
                pasteboardItem.setString(url.absoluteString, forType: .URL)
                pasteboardItem.setString(url.absoluteString, forType: .string)
                return pasteboardItem
            }
        }
        
        // MARK: - NSDraggingSource
        
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            // When copyOnDrag is enabled, only allow copy operations
            if Defaults[.copyOnDrag] {
                return [.copy]
            }
            
            switch context {
            case .outsideApplication:
                return [.copy, .move]
            case .withinApplication:
                return [.copy, .move, .generic]
            @unknown default:
                return [.copy]
            }
        }
        
        func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
            ShelfSelectionModel.shared.beginDrag()
        }
        
        
        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            ShelfSelectionModel.shared.endDrag()

            // Stop accessing security-scoped resources after drag completes
            for url in draggedURLs {
                url.stopAccessingSecurityScopedResource()
                NSLog("🔐 Stopped security-scoped access after drag: \(url.path)")
            }
            draggedURLs.removeAll()

            // Auto-remove items from shelf if enabled and drag succeeded
            if Defaults[.autoRemoveShelfItems] && !operation.isEmpty {
                for item in draggedItems {
                    ShelfStateViewModel.shared.remove(item)
                }
            }
            draggedItems.removeAll()
        }
        
        func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
            return false
        }
    }
}
