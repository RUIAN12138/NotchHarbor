//
//  InlineHUDs.swift
//  boringNotch
//
//  Created by Richard Kunkli on 14/09/2024.
//

import SwiftUI

struct InlineHUD: View {
    @EnvironmentObject var vm: BoringViewModel
    @Binding var type: SneakContentType
    @Binding var value: CGFloat
    @Binding var icon: String
    @Binding var hoverAnimation: Bool
    @Binding var gestureProgress: CGFloat
    var body: some View {
        HStack {
            HStack(spacing: 5) {
                Group {
                    switch (type) {
                        case .volume:
                            if icon.isEmpty {
                                HarborIcon(systemName: SpeakerSymbol(value))
                                    .contentTransition(.interpolate)
                                    .symbolVariant(value > 0 ? .none : .slash)
                                    .frame(width: 20, height: 15, alignment: .leading)
                            } else {
                                HarborIcon(systemName: icon)
                                    .contentTransition(.interpolate)
                                    .opacity(value.isZero ? 0.6 : 1)
                                    .scaleEffect(value.isZero ? 0.85 : 1)
                                    .frame(width: 20, height: 15, alignment: .leading)
                            }
                        case .brightness:
                            HarborIcon(systemName: BrightnessSymbol(value))
                                .contentTransition(.interpolate)
                                .frame(width: 20, height: 15, alignment: .center)
                        case .backlight:
                            HarborIcon(systemName: value > 0.5 ? "light.max" : "light.min")
                                .contentTransition(.interpolate)
                                .frame(width: 20, height: 15, alignment: .center)
                        case .mic:
                            HarborIcon(systemName: "mic")
                                .symbolRenderingMode(.hierarchical)
                                .symbolVariant(value > 0 ? .none : .slash)
                                .contentTransition(.interpolate)
                                .frame(width: 20, height: 15, alignment: .center)
                        default:
                            EmptyView()
                    }
                }
                .onTapGesture { if type == .volume { VolumeManager.shared.toggleMuteAction() } }
                .foregroundStyle(.white)
                .symbolVariant(.fill)
                
                Text(Type2Name(type))
                    .harborFont(12.5, weight: .semibold)
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .allowsTightening(true)
                    .contentTransition(.opacity)
            }
            .frame(width: 100 - (hoverAnimation ? 0 : 12) + gestureProgress / 2, height: vm.notchSize.height - (hoverAnimation ? 0 : 12), alignment: .leading)
            
            Rectangle()
                .fill(.black)
                .frame(width: vm.closedNotchSize.width - 20)
            
            HStack {
                if (type == .mic) {
                    Text(value.isZero ? "已静音" : "已开启")
                        .harborFont(11.5, weight: .semibold)
                        .foregroundStyle(value.isZero ? Color.red.opacity(0.88) : Color.white.opacity(0.84))
                        .lineLimit(1)
                        .allowsTightening(true)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .contentTransition(.opacity)
                } else {
                    let clamped = value.isFinite ? max(0, min(value, 1)) : 0
                    let percent = Int((clamped * 100).rounded())
                    HStack(spacing: 6) {
                        DraggableProgressBar(value: $value, controlLabel: type.hudControlLabel, onChange: { v in
                            if type == .volume {
                                VolumeManager.shared.setAbsolute(Float32(v))
                            } else if type == .brightness {
                                BrightnessManager.shared.setAbsolute(value: Float32(v))
                            } else if type == .backlight {
                                KeyboardBacklightManager.shared.setAbsolute(value: Float32(v))
                            }
                        })
                        if type == .volume && clamped.isZero {
                            Text("静音")
                                .harborFont(10.5, weight: .semibold)
                                .foregroundStyle(.white.opacity(0.58))
                                .lineLimit(1)
                                .allowsTightening(true)
                        } else {
                            Text("\(percent)%")
                                .harborFont(10.5, weight: .semibold)
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.76))
                                .frame(minWidth: 28, alignment: .trailing)
                                .contentTransition(.numericText())
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(.trailing, 4)
            .frame(width: max(0, 100 - (hoverAnimation ? 0 : 12) + gestureProgress / 2), height: max(0, vm.closedNotchSize.height - (hoverAnimation ? 0 : 12)), alignment: .center)
        }
        .background(HUDVolumeScrollArea(enabled: type == .volume))
        .frame(height: max(0, vm.closedNotchSize.height + (hoverAnimation ? 8 : 0)), alignment: .center)
    }
    
    func SpeakerSymbol(_ value: CGFloat) -> String {
        switch(value) {
            case 0:
                return "speaker"
            case 0...0.3:
                return "speaker.wave.1"
            case 0.3...0.8:
                return "speaker.wave.2"
            case 0.8...1:
                return "speaker.wave.3"
            default:
                return "speaker.wave.2"
        }
    }
    
    func BrightnessSymbol(_ value: CGFloat) -> String {
        switch(value) {
            case 0...0.6:
                return "sun.min"
            case 0.6...1:
                return "sun.max"
            default:
                return "sun.min"
        }
    }
    
    func Type2Name(_ type: SneakContentType) -> String {
        switch(type) {
            case .volume:
                return "音量"
            case .brightness:
                return "亮度"
            case .backlight:
                return "键盘灯"
            case .mic:
                return "麦克风"
            default:
                return ""
        }
    }
}

#Preview {
    InlineHUD(type: .constant(.brightness), value: .constant(0.4), icon: .constant(""), hoverAnimation: .constant(false), gestureProgress: .constant(0))
        .padding(.horizontal, 8)
        .background(Color.black)
        .padding()
        .environmentObject(BoringViewModel())
}
