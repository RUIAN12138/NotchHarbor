"""Exercise the exact ActivityKit update policy with synthetic states, offline."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
notch = root / "boringNotch/components/Notch"
attrs = (notch / "NativeIslandAttributes.swift").read_text()
bridge = (notch / "NativeDynamicIslandBridge.swift").read_text()
model = attrs[:attrs.index("#if ENABLE_MACOS_NATIVE_ISLAND\nstruct NotchHarborIslandAttributes")]
policy = bridge[bridge.index("enum IslandRefreshPolicy {"):bridge.index("// MARK: - 原生灵动岛总控桥接器")]
checks = r'''
enum ThinkingOrbDesign: String, Codable, Hashable, Sendable { case breathing }

@main
struct Checks {
    static func main() {
        var agent = NotchHarborIslandContentState.idleDefault
        agent.kind = .agent
        agent.urgency = .runningTool
        agent.elapsedLabel = "0:20"
        agent.agentSwitchers = [.init(id: "1", brand: .codex, sessionIndex: 1,
            shortLabel: "first", urgency: .runningTool, isFocused: true)]
        var next = agent
        next.animPhase = 3
        next.orbTransitionSeconds = 1.8
        next.elapsedLabel = "0:21"
        precondition(IslandRefreshPolicy.sameContent(agent, next))

        func changed(_ mutate: (inout NotchHarborIslandContentState) -> Void) {
            var changed = agent
            mutate(&changed)
            precondition(!IslandRefreshPolicy.sameContent(agent, changed))
        }
        changed { $0.activityID = "2" }
        changed { $0.startDate.addTimeInterval(1) }
        changed { $0.stepCount += 1 }
        changed { $0.agentSwitchers[0].shortLabel = "second" }
        changed { $0.recentActionLogs = ["new step"] }
        changed { $0.approvalRequestID = "new" }
        changed { $0.urgency = .approval }
        changed { $0.urgency = .done }
        changed { $0.quotaPrimaryRemaining = 0.4 }

        var prep = agent
        prep.kind = .music
        prep.urgency = .playing
        prep.albumArtJPEGData = Data([1, 2, 3])
        var music = prep
        music.startDate.addTimeInterval(5)
        precondition(IslandRefreshPolicy.sameContent(prep, music))
        music.albumArtJPEGData = Data([3, 2, 1])
        precondition(!IslandRefreshPolicy.sameContent(prep, music))
        var calendar = prep
        calendar.kind = .calendar
        var later = calendar
        later.startDate.addTimeInterval(60)
        precondition(!IslandRefreshPolicy.sameContent(calendar, later))
        var standby = agent
        standby.urgency = .idle
        var idleLater = standby
        idleLater.startDate.addTimeInterval(30)
        precondition(IslandRefreshPolicy.sameContent(standby, idleLater))
        var emptyDay = calendar
        emptyDay.activityID = "harbor:calendar:empty"
        emptyDay.urgency = .idle
        emptyDay.startDate = Calendar.current.startOfDay(for: Date())
        var following = emptyDay
        following.startDate.addTimeInterval(60)
        precondition(IslandRefreshPolicy.sameContent(emptyDay, following))
        following.startDate = Calendar.current.date(byAdding: .day, value: 1, to: emptyDay.startDate)!
        precondition(!IslandRefreshPolicy.sameContent(emptyDay, following))
        var waiting = agent
        waiting.urgency = .approval
        var laterApproval = waiting
        laterApproval.startDate.addTimeInterval(1)
        precondition(!IslandRefreshPolicy.sameContent(waiting, laterApproval))
        var headphone = agent
        headphone.kind = .headphones
        headphone.headphonePayload = .init(symbol: "", status: "ready", leftCharging: false,
            rightCharging: false, caseCharging: false, isAirPods: true, isWearing: false, isPreview: false)
        var charging = headphone
        charging.headphonePayload?.caseCharging = true
        precondition(!IslandRefreshPolicy.sameContent(headphone, charging))

        func delay(_ state: NotchHarborIslandContentState, ticks: Int = 0, visible: Bool = true,
                   reduced: Bool = false, lowPower: Bool = false) -> Double? {
            IslandRefreshPolicy.nextTick(for: state, idleTicks: ticks, visible: visible,
                                         reduceMotion: reduced, savingPower: lowPower)
        }
        for item in [music, agent] {
            precondition(delay(item, visible: false) == nil)
            precondition(delay(item, reduced: true) == nil)
        }
        precondition(delay(music, lowPower: true) == nil)
        precondition(delay(agent, lowPower: true) == 1.8)
        precondition(delay(.idleDefault) == nil && delay(calendar) == nil && delay(headphone) == nil)
        precondition(delay(music) == 1.05)
        let busyInterval = delay(agent, ticks: 0) ?? 0
        precondition(busyInterval == 1.05 && delay(agent, ticks: 5) == 1.05)
        precondition(delay(agent, ticks: 6) == 1.8 && delay(agent, ticks: 60) == 1.8)
        precondition(delay(music, ticks: 60) == 1.05)
        // Existing activities have no duration field.
        let previous = try! JSONEncoder().encode(agent)
        let decoded = try! JSONDecoder().decode(NotchHarborIslandContentState.self, from: previous)
        precondition(decoded.orbTransitionSeconds == nil)
        for urgency: NativeIslandUrgency in [.done, .approval, .attention, .idle] {
            agent.urgency = urgency
            precondition(delay(agent) == nil)
        }
        print("island refresh checks passed / active agent orb interval:", busyInterval)
    }
}
'''
with tempfile.TemporaryDirectory() as temp:
    src = Path(temp, "Policy.swift")
    exe = Path(temp, "island-checks")
    src.write_text(model + "\n" + policy + "\n" + checks)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-O", str(src), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
