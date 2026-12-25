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
    @Environment(\.colorScheme) private var colorScheme
    @StateObject var tvm = ShelfStateViewModel.shared
    @StateObject var selection = ShelfSelectionModel.shared
    @StateObject private var quickLookService = QuickLookService()
    @State private var isHoveringClearStaged = false
    @State private var isHoveringExpand = false
    @State private var isHoveringDeleteSelected = false
    @State private var depositReceipt: ShelfDepositEvent? = nil
    @State private var depositDismissTask: Task<Void, Never>? = nil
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
        case deposited(String)
    }

    /// One source of truth for the hint layer. An active hover/drag hit wins
    /// over the import that is still running, matching the stronger border.
    private var hint: ShelfHint? {
        if isReceivingDrop { return .receiving }
        if tvm.isLoading { return .loading }
        if let receipt = depositReceipt {
            if receipt.alreadyPresentOnly {
                return .deposited("已在暂存区 · \(receipt.primaryName)")
            }
            if receipt.addedCount > 1 {
                return .deposited("已存入 \(receipt.addedCount) 个文件")
            }
            return .deposited("已存入 · \(receipt.primaryName)")
        }
        if tvm.isEmpty { return .empty }
        return nil
    }

    private var hintAnimation: Animation? {
        reduceMotion ? nil : HarborMotion.snappy
    }

    private var hintTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94))
    }

    private var hintText: String {
        guard let hint else { return "拖入文件到这里" }
        switch hint {
        case .loading: return "正在加入…"
        case .receiving: return "松开即可加入"
        case .empty: return "拖入文件到这里"
        case .deposited(let label): return label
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

    private var isDepositedHint: Bool {
        if case .deposited = hint { return true }
        return false
    }

    private var emptyStateTint: Color {
        if isReceivingHint { return .primary }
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
            depositDismissTask?.cancel()
            depositDismissTask = nil
            depositReceipt = nil
            selection.endSweepSelection()
        }
        .onChange(of: tvm.items.map(\.id)) { _, _ in
            selection.ensureValidAnchor(in: tvm.items)
        }
        .onChange(of: tvm.lastDepositEvent) { _, event in
            guard let event else { return }
            depositDismissTask?.cancel()
            withAnimation(reduceMotion ? nil : HarborMotion.snappy) {
                depositReceipt = event
            }
            depositDismissTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.8))
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : HarborMotion.snappy) {
                    depositReceipt = nil
                }
            }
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
        ShelfTileSurface(targeted: isReceivingDrop, highlighted: tvm.isLoading || depositReceipt != nil)
            .animation(hintAnimation, value: isReceivingDrop)
            .animation(hintAnimation, value: tvm.isLoading)
            .animation(hintAnimation, value: depositReceipt != nil)
            .overlay {
                content
                    .padding(8)
            }
            .overlay(alignment: .topTrailing) {
                // 大屏展开态的头部控制已整合到顶部标题栏同一行，仅紧凑态保留右上浮层按钮
                if !vm.isShelfExpanded {
                    HStack(spacing: 5) {
                        if selection.selectedIDs.count > 1 {
                            compactSelectionBadge
                        }
                        if tvm.hasStagedItems && selection.selectedIDs.count <= 1 {
                            clearStagedButton
                        }
                        if !tvm.isEmpty {
                            expandShelfButton
                        }
                    }
                    .padding(.top, 5)
                    .padding(.trailing, 6)
                }
            }
            .overlay(alignment: .bottom) {
                hintPill
            }
            .contentShape(Rectangle())
            .onTapGesture { selection.clear() }
    }

    private var compactSelectionBadge: some View {
        HStack(spacing: 4) {
            Text("已选 \(selection.selectedIDs.count)")
                .harborFont(10, weight: .semibold)
                .foregroundStyle(.primary)
                .monospacedDigit()
            Button {
                let toDelete = selection.selectedItems(in: tvm.items)
                harborAnimate(HarborMotion.snappy) {
                    tvm.remove(toDelete)
                    selection.clear()
                }
            } label: {
                HarborIcon(systemName: "trash")
                    .harborFont(9.5, weight: .semibold)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("从文件架移除选中项")
        }
        .padding(.horizontal, 7)
        .frame(height: 22)
        .background {
            NotchControlSurface(shape: Capsule(), emphasized: true)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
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
                    } else if isDepositedHint {
                        ZStack {
                            Circle()
                                .fill(Color.primary)
                                .frame(width: 14, height: 14)
                            Image(systemName: "checkmark")
                                .font(.system(size: 7.5, weight: .bold))
                                .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                        }
                    } else {
                        HarborIcon(systemName: "plus.circle.fill")
                            .imageScale(.small)
                    }

                    if !vm.externalFileDragActive || isDepositedHint {
                        Text(hintText)
                            .harborFont(11, weight: .semibold, design: .rounded)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 210)
                    }
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background {
                    NotchControlSurface(shape: Capsule(), emphasized: true)
                }
                .shadow(color: .black.opacity(usesSharedGlassShell ? 0.18 : 0.10), radius: 5, y: 1.5)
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
                VStack(alignment: .leading, spacing: 6) {
                    expandedHeaderBar

                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVGrid(
                            columns: Array(repeating: GridItem(.flexible(minimum: 76, maximum: 112), spacing: 8), count: 4),
                            spacing: 8
                        ) {
                            ForEach(Array(tvm.sortedItems.enumerated()), id: \.element.id) { index, item in
                                ShelfItemView(item: item, fillsColumn: true)
                                    .environmentObject(quickLookService)
                                    .transition(.harborListRow(index: index))
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 4)
                        .harborAnimation(HarborMotion.snappy, value: tvm.items.count)
                        .background(HarborHideNativeScrollbars())
                    }
                    .scrollIndicators(.never)
                    .modifier(HarborTransientScrollbarModifier(axis: .vertical))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        // Most recently used first: the file you just opened is
                        // the one you are most likely to reach for again.
                        ForEach(Array(tvm.sortedItems.enumerated()), id: \.element.id) { index, item in
                            ShelfItemView(item: item, tileWidth: 90)
                                .environmentObject(quickLookService)
                                .transition(.harborListRow(index: index))
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .harborAnimation(HarborMotion.snappy, value: tvm.items.count)
                }
                .background(ShelfHorizontalWheelBridge())
                .reservesHorizontalNotchScrolling()
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
        }
        .harborAnimation(HarborMotion.settle, value: tvm.isEmpty)
        .onAppear {
            ShelfStateViewModel.shared.cleanupInvalidItems()
        }
    }

    private var expandedHeaderBar: some View {
        let allSelected = !tvm.items.isEmpty && selection.selectedIDs.count == tvm.items.count
        return HStack(spacing: 6) {
            HStack(spacing: 5) {
                HarborIcon(systemName: "tray.full")
                    .harborFont(11, weight: .semibold)
                    .foregroundStyle(.secondary)
                Text("暂存文件")
                    .harborFont(11.5, weight: .semibold)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize()
                Text("\(tvm.items.count)")
                    .harborFont(10, weight: .semibold, design: .rounded)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                    .fixedSize()
            }

            if selection.isSweepSelecting {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text("滑动多选 · \(selection.selectedIDs.count)")
                        .harborFont(10, weight: .semibold)
                        .monospacedDigit()
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Capsule().fill(Color.primary.opacity(0.14)))
                .fixedSize()
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            } else if selection.hasSelection {
                HStack(spacing: 4) {
                    Text("已选 \(selection.selectedIDs.count)")
                        .harborFont(10, weight: .semibold)
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.primary.opacity(0.12)))

                    Button {
                        harborAnimate(HarborMotion.quick) {
                            if allSelected {
                                selection.clear()
                            } else {
                                selection.selectAll(in: tvm.items)
                            }
                        }
                    } label: {
                        Text(allSelected ? "取消" : "全选")
                            .harborFont(10, weight: .medium)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                    }
                    .buttonStyle(.plain)

                    Button {
                        let toDelete = selection.selectedItems(in: tvm.items)
                        harborAnimate(HarborMotion.snappy) {
                            tvm.remove(toDelete)
                            selection.clear()
                        }
                    } label: {
                        HarborIcon(systemName: "trash")
                            .harborFont(10, weight: .medium)
                            .foregroundStyle(isHoveringDeleteSelected ? Color.red.opacity(0.92) : .secondary)
                            .frame(width: 22, height: 22)
                            .background(
                                Circle().fill(isHoveringDeleteSelected ? Color.red.opacity(0.16) : Color.primary.opacity(0.06))
                            )
                    }
                    .buttonStyle(.plain)
                    .onHover { isHoveringDeleteSelected = $0 }
                    .help("从文件架移除选中的 \(selection.selectedIDs.count) 项")
                }
                .fixedSize()
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            } else {
                Text("长按滑动多选")
                    .harborFont(10, weight: .regular)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .padding(.leading, 2)
            }

            Spacer(minLength: 4)

            if tvm.hasStagedItems && !selection.hasSelection {
                clearStagedButton
            }
            expandShelfButton
        }
        .padding(.horizontal, 4)
        .frame(height: 24)
        .animation(reduceMotion ? nil : HarborMotion.quick, value: selection.isSweepSelecting)
        .animation(reduceMotion ? nil : HarborMotion.quick, value: selection.selectedIDs.count)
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
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        shape
            .fill(
                LinearGradient(
                    stops: targeted
                        ? [
                            .init(color: Color.primary.opacity(0.16), location: 0),
                            .init(color: Color.primary.opacity(0.06), location: 1),
                        ]
                        : [
                            .init(color: Color.primary.opacity(highlighted ? 0.11 : 0.055), location: 0),
                            .init(color: Color.primary.opacity(highlighted ? 0.045 : 0.020), location: 0.48),
                            .init(color: Color.primary.opacity(isDark ? (highlighted ? 0.10 : 0.08) : (highlighted ? 0.06 : 0.035)), location: 1),
                        ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay {
                shape.strokeBorder(
                    targeted
                        ? LinearGradient(colors: [Color.primary.opacity(0.74), Color.primary.opacity(0.32)], startPoint: .top, endPoint: .bottom)
                        : LinearGradient(
                            stops: [
                                .init(color: Color.primary.opacity(highlighted ? 0.42 : 0.20), location: 0),
                                .init(color: Color.primary.opacity(0.06), location: 0.46),
                                .init(color: Color.primary.opacity(highlighted ? 0.24 : 0.10), location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                    lineWidth: targeted ? 1.4 : (highlighted ? 1.05 : 0.75)
                )
            }
    }
}

/// Translates vertical mouse-wheel scrolling over the compact horizontal shelf
/// into smooth horizontal scrolling so non-trackpad mice can browse shelved files.
struct ShelfHorizontalWheelBridge: NSViewRepresentable {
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
