import Foundation

struct SessionState: Codable {
    static let timeout: Int64 = 30 * 60 * 1000
    var id = ""
    var number: Int64 = 0
    var lastActivity: Int64 = 0
    var active = false
    var pendingID: UInt64?
    var pendingEvent: String?

    func validate() throws {
        guard number >= 1, !id.isEmpty, lastActivity >= 0, lastActivity < Int64.max - Self.timeout,
              (pendingID == nil) == (pendingEvent == nil) else { throw SDKError.storage("Invalid cached session") }
        if let pendingID, let pendingEvent {
            guard pendingID > 0, pendingID < UInt64.max - 1 else { throw SDKError.storage("Invalid session outbox ID") }
            let fields = try DiskQueue.singleEvent(Data(pendingEvent.utf8))
            let expectedTime = active ? lastActivity : lastActivity + Self.timeout
            guard fields["event_name"] == .string(active ? "session_start" : "session_end"),
                  fields["session_id"] == .string(id), fields["session_number"] == .integer(number),
                  fields["_ts"] == .integer(expectedTime), let engagement = fields["engagement_time_msec"]?.integer,
                  engagement >= 0, engagement <= (active ? 0 : Self.timeout) else {
                throw SDKError.storage("Session outbox does not match its state")
            }
        }
    }
}
