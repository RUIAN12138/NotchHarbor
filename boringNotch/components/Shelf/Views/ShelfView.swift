//
//  ShelfItemView.swift
//  boringNotch
//
//  Created by Alexander on 2025-09-24.
//

import SwiftUI
import AppKit

struct ShelfView: View {
    @EnvironmentObject var vm: BoringViewModel
    @Environment(\.usesSharedGlassShell) private var usesSharedGlassShell
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject var tvm = ShelfStateViewModel.shared
    @StateObject var selection = ShelfSelectionModel.shared
    @StateObject private var quickLookService = QuickLookService()
    @State private var isHoveringClearStaged = false
    @State private var isHoveringExpand = false
    private let spacing: CGFloat = 8

    private var isPanelTargeted: Bool {
        vm.dragDetectorTargeting || vm.windowDropTargeting || vm.generalDropTargeting
    }

    /// An internal item drag is rejected by `handleDrop`, so it must not read as
    /// a file-receiving hit.
    private var isReceivingDrop: Bool {
        isPanelTargeted && !vm.dropZoneTargeting && !selection.isDragging
    }

    private enum ShelfHint: Equatable {
        case empty
        case receiving
        case loading
    }

    /// One source of truth for the hint layer. An active hover/drag hit wins
    /// over the import that is still running, matching the stronger border.
    private var hint: ShelfHint? {
        if isReceivingDrop { return .receiving }
        if tvm.isLoading { return .loading }
        if tvm.isEmpty { return .empty }
        return nil
    }

    private var hintAnimation: Animation? {
        reduceMotion ? nil : HarborMotion.snappy
    }

    private var hintTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96))
    }

    private var hintText: String {
        guard let hint else { return "拖入文件到这里" }
        switch hint {
        case .loading: return "正在加入…"
        case .receiving: return "松开即可加入"
        case .empty: return "拖入文件到这里"
        }
    }

    private var isLoadingHint: Bool {
        guard let hint else { return false }
        return hint == .loading
    }

    private var isReceivingHint: Bool {
        guard let hint else { return false }
        return hint == .receiving
    }

    private var emptyStateTint: Color {
        if isReceivingHint { return .accentColor }
        return usesSharedGlassShell ? Color.primary.opacity(0.85) : Color.secondary
    }

    var body: some View {
        GeometryReader { layout in
            let regions = ShelfDropLayout(size: layout.size)
            if vm.isShelfExpanded {
                panel
                    .padding(ShelfDropLayout.tileInset)
                    .frame(width: layout.size.width, height: layout.size.height)
                    .contentShape(Rectangle())
                    .onDrop(of: GeneralDropTargetDelegate.types,
                            delegate: GeneralDropTargetDelegate(isTargeted: $vm.dragDetectorTargeting,
                                enabled: !selection.isDragging, receive: handleDrop))
            } else {
                HStack(spacing: 5) {
                    FileShareView()
                        .padding(ShelfDropLayout.tileInset)
                        .frame(width: regions.shareSize, height: regions.shelf.height)
                    panel
                        .padding(ShelfDropLayout.tileInset)
                        .frame(width: regions.shelf.width, height: regions.shelf.height)
                        .contentShape(Rectangle())
                        .onDrop(of: GeneralDropTargetDelegate.types,
                                delegate: GeneralDropTargetDelegate(isTargeted: $vm.dragDetectorTargeting,
                                    enabled: !selection.isDragging, receive: handleDrop))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .animation(reduceMotion ? nil : NotchPanelMotion.spring(reduceMotion: false), value: vm.isShelfExpanded)
        .onDisappear {
            vm.dragDetectorTargeting = false
            vm.isShelfExpanded = false
        }
        // Bind Quick Look to shelf selection
        .onChange(of: selection.selectedIDs) {
            updateQuickLookSelection()
        }
        .quickLookPresenter(using: quickLookService)
    }
    
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !selection.isDragging, !providers.isEmpty else { return false }
        vm.dropEvent = true
        ShelfStateViewModel.shared.load(providers)
        return true
    }
    
    private func updateQuickLookSelection() {
        guard quickLookService.isQuickLookOpen && !selection.selectedIDs.isEmpty else { return }
        
        let selectedItems = selection.selectedItems(in: tvm.items)
        let urls: [URL] = selectedItems.compactMap { item in
            if let fileURL = item.fileURL {
                return fileURL
            }
            if case .link(let url) = item.kind {
                return url
            }
            return nil
        }
        
        if !urls.isEmpty {
            quickLookService.updateSelection(urls: urls)
        }
    }

    var panel: some View {
        ShelfTileSurface(targeted: isReceivingDrop, highlighted: tvm.isLoading)
            .animation(hintAnimation, value: isReceivingDrop)
            .animation(hintAnimation, value: tvm.isLoading)
            .overlay {
                content
                    .padding(8)
            }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 5) {
                    if tvm.hasStagedItems {
                        clearStagedButton
                    }
                    if !tvm.isEmpty || vm.isShelfExpanded {
                        expandShelfButton
                    }
                }
                .padding(.top, 5)
                .padding(.trailing, 6)
            }
            .overlay(alignment: .bottom) {
                hintPill
            }
            .contentShape(Rectangle())
            .onTapGesture { selection.clear() }
    }

    /// A light hint inside the existing glass boundary. It never intercepts
    /// drags, scrolls, taps or drops intended for the shelf content.
    private var hintPill: some View {
        ZStack {
            if !tvm.isEmpty, let hint, hint != .empty {
                HStack(spacing: 6) {
                    if isLoadingHint {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        HarborIcon(systemName: "plus.circle.fill")
                            .imageScale(.small)
                    }

                    if !vm.externalFileDragActive {
                        Text(hintText)
                            .harborFont(11, weight: .medium, design: .rounded)
                    }
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background {
                    NotchControlSurface(shape: Capsule(), emphasized: true)
                }
                .shadow(color: .black.opacity(usesSharedGlassShell ? 0.18 : 0), radius: 4, y: 1)
                .padding(8)
                .transition(hintTransition)
            }
        }
        .animation(hintAnimation, value: hint)
        .allowsHitTesting(false)
    }

    var content: some View {
        Group {
            if tvm.isEmpty {
                emptyState
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            } else if vm.isShelfExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        HarborIcon(systemName: "tray.full")
                            .harborFont(11, weight: .semibold)
                            .foregroundStyle(.secondary)
                        Text("暂存文件（\(tvm.items.count)）")
                            .harborFont(11.5, weight: .semibold)
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(.trailing, tvm.hasStagedItems ? 52 : 26)

                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84, maximum: 100), spacing: 10)], spacing: 10) {
                            ForEach(Array(tvm.sortedItems.enumerated()), id: \.element.id) { index, item in
                                ShelfItemView(item: item)
                                    .environmentObject(quickLookService)
                                    .transition(.harborListRow(index: index))
                            }
                        }
                        .padding(.vertical, 4)
                        .harborAnimation(HarborMotion.snappy, value: tvm.items.count)
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: spacing) {
                        // Most recently used first: the file you just opened is
                        // the one you are most likely to reach for again.
                        ForEach(Array(tvm.sortedItems.enumerated()), id: \.element.id) { index, item in
                            ShelfItemView(item: item)
                                .environmentObject(quickLookService)
                                .transition(.harborListRow(index: index))
                        }
                    }
                    .harborAnimation(HarborMotion.snappy, value: tvm.items.count)
                }
                .background(ShelfHorizontalWheelBridge())
                .reservesHorizontalNotchScrolling()
                .padding(-spacing)
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
        }
        .harborAnimation(HarborMotion.settle, value: tvm.isEmpty)
        .onAppear {
            ShelfStateViewModel.shared.cleanupInvalidItems()
        }
    }

    private var expandShelfButton: some View {
        Button {
            withAnimation(reduceMotion ? nil : NotchPanelMotion.spring(reduceMotion: false)) {
                vm.isShelfExpanded.toggle()
            }
        } label: {
            HarborIcon(systemName: vm.isShelfExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .harborFont(10, weight: .medium)
                .foregroundStyle(isHoveringExpand ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .background {
                    NotchControlSurface(shape: Circle(), isHovered: isHoveringExpand)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHoveringExpand = $0 }
        .help(vm.isShelfExpanded ? "收起暂存区" : "展开大屏暂存区")
        .accessibilityLabel(vm.isShelfExpanded ? "收起暂存区" : "展开大屏暂存区")
    }

    /// One tap removes every file the clipboard watcher staged on its own.
    /// Items dropped here by hand are untouched, so this can never delete
    /// something the user deliberately put on the shelf. It sits in the box's
    /// top-right corner as a bare round control, matching the glyph-only
    /// buttons used elsewhere in the shelf rather than adding a second label.
    private var clearStagedButton: some View {
        Button {
            harborAnimate(HarborMotion.snappy) {
                ShelfStateViewModel.shared.clearStaged()
            }
        } label: {
            HarborIcon(systemName: "trash")
                .harborFont(10, weight: .medium)
                .foregroundStyle(isHoveringClearStaged ? Color.red.opacity(0.92) : Color.primary.opacity(0.76))
                .frame(width: 22, height: 22)
                .background {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: isHoveringClearStaged
                                    ? [Color.red.opacity(0.22), Color.red.opacity(0.10)]
                                    : [.white.opacity(0.12), .black.opacity(0.22)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .overlay(
                            Circle().strokeBorder(
                                LinearGradient(
                                    colors: isHoveringClearStaged
                                        ? [Color.red.opacity(0.45), Color.red.opacity(0.16)]
                                        : [.white.opacity(0.30), .white.opacity(0.06)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.75
                            )
                        )
                }
                .scaleEffect(isHoveringClearStaged && !reduceMotion ? 1.06 : 1.0)
                .contentShape(Circle())
        }
        .buttonStyle(NotchControlStyle())
        .onHover { hovering in
            harborAnimate(HarborMotion.snappy) {
                isHoveringClearStaged = hovering
            }
        }
        .help("清除自动暂留的文件，手动拖入的会保留")
        .accessibilityLabel("清除暂留文件")
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 6) {
            if isLoadingHint {
                ProgressView()
                    .controlSize(.small)
                    .frame(height: 20)
            } else {
                HarborIcon(systemName: isReceivingHint ? "arrow.down.doc.fill" : "tray.and.arrow.down")
                    .harborFont(19, weight: .medium)
                    .contentTransition(.symbolEffect(.replace))
                    .scaleEffect(isReceivingHint && !reduceMotion ? 1.1 : 1.0)
                    .animation(hintAnimation, value: isReceivingHint)
            }

            if !vm.externalFileDragActive {
                Text(hintText)
                    .harborFont(12, weight: .semibold)
                    .contentTransition(.numericText())
                if hint == .empty {
                    Text("任意文件、链接或文字")
                        .harborFont(10)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .foregroundStyle(emptyStateTint)
        .sharedGlassForeground()
    }
}


// Matching liquid-glass surfaces for the storage and direct-sharing targets.
struct ShelfTileSurface: View {
    let targeted: Bool
    let highlighted: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        shape
            .fill(
                LinearGradient(
                    stops: targeted
                        ? [
                            .init(color: Color.accentColor.opacity(0.22), location: 0),
                            .init(color: Color.accentColor.opacity(0.09), location: 1),
                        ]
                        : [
                            .init(color: Color.white.opacity(highlighted ? 0.11 : 0.065), location: 0),
                            .init(color: Color.white.opacity(highlighted ? 0.045 : 0.022), location: 0.45),
                            .init(color: Color.black.opacity(highlighted ? 0.14 : 0.18), location: 1),
                        ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay {
                shape.strokeBorder(
                    targeted
                        ? LinearGradient(colors: [Color.accentColor.opacity(0.88), Color.accentColor.opacity(0.45)], startPoint: .top, endPoint: .bottom)
                        : LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(highlighted ? 0.34 : 0.24), location: 0),
                                .init(color: Color.white.opacity(0.06), location: 0.46),
                                .init(color: Color.white.opacity(0.12), location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                    lineWidth: targeted ? 1.5 : 0.8
                )
            }
    }
}

/// Translates vertical mouse-wheel scrolling over the compact horizontal shelf
/// into smooth horizontal scrolling so non-trackpad mice can browse shelved files.
private struct ShelfHorizontalWheelBridge: NSViewRepresentable {
    func makeNSView(context: Context) -> WheelView { WheelView() }
    func updateNSView(_ nsView: WheelView, context: Context) {}
    static func dismantleNSView(_ nsView: WheelView, coordinator: ()) { nsView.stop() }

    final class WheelView: NSView {
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                let point = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.width > 1, self.bounds.height > 1, self.bounds.contains(point) else { return event }
                guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), abs(event.scrollingDeltaY) > 0.01 else {
                    return event
                }
                guard let scrollView = self.findScrollView() else { return event }
                let docWidth = scrollView.documentView?.bounds.width ?? 0
                let clipWidth = scrollView.contentView.bounds.width
                let maxX = max(0, docWidth - clipWidth)
                guard maxX > 1 else { return event }

                let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 28.0
                let delta = -event.scrollingDeltaY * multiplier
                let currentOrigin = scrollView.contentView.bounds.origin
                let nextX = min(maxX, max(0, currentOrigin.x + delta))
                guard abs(nextX - currentOrigin.x) > 0.1 else { return nil }
                scrollView.contentView.scroll(to: NSPoint(x: nextX, y: currentOrigin.y))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                return nil
            }
        }

        private func findScrollView() -> NSScrollView? {
            var cursor: NSView? = superview
            while let view = cursor {
                if let sv = view as? NSScrollView { return sv }
                if let hit = firstScrollView(in: view) { return hit }
                cursor = view.superview
            }
            return nil
        }

        private func firstScrollView(in root: NSView) -> NSScrollView? {
            for sub in root.subviews {
                if let sv = sub as? NSScrollView { return sv }
                if let nested = firstScrollView(in: sub) { return nested }
            }
            return nil
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
