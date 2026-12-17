import Foundation

@main
struct CheckMemory {
    static func main() throws {
        let meetings = BetaFixtures.meetings
        precondition(meetings.count == 36)
        precondition(Set(meetings.map(\.id)).count == meetings.count)
        let roundTrip = try JSONDecoder().decode([MeetingRecord].self, from: JSONEncoder().encode(meetings))
        precondition(roundTrip.flatMap(\.segments) == meetings.flatMap(\.segments))

        let coreChecks = MemorySearch.runSelfChecks()
        var failures = coreChecks.filter { $0.hasPrefix("FAIL") }
        for check in BetaFixtures.checks {
            let hits = MemorySearch.hits(query: check.query, meetings: roundTrip, notes: [])
            if let title = check.expectedMeetingTitle {
                if !hits.contains(where: { hit in
                    hit.title == title && (check.expectedExcerpt.map { hit.text.contains($0) } ?? true)
                }) {
                    failures.append("Missing expected evidence for “\(check.query)”: \(title)")
                }
            } else if !hits.isEmpty {
                failures.append("Unexpected match for absent fact “\(check.query)”")
            }
        }
        for failure in failures { print(failure) }
        print("Memory checks: \(coreChecks.count + BetaFixtures.checks.count - failures.count)/\(coreChecks.count + BetaFixtures.checks.count) passed on \(meetings.count) meetings.")
        if !failures.isEmpty { exit(1) }
    }
}
