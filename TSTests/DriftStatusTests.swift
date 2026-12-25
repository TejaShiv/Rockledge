import Foundation
import Testing
@testable import TS

/// Decoding what the Mac helper reports.
///
/// The helper used to exit whenever it could not reach the phone, so the app
/// only ever saw a refused connection. It now stays up and answers with the
/// tunnel marked down, which is a reply that looks like success and is not:
/// these tests pin the field that tells the two apart, and the snake_case key
/// it arrives under.
struct DriftStatusTests {

    private func decode(_ json: String) throws -> Drift.Status {
        try JSONDecoder().decode(Drift.Status.self, from: Data(json.utf8))
    }

    @Test func aHelperHoldingATunnelReportsItUp() throws {
        let status = try decode("""
        {"device": {"name": "MOD", "udid": "x"},
         "tunnel": {"alive": true, "host": "fd00::1", "port": 1234},
         "active": false, "coord": null,
         "restarts": 0, "last_error": null, "last_start_error": null}
        """)
        #expect(status.tunnel?.alive == true)
        #expect(status.lastStartError == nil)
    }

    @Test func aHelperWithNoPhoneSaysSoRatherThanRefusing() throws {
        let status = try decode("""
        {"device": {"name": "MOD", "udid": "x"},
         "tunnel": {"alive": false, "host": null, "port": null},
         "active": false, "coord": null,
         "restarts": 0, "last_error": null,
         "last_start_error": "tunnel process exited; is the device awake?"}
        """)
        #expect(status.tunnel?.alive == false)
        #expect(status.lastStartError == "tunnel process exited; is the device awake?")
    }

    /// The reason last_start_error is spelled out in CodingKeys. Swift would
    /// otherwise look for lastStartError and quietly find nothing.
    @Test func theStartErrorArrivesUnderItsSnakeCaseName() throws {
        let status = try decode("""
        {"device": {"name": "MOD"}, "active": false, "coord": null,
         "tunnel": {"alive": false}, "last_start_error": "no paired device found"}
        """)
        #expect(status.lastStartError == "no paired device found")
    }

    /// A helper that predates the tunnel field must still decode, or updating
    /// the app would break every Mac that had not been updated with it.
    @Test func anOlderHelperWithoutATunnelFieldStillDecodes() throws {
        let status = try decode("""
        {"device": {"name": "MOD"}, "active": true,
         "coord": {"lat": 35.5, "lon": -78.5}}
        """)
        #expect(status.tunnel == nil)
        #expect(status.lastStartError == nil)
        #expect(status.active)
        #expect(status.coord?.lat == 35.5)
    }

    @Test func aHeldCoordinateComesThrough() throws {
        let status = try decode("""
        {"device": {"name": "MOD"}, "active": true,
         "tunnel": {"alive": true},
         "coord": {"lat": 35.80605, "lon": -78.81477}}
        """)
        #expect(status.coord?.lat == 35.80605)
        #expect(status.coord?.lon == -78.81477)
    }
}
