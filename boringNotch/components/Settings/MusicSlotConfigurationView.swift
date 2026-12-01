//
//  MusicSlotConfigurationView.swift
//  boringNotch
//
//  Created by Alexander on 2025-11-17.
//

import Defaults
import SwiftUI

struct MusicSlotConfigurationView: View {
    @Default(.musicControlSlots) private var musicControlSlots
    @ObservedObject private var musicManager = MusicManager.shared
    @State private var targetedSlot: Int?
    @State private var trashTargeted = false

    private let fixedSlotCount: Int = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            slotConfigurationSection
        }
        .onAppear {
            ensureSlotCapacity(fixedSlotCount)
        }
    }

    private var previewSection: some View {
        HStack(spacing: 6) {
            ForEach(0..<fixedSlotCount, id: \.self) { index in
                let slot = slotValue(at: index)
                Group {
                    if slot == .none {
                        slotPreview(for: slot)
                            .frame(width: 40, height: 38)
                    } else {
                        slotPreview(for: slot)
                            .frame(width: 40, height: 38)
                            .draggable("slot:\(index)") {
                                slotPreview(for: slot)
                                    .frame(width: 40, height: 38)
                            }
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(targetedSlot == index ? 0.85 : 0),
                                      lineWidth: 1.5)
                }
                .dropDestination(for: String.self) { items, _ in
                    guard let raw = items.first else { return false }
                    processDropString(raw, toIndex: index)
                    return true
                } isTargeted: { targeted in
                    if targeted {
                        targetedSlot = index
                    } else if targetedSlot == index {
                        targetedSlot = nil
                    }
                }
            }
            Spacer(minLength: 4)
            Rectangle().fill(.primary.opacity(0.08)).frame(width: 1, height: 22)
            trashTarget
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background(.primary.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: HarborIOS.Radius.tile, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: HarborIOS.Radius.tile, style: .continuous)
                .strokeBorder(.primary.opacity(0.06))
        }
    }

    /// The drop-to-clear target lives inside the same card as the slots. As a
    /// separate taller column its caption ended up floating under the strip.
    private var trashTarget: some View {
        VStack(spacing: 3) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.primary.opacity(trashTargeted ? 0.11 : 0.06))
                    .frame(width: 34, height: 34)
                HarborIcon(systemName: "trash")
                    .harborFont(12, weight: .medium)
                    .foregroundStyle(.secondary)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .dropDestination(for: String.self) { items, _ in
                guard let raw = items.first else { return false }
                processDropOnTrash(raw)
                return true
            } isTargeted: { trashTargeted = $0 }
            Text("清空此位置")
                .harborFont(9, weight: .medium, relativeTo: .caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(width: 54)
    }

    private var slotConfigurationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The Form section header already says 媒体控制, so the block keeps
            // a single quiet caption row instead of a second headline.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("布局预览")
                    .harborFont(10.5, weight: .semibold, relativeTo: .caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Text("拖动排序，或从下方拖入")
                    .harborFont(9.5, weight: .regular, relativeTo: .caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            previewSection

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("将控件拖入任一位置")
                    .harborFont(9.5, weight: .regular, relativeTo: .caption2)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 6)
                Button("恢复默认布局") {
                    withAnimation { musicControlSlots = MusicControlButton.defaultLayout }
                }
                .buttonStyle(HarborSystemButtonStyle(.borderless))
                .harborFont(10, weight: .semibold, relativeTo: .caption)
                .foregroundStyle(.secondary)
            }
            .padding(.top, 2)

            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(MusicControlButton.pickerOptions, id: \.self) { control in
                        paletteTile(control)
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.never)
        }
    }

    private func paletteTile(_ control: MusicControlButton) -> some View {
        VStack(spacing: 5) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.primary.opacity(0.05))
                    .frame(width: 36, height: 36)
                if control != .none {
                    HarborIcon(systemName: control.iconName)
                        .harborFont(control.prefersLargeScale ? 15 : 13, weight: .medium)
                        .foregroundStyle(.primary)
                        .frame(width: 26, height: 26)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .harborControlIconHover(illuminates: true)
            .draggable("control:\(control.rawValue)") {
                HarborIcon(systemName: control.iconName)
                    .harborFont(control.prefersLargeScale ? 15 : 13, weight: .medium)
                    .foregroundStyle(.primary)
                    .frame(width: 26, height: 26)
                    .padding(6)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .onTapGesture {
                if let idx = musicControlSlots.firstIndex(of: .none) {
                    updateSlot(control, at: idx)
                } else {
                    withAnimation { updateSlot(control, at: 0) }
                }
            }
            Text(LocalizedStringKey(control.label))
                .harborFont(9, weight: .medium, relativeTo: .caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(width: 56)
        }
    }

    private func slotPreview(for slot: MusicControlButton) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.primary.opacity(0.07))
                .frame(width: 40, height: 38)

            if slot != .none {
                HarborIcon(systemName: slot.iconName)
                    .harborFont(slot.prefersLargeScale ? 16 : 13, weight: .medium)
                    .foregroundStyle(previewIconColor(for: slot))
                    .frame(width: 26, height: 26)
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .foregroundStyle(Color.secondary.opacity(0.3))
                    .frame(width: 28, height: 26)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 8))
    }

    private func previewIconColor(for slot: MusicControlButton) -> Color {
        switch slot {
        // Light appearance has a near-white card under the glyph, so the
        // resting ink has to follow the label colour instead of staying white.
        case .shuffle:
            return musicManager.isShuffled ? .red : .primary
        case .repeatMode:
            return musicManager.repeatMode != .off ? .red : .primary
        case .favorite:
            return musicManager.isFavoriteTrack ? .red : .primary
        case .playPause:
            return .primary
        default:
            return .primary
        }
    }

    private func ensureSlotCapacity(_ target: Int) {
        guard target > musicControlSlots.count else { return }
        let missing = target - musicControlSlots.count
        musicControlSlots.append(contentsOf: Array(repeating: .none, count: missing))
    }

    private func slotBinding(for index: Int) -> Binding<MusicControlButton> {
        Binding(
            get: { slotValue(at: index) },
            set: { newValue in updateSlot(newValue, at: index) }
        )
    }

    private func slotValue(at index: Int) -> MusicControlButton {
        guard musicControlSlots.indices.contains(index) else { return .none }
        return musicControlSlots[index]
    }
    private func processDropOnTrash(_ raw: String) {
        guard raw.hasPrefix("slot:") else { return }
        let from = Int(raw.replacingOccurrences(of: "slot:", with: "")) ?? -1
        guard from >= 0, from < fixedSlotCount else { return }
        var slots = musicControlSlots
        guard slots.indices.contains(from) else { return }
        slots[from] = .none
        withAnimation(HarborMotion.quick) { musicControlSlots = slots }
    }

    private func processDropString(_ raw: String, toIndex: Int) {
        guard toIndex >= 0, toIndex < fixedSlotCount else { return }
        if raw.hasPrefix("slot:") {
            let from = Int(raw.replacingOccurrences(of: "slot:", with: "")) ?? -1
            guard from >= 0, from < fixedSlotCount else { return }
            var slots = musicControlSlots
            guard slots.indices.contains(from), slots.indices.contains(toIndex) else { return }
            guard from != toIndex else { return }
            slots.swapAt(from, toIndex)
            withAnimation(HarborMotion.quick) { musicControlSlots = slots }
        } else if raw.hasPrefix("control:") {
            let val = raw.replacingOccurrences(of: "control:", with: "")
            guard let control = MusicControlButton(rawValue: val) else { return }
            var slots = musicControlSlots
            // A control occupies a single slot: move it instead of duplicating.
            if let existing = slots.firstIndex(of: control), existing != toIndex {
                slots[existing] = .none
            }
            while slots.count <= toIndex { slots.append(.none) }
            slots[toIndex] = control
            withAnimation(HarborMotion.quick) { musicControlSlots = slots }
        }
    }

    private func updateSlot(_ value: MusicControlButton, at index: Int) {
        var slots = musicControlSlots
        if index >= slots.count {
            slots.append(contentsOf: Array(repeating: .none, count: index - slots.count + 1))
        }
        slots[index] = value
        musicControlSlots = slots
    }
}
