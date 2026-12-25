import Cocoa
import Combine
import Defaults
import Foundation
import IOKit.ps
import SwiftUI

/// A view model that manages and monitors the battery status of the device
@MainActor
final class BatteryStatusViewModel: ObservableObject {

    @ObservedObject var coordinator = BoringViewCoordinator.shared

    @Published private(set) var levelBattery: Float = 0.0
    @Published private(set) var maxCapacity: Float = 0.0
    @Published private(set) var isPluggedIn: Bool = false
    @Published private(set) var isCharging: Bool = false
    @Published private(set) var isInLowPowerMode: Bool = false
    @Published private(set) var isInitial: Bool = false
    @Published private(set) var timeToFullCharge: Int = 0
    @Published private(set) var statusText: String = ""

    private let managerBattery = BatteryActivityManager.shared
    var validSnapshotPublisher: AnyPublisher<BatteryInfo, Never> {
        managerBattery.snapshotPublisher
    }
    private var batteryObservation: AnyCancellable?
    private var lastValidSnapshot: BatteryInfo?

    static let shared = BatteryStatusViewModel()

    private init() {
        managerBattery.initializeBatteryInfo()
        batteryObservation = managerBattery.snapshotPublisher.sink { [weak self] info in
            self?.updateBatteryInfo(info)
        }
    }

    /// Apply a whole sample before notifying any important change. The existing
    /// native island debounce now sees coherent fields from one main-actor turn.
    private func updateBatteryInfo(_ info: BatteryInfo) {
        let previous = lastValidSnapshot
        lastValidSnapshot = info

        let powerChanged = previous.map { $0.isPluggedIn != info.isPluggedIn } ?? false
        let chargingChanged = previous.map { $0.isCharging != info.isCharging } ?? false
        let modeChanged = previous.map { $0.isInLowPowerMode != info.isInLowPowerMode } ?? false
        withAnimation {
            if levelBattery != info.currentCapacity { levelBattery = info.currentCapacity }
            if maxCapacity != info.maxCapacity { maxCapacity = info.maxCapacity }
            if isPluggedIn != info.isPluggedIn { isPluggedIn = info.isPluggedIn }
            if isCharging != info.isCharging { isCharging = info.isCharging }
            if isInLowPowerMode != info.isInLowPowerMode { isInLowPowerMode = info.isInLowPowerMode }
            if timeToFullCharge != info.timeToFullCharge { timeToFullCharge = info.timeToFullCharge }

            // Preserve the old per-event precedence (charging, power mode, source).
            let text: String?
            if chargingChanged {
                text = info.isCharging ? "Charging battery"
                    : (info.currentCapacity < info.maxCapacity ? "Not charging" : "Full charge")
            } else if modeChanged {
                text = "Low Power: \(info.isInLowPowerMode ? "On" : "Off")"
            } else if powerChanged || previous == nil {
                text = info.isPluggedIn ? "Plugged In" : "Unplugged"
            } else {
                text = nil
            }
            if let text, statusText != text { statusText = text }
        }

        if powerChanged || chargingChanged || modeChanged {
            coordinator.toggleExpandingView(status: true, type: .battery)
        }
    }
}
