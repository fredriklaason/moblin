import Foundation
@testable import Moblin
import Testing

struct SrtlaRecoverySettingsSuite {
    @Test
    func legacySettingsKeepSupervisorOff() throws {
        let debug = try JSONDecoder().decode(SettingsDebug.self, from: Data("{}".utf8))
        #expect(!debug.srtlaReconnectSupervisor)
    }

    @Test(arguments: [false, true])
    func reconnectPreferenceSurvivesReload(enabled: Bool) throws {
        let debug = SettingsDebug()
        debug.srtlaReconnectSupervisor = enabled
        let serialized = try JSONEncoder().encode(debug)
        let restored = try JSONDecoder().decode(SettingsDebug.self, from: serialized)
        #expect(restored.srtlaReconnectSupervisor == enabled)
    }

    @Test(arguments: ["Cellular", "WiFi", "en7"])
    func disabledConnectionsDoNotSendProbes(name: String) {
        let priorities = SettingsStreamSrtConnectionPriorities()
        priorities.enabled = true
        let disabled = SettingsStreamSrtConnectionPriority(name: name)
        disabled.enabled = false
        priorities.priorities = [disabled]
        #expect(srtlaExcludedProbePaths(priorities) == [name == "en7" ? "Ethernet" : name])
    }

    @Test
    func disabledPrioritiesLeaveAllPathsAvailable() {
        let priorities = SettingsStreamSrtConnectionPriorities()
        priorities.priorities.first?.enabled = false
        #expect(srtlaExcludedProbePaths(priorities).isEmpty)
    }
}
