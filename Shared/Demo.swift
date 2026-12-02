import Foundation

/// Sample data for screenshots and previews. Enabled only in Debug builds launched with `-demo`.
/// Pick a screen with `-screen <name>` (list, channel, talking, add, settings, onboarding).
enum Demo {
    #if DEBUG
    static let enabled = ProcessInfo.processInfo.arguments.contains("-demo")
    static let screen: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-screen"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()
    #else
    static let enabled = false
    static let screen: String? = nil
    #endif

    static let credentials = Credentials(serverURL: URL(string: "https://squawk.strasserco.com")!, token: "demo")

    static let meId = "D3E0D3E0-0000-4000-8000-000000000010"
    static let momId = "D3E0D3E0-0000-4000-8000-000000000001"
    static let sarahId = "D3E0D3E0-0000-4000-8000-000000000002"
    static let familyId = "D3E0D3E0-0000-4000-8000-000000000003"
    static let campingId = "D3E0D3E0-0000-4000-8000-000000000004"

    private static let momUser = "D3E0D3E0-0000-4000-8000-000000000011"
    private static let sarahUser = "D3E0D3E0-0000-4000-8000-000000000012"
    private static let dadUser = "D3E0D3E0-0000-4000-8000-000000000013"
    private static let jakeUser = "D3E0D3E0-0000-4000-8000-000000000014"

    static let me = User(id: meId, name: "Michael", inviteCode: "K7QX4M")

    private static func ago(_ minutes: Double) -> Double { (Date().timeIntervalSince1970 - minutes * 60) * 1000 }

    static let messages: [VoiceMessage] = {
        let waveforms: [[Int]] = [
            [18, 42, 75, 62, 30, 84, 92, 68, 25, 55, 78, 48, 20, 64, 88, 50, 28, 15],
            [22, 65, 88, 52, 74, 40, 20, 58, 82, 46, 24, 70, 90, 62, 36, 18, 44, 20],
            [14, 35, 60, 85, 72, 45, 22, 38, 76, 94, 80, 54, 28, 66, 72, 42, 24, 16],
            [26, 72, 58, 30, 64, 86, 48, 24, 52, 78, 60, 34, 22, 48, 70, 44, 26, 14],
            [16, 48, 82, 94, 68, 36, 54, 88, 74, 40, 22, 62, 90, 76, 48, 32, 20, 14],
        ]
        var n = 0
        func m(_ channel: String, _ sender: String, _ name: String, _ seconds: Int, _ minutes: Double, heard: Bool = true) -> VoiceMessage {
            n += 1
            return VoiceMessage(id: String(format: "D3E0D3E0-0000-4000-9000-%012ld", n), channelId: channel, senderId: sender,
                                senderName: name, durationMs: seconds * 1000, mime: "audio/mp4", size: seconds * 4000,
                                waveform: waveforms[(n - 1) % waveforms.count],
                                createdAt: ago(minutes), heard: heard)
        }
        return [
            // Family group: two unheard at the end.
            m(familyId, dadUser, "Dad", 6, 95),
            m(familyId, meId, "Michael", 4, 93),
            m(familyId, momUser, "Mom", 9, 60),
            m(familyId, meId, "Michael", 3, 58),
            m(familyId, sarahUser, "Sarah Chen", 7, 9, heard: false),
            m(familyId, dadUser, "Dad", 12, 3, heard: false),
            // Mom: one unheard.
            m(momId, momUser, "Mom", 5, 240),
            m(momId, meId, "Michael", 8, 235),
            m(momId, momUser, "Mom", 14, 22, heard: false),
            // Sarah: all heard.
            m(sarahId, sarahUser, "Sarah Chen", 4, 300),
            m(sarahId, meId, "Michael", 6, 298),
            // Camping trip.
            m(campingId, jakeUser, "Jake", 18, 1500),
            m(campingId, meId, "Michael", 5, 1490),
        ]
    }()

    static let channels: [Channel] = {
        func last(_ id: String) -> Double? { messages.filter { $0.channelId == id }.map(\.createdAt).max() }
        let meM = Member(id: meId, name: "Michael")
        return [
            Channel(id: familyId, kind: .group, name: "Family", joinCode: "FAM2Q8", members: [
                meM, Member(id: momUser, name: "Mom"), Member(id: dadUser, name: "Dad"), Member(id: sarahUser, name: "Sarah Chen"),
            ], unheard: 2, lastMessageAt: last(familyId), createdAt: ago(10000)),
            Channel(id: momId, kind: .direct, name: "Mom", joinCode: nil, members: [meM, Member(id: momUser, name: "Mom")],
                    unheard: 1, lastMessageAt: last(momId), createdAt: ago(10000)),
            Channel(id: sarahId, kind: .direct, name: "Sarah Chen", joinCode: nil, members: [meM, Member(id: sarahUser, name: "Sarah Chen")],
                    unheard: 0, lastMessageAt: last(sarahId), createdAt: ago(10000)),
            Channel(id: campingId, kind: .group, name: "Camping Trip", joinCode: "CMP7RT", members: [
                meM, Member(id: jakeUser, name: "Jake"), Member(id: sarahUser, name: "Sarah Chen"),
            ], unheard: 0, lastMessageAt: last(campingId), createdAt: ago(10000)),
        ]
    }()
}
