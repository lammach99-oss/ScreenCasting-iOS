import XCTest
@testable import iPadCasting

final class RemoteTargetProtocolTests: XCTestCase {
    private typealias Target = RemoteTargetProtocol
    private let golden = [
        "010102030405060708090a0b0c0d0e0f10000000000000000000000000000000000141",
        "010000000102030405060708090a0b0c0d0e0f100200000000000000307500000d000100030000000000000002030100010000008007380460ea000000000000",
        "010000000102030405060708090a0b0c0d0e0f10010000000000000002000000000000000300000000000000020200008007380460ea000000000000",
        "010300000102030405060708090a0b0c0d0e0f1001000000000000000200000000000000030000000000000004000000000000008007380460ea0000000000008007380405000000",
        "010000000102030405060708090a0b0c0d0e0f100100000000000000",
        "010000000102030405060708090a0b0c0d0e0f100100000000000000030000000000000004000000000000000500000080073804",
    ].map(RemoteMonitorProtocolTests.bytes)

    func testTargetGoldenRoundTripsAndClassicHello() throws {
        for (i, bytes) in golden.enumerated() {
            let type = try XCTUnwrap(WireMessageType(rawValue: UInt8(129 + i)))
            let client = i != 1 && i != 3
            let value = try XCTUnwrap(Target.decode(type, bytes, fromClient: client))
            XCTAssertEqual(value.type, type)
            XCTAssertEqual(Target.encode(value), bytes)
            XCTAssertNil(Target.decode(type, bytes, fromClient: !client))
            XCTAssertNil(Target.decode(type, bytes, fromClient: client, flags: 1))
            for n in 0..<bytes.count {
                XCTAssertNil(Target.decode(type, Data(bytes.prefix(n)), fromClient: client))
            }
            XCTAssertNil(Target.decode(type, bytes + Data([0]), fromClient: client))
        }
        let session = Data(golden[0][1..<17])
        let mode = Target.Mode(width: 1920, height: 1080, refreshMilliHz: 60000, quarterTurns: 0)
        XCTAssertEqual(Target.encode(.start(session: session, request: 1, revision: 2, target: 3,
                                            kind: .extend, access: .control, mode: mode)), golden[2])
        XCTAssertEqual(Target.encode(.presented(session: session, request: 1, target: 3, epoch: 4,
                                                firstSequence: 5, encodedWidth: 1920, encodedHeight: 1080)), golden[5])
        XCTAssertEqual(WireProtocol.clientHello(deviceID: Data(golden[0][1..<17]),
                                                sessionID: Data(count: 16), name: "A"), golden[0])
        XCTAssertEqual(RemoteFeaturesMessage(features: 0x01800013).encode(),
                       RemoteMonitorProtocolTests.bytes("01000000000000001300800100000000"))
        XCTAssertEqual(RemoteFeatureNegotiation.knownFeatures & 0x01800000, 0)
        XCTAssertTrue(Target.validFeatures(0x01800013))
        XCTAssertTrue(Target.validFeatures(0x0180000b))
        for mask: UInt64 in [3, 0x01000003, 0x01800008, 0x01800004, UInt64.max] {
            XCTAssertFalse(Target.validFeatures(mask))
        }
    }

    func testTargetRejectsMalformedRowsModesAndStates() throws {
        let mutations: [(Int, Int, UInt8)] = [
            (0,34,255), (1,32,1), (1,34,33), (1,45,4), (1,48,17), (1,49,1), (1,60,4),
            (2,1,1), (2,2,1), (2,45,3), (2,46,1), (2,48,1), (2,55,255), (2,59,1),
            (3,1,2), (3,1,21), (3,44,0), (4,20,0), (5,48,1)
        ]
        for (i, offset, bad) in mutations {
            var bytes = golden[i]
            bytes[offset] = bad
            let type = try XCTUnwrap(WireMessageType(rawValue: UInt8(129 + i)))
            XCTAssertNil(Target.decode(type, bytes, fromClient: i != 1 && i != 3))
        }
        var duplicate = golden[1] + Data(golden[1].dropFirst(36))
        duplicate[34] = 2
        XCTAssertNil(Target.decode(.targetOffer, duplicate, fromClient: false))
        var huge = golden[2]
        huge.storeLittleEndian(UInt16(4096), at: 48)
        huge.storeLittleEndian(UInt16(4096), at: 50)
        XCTAssertNil(Target.decode(.targetStart, huge, fromClient: true))
    }

    func testTargetParserRequiresOptInAndServiceDirection() {
        func accepts(_ raw: UInt8, _ body: Data, _ enabled: Bool) -> Bool {
            let parser = WireStreamParser(generation: 1, allowsRemoteTargets: { enabled })
            var header = Data(count: 16)
            header.storeLittleEndian(WireProtocol.magic, at: 0)
            header[4] = 1
            header[5] = raw
            header.storeLittleEndian(UInt32(body.count), at: 8)
            var accepted = false
            parser.consume(header + body, generation: 1) { event in
                if case .message = event { accepted = true }
            }
            return accepted
        }
        for (i, body) in golden.enumerated() {
            XCTAssertFalse(accepts(UInt8(129 + i), body, false))
            XCTAssertEqual(accepts(UInt8(129 + i), body, true), i == 1 || i == 3)
        }
        XCTAssertFalse(accepts(130, Data(count: 8193), true))
        XCTAssertFalse(accepts(132, Data(count: 72), true))
    }
}
