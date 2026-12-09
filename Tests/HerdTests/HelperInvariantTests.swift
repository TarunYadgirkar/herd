import Foundation
import HerdHelperKit
import ObjectiveC
import Testing

@Suite struct HelperInvariantTests {
    @Test func helperProtocolIsStrictlyReadOnlyUsageQuery() {
        var count: UInt32 = 0
        let list = protocol_copyMethodDescriptionList(HerdHelperProtocol.self, true, true, &count)
        defer { free(list) }
        var selectors: [String] = []
        if let list {
            for index in 0..<Int(count) {
                if let name = list[index].name {
                    selectors.append(NSStringFromSelector(name))
                }
            }
        }
        #expect(selectors == ["usageFor:reply:"])
    }

    @Test func codeSigningRequirementPinsIdentityAndRejectsDebuggableCallers() {
        let requirement = HelperIdentity.requirement(identifier: HelperIdentity.appBundleID)
        #expect(requirement.contains("identifier \"\(HelperIdentity.appBundleID)\""))
        #expect(requirement.contains("anchor apple generic"))
        #expect(requirement.contains("!(entitlement[\"com.apple.security.get-task-allow\"] exists)"))
        let pinsCertOrTeam = requirement.contains("certificate leaf = H\"") || requirement.contains("certificate leaf[subject.OU] = \"\(HelperIdentity.teamID)\"")
        #expect(pinsCertOrTeam)
    }

    @Test func rawUsageRoundTripsAndCapsStayBounded() throws {
        let sample = [
            RawUsage(
                pid: 42, cpuTicks: 123_456, energyNanojoules: 789_000, idleWakeups: 12,
                diskRead: 4096, diskWrite: 8192, footprint: 65_536, threads: 4
            ),
        ]
        let decoded = try #require(RawUsage.decode(RawUsage.encode(sample)))
        #expect(decoded == sample)
        #expect(HelperIdentity.maxPidsPerRequest > 0 && HelperIdentity.maxPidsPerRequest <= 32_768)
        #expect(HelperIdentity.maxReplyBytes > 0 && HelperIdentity.maxReplyBytes <= 8 * 1024 * 1024)
    }
}
