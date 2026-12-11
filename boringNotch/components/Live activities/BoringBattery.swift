import SwiftUI
import Defaults

/// A view that displays the battery status with an icon and charging indicator.
struct BatteryView: View {
    @Default(.showPowerStatusIcons) private var showPowerStatusIcons

    var levelBattery: Float
    var isPluggedIn: Bool
    var isCharging: Bool
    var isInLowPowerMode: Bool
    var batteryWidth: CGFloat = 26
    var isForNotification: Bool

    var icon: String = "battery.0"

    /// Determines the icon to display when charging.
    var iconStatus: String {
        if isCharging {
            return "bolt"
        }
        else if isPluggedIn {
            return "plug"
        }
        else {
            return ""
        }
    }

    /// Determines the color of the battery based on its status.
    var batteryColor: Color {
        if isInLowPowerMode {
            return .yellow
        } else if levelBattery <= 20 && !isCharging && !isPluggedIn {
            return .red
        } else if isCharging || isPluggedIn || levelBattery == 100 {
            return .green
        } else {
            return .primary
        }
    }

    var body: some View {
        ZStack(alignment: .leading) {

            Image(systemName: icon)
                .resizable()
                .fontWeight(.thin)
                .aspectRatio(contentMode: .fit)
                .foregroundColor(.primary.opacity(0.5))
                .frame(
                    width: batteryWidth + 1
                )

            let clampedLevel = max(0, min(100, CGFloat(levelBattery.isFinite ? levelBattery : 0)))
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [batteryColor, batteryColor.opacity(0.82)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(
                    width: (clampedLevel / 100) * max(0, batteryWidth - 6),
                    height: batteryWidth * 0.30
                )
                .padding(.leading, 2)
                .animation(.smooth(duration: 0.24), value: clampedLevel)

            if iconStatus != "" && (isForNotification || showPowerStatusIcons) {
                ZStack {
                    Image(iconStatus)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .foregroundColor(.primary)
                        .frame(
                            width: batteryWidth * 0.55,
                            height: batteryWidth * 0.55
                        )
                }
                .frame(width: batteryWidth, height: batteryWidth * 0.58)
            }
        }
        .harborIconMotion("battery")
    }
}

struct ScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HarborPressEnvelope(pressed: configuration.isPressed) {
            configuration.label
                .harborButtonMotion(pressed: configuration.isPressed, pressedScale: 0.95)
        }
    }
}

/// A view that displays detailed battery information and settings.
struct BatteryMenuView: View {
    
    var isPluggedIn: Bool
    var isCharging: Bool
    var levelBattery: Float
    var maxCapacity: Float
    var timeToFullCharge: Int
    var isInLowPowerMode: Bool
    var onDismiss: () -> Void
    var compact = false

    @Environment(\.openURL) private var openURL

    var body: some View {
        if compact { compactBody } else { regularBody }
    }

    /// The notch's version: three short rows, values right-aligned, nothing
    /// repeated. Sentences belong in the wide window, not in a 180 pt popover.
    private var compactBody: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("电池").harborFont(11, weight: .semibold)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Text("\(Int(levelBattery))%")
                    .harborFont(15, weight: .semibold)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(.snappy(duration: 0.20, extraBounce: 0), value: levelBattery)
            }
            VStack(alignment: .leading, spacing: HarborMetrics.Space.tight) {
                detailRow("最大容量", value: "\(Int(maxCapacity))%")
                if isCharging {
                    detailRow("充电中", value: timeToFullCharge > 0 ? "\(timeToFullCharge) 分钟充满" : nil,
                              symbol: "bolt.fill")
                } else if isPluggedIn {
                    detailRow("已接电源", value: levelBattery >= 80 ? "充电暂停" : nil,
                              symbol: "powerplug.fill")
                }
                if isInLowPowerMode {
                    detailRow("低电量模式", value: nil, symbol: "bolt.circle")
                }
            }
            Divider().opacity(0.22)
            Button(action: openBatteryPreferences) {
                HarborLabel("电池设置", systemImage: "gearshape")
                    .harborFont(11.5, weight: .medium)
            }
            .buttonStyle(NotchControlStyle())
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(11)
        .frame(width: 186, alignment: .leading)
        .foregroundStyle(.primary)
        .harborPopoverChrome(fillsSurface: true)
    }

    private func detailRow(_ title: String, value: String?, symbol: String? = nil) -> some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Text(title)
                .harborFont(11.5, weight: .regular)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            if let value {
                Text(value)
                    .harborFont(11.5, weight: .medium)
                    .monospacedDigit()
            }
        }
    }

    private var regularBody: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 16) {

            HStack {
                Text("Battery Status")
                    .font(.headline)
                    .fontWeight(.semibold)
                Spacer()
                Text("\(Int(levelBattery))%")
                    .font(.headline)
                    .fontWeight(.semibold)
            }
            
            VStack(alignment: .leading, spacing: 8) {
                Text("Max Capacity: \(Int(maxCapacity))%")
                    .font(.subheadline)
                    .fontWeight(.regular)
                if isInLowPowerMode {
                    HarborLabel("Low Power Mode", systemImage: "bolt.circle")
                        .font(.subheadline)
                        .fontWeight(.regular)
                }
                if isCharging {
                    HarborLabel("Charging", systemImage: "bolt.fill")
                        .font(.subheadline)
                        .fontWeight(.regular)
                }
                if isPluggedIn {
                    HarborLabel("Plugged In", systemImage: "powerplug.fill")
                        .font(.subheadline)
                        .fontWeight(.regular)
                }
                if timeToFullCharge > 0 {
                    HarborLabel("Time to Full Charge: \(timeToFullCharge) min", systemImage: "clock")
                        .font(.subheadline)
                        .fontWeight(.regular)
                }
                if !isCharging && isPluggedIn && levelBattery >= 80 {
                    HarborLabel("Charging on Hold: Desktop Mode", systemImage: "desktopcomputer")
                        .font(.subheadline)
                        .fontWeight(.regular)
                }
                    
            }
            .padding(.vertical, compact ? 0 : 8)

            Divider().background(Color.primary)

            Button(action: openBatteryPreferences) {
                HarborLabel("Battery Settings", systemImage: "gearshape")
                    .fontWeight(.regular)
            }
            .frame(maxWidth: .infinity)
            .buttonStyle(NotchControlStyle())
            .padding(.vertical, compact ? 2 : 8)
        }
        .padding(compact ? 0 : 16)
        .frame(width: compact ? 182 : 280)
        .foregroundColor(.primary)
        .harborPopoverChrome(fillsSurface: !compact)
    }

    private func openBatteryPreferences() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.battery") {
            openURL(url)
            onDismiss()
        }
    }
}

/// A view that displays the battery status and allows interaction to show detailed information.
struct BoringBatteryView: View {
    @Default(.showBatteryPercentage) private var showBatteryPercentage
    
    @State var batteryWidth: CGFloat = 26
    var isCharging: Bool = false
    var isInLowPowerMode: Bool = false
    var isPluggedIn: Bool = false
    var levelBattery: Float = 0
    var maxCapacity: Float = 0
    var timeToFullCharge: Int = 0
    @State var isForNotification: Bool = false
    var compact: Bool = false
    
    @State private var showPopupMenu: Bool = false
    @State private var isPressed: Bool = false
    @State private var isHoveringButton: Bool = false
    @State private var isHoveringPopover: Bool = false
    @State private var hideTask: Task<Void, Never>? = nil

    @EnvironmentObject var vm: BoringViewModel

    var body: some View {
        Button(action: {
            harborAnimate(HarborMotion.snappy) { showPopupMenu.toggle() }
        }) {
            HStack(spacing: compact ? 4 : 7) {
                if showBatteryPercentage {
                    Text("\(Int32(levelBattery))%")
                        .font(compact ? .system(size: 9, weight: .medium) : .callout)
                        .lineLimit(1)
                        .monospacedDigit()
                        // One digit ticks over every percent; without a rolling
                        // transition the number snaps while the glyph beside it
                        // is animating, which reads as a redraw glitch.
                        .contentTransition(.numericText())
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.primary)
                }
                BatteryView(
                    levelBattery: levelBattery,
                    isPluggedIn: isPluggedIn,
                    isCharging: isCharging,
                    isInLowPowerMode: isInLowPowerMode,
                    batteryWidth: batteryWidth,
                    isForNotification: isForNotification
                )
                .frame(height: compact ? 16 : nil)
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(height: compact ? 26 : nil)
            .harborAnimation(HarborMotion.snappy, value: Int32(levelBattery))
        }
        .buttonStyle(ScaleButtonStyle())
        .popover(
            isPresented: $showPopupMenu,
            arrowEdge: .bottom) {
            BatteryMenuView(
                isPluggedIn: isPluggedIn,
                isCharging: isCharging,
                levelBattery: levelBattery,
                maxCapacity: maxCapacity,
                timeToFullCharge: timeToFullCharge,
                isInLowPowerMode: isInLowPowerMode,
                onDismiss: { 
                    showPopupMenu = false
                }
            )
            .onHover { hovering in
                isHoveringPopover = hovering
                if hovering {
                    hideTask?.cancel()
                    hideTask = nil
                } else {
                    scheduleHideIfNeeded()
                }
            }
        }
        .onChange(of: showPopupMenu) {
            vm.isBatteryPopoverActive = showPopupMenu
        }
        .onDisappear {
            hideTask?.cancel()
            hideTask = nil
        }
    }

    private func scheduleHideIfNeeded() {
        if isHoveringButton || isHoveringPopover { return }
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await MainActor.run { withAnimation { showPopupMenu = false } }
        }
    }
}

#Preview {
    BoringBatteryView(
        batteryWidth: 30,
        isCharging: false,
        isInLowPowerMode: false,
        isPluggedIn: true,
        levelBattery: 80,
        maxCapacity: 100,
        timeToFullCharge: 10,
        isForNotification: false
    ).frame(width: 200, height: 200)
}
