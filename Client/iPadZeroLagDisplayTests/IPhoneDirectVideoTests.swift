import AVFoundation
import Foundation
import XCTest
@testable import iPadCasting

// Synthetic blue Main-profile IDR fixtures from WireProtocolTests.
enum IPhoneTestVideo {
    static func frame(portrait: Bool = true, keyframe: Bool = true) throws -> IPhoneFrame {
        let encoded = portrait
            ? "AAAAAUABDAH//wFgAAADAJAAAAMAAAMAPJWUCQAAAAFCAQEBYAAAAwCQAAADAAADADygIIGFllZUpMLwFoCAAAADAIAAADwEAAAAAUQBwHPAiQAAASgBrDGALWP/cKYLVWux0rZT"
            : "AAAAAUABDAH//wFgAAADAJAAAAMAAAMAPJWUCQAAAAFCAQEBYAAAAwCQAAADAAADADygMIEFllZUpMLwFoCAAAADAIAAADwEAAAAAUQBwHPAiQAAASgBrDGALWP/cKYLVWux0rZT"
        return IPhoneFrame(bytes: try XCTUnwrap(Data(base64Encoded: encoded)), keyframe: keyframe, time: 1)
    }

    static func unit(portrait: Bool = true, keyframe: Bool = true) throws -> IPhoneHEVC {
        let bytes = try frame(portrait: portrait).bytes
        return try XCTUnwrap(IPhoneHEVC.parse(bytes, keyframe: keyframe))
    }
}

final class IPhoneDirectVideoTests: XCTestCase {
    func testCallbackFlagControlsSyncEvenWithParameterSets() throws {
        for sync in [false, true] {
            let unit = try IPhoneTestVideo.unit(keyframe: sync)
            let format = try XCTUnwrap(unit.parameters?.makeFormat())
            let sample = try XCTUnwrap(unit.sample(format: format, time: 1))
            let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sample, createIfNecessary: false) as? [NSDictionary]
            let first = try XCTUnwrap(attachments?.first)
            XCTAssertEqual(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false, !sync)
            XCTAssertEqual(first[kCMSampleAttachmentKey_DisplayImmediately] as? Bool, true)
        }
    }

    func testByteLimitAlsoAppliesToAnIndividualKeyframe() {
        var queue = IPhoneFrameQueue()
        let full = IPhoneFrame(bytes: Data(count: 16 * 1024 * 1024), keyframe: true, time: 1)
        let delta = IPhoneFrame(bytes: Data([1]), keyframe: false, time: 2)
        queue.push(full)
        let first = queue.take()
        XCTAssertEqual(first.frame?.time, 1)
        queue.push(delta)
        XCTAssertEqual(queue.take().frame?.time, 2)
        queue.push(full)
        queue.push(delta)
        let dropped = queue.take()
        XCTAssertNil(dropped.frame)
        XCTAssertNotEqual(first.revision, dropped.revision)
        XCTAssertTrue(dropped.requestKeyframe)
        queue.push(IPhoneFrame(bytes: Data(count: full.bytes.count + 1), keyframe: true, time: 3))
        let oversized = queue.take()
        XCTAssertNil(oversized.frame)
        XCTAssertTrue(oversized.requestKeyframe)
    }

    func testMixedStartCodesExtractHEVCSetsAndLengthPrefixSlices() throws {
        let bytes = Data([0,0,0,1, 64,1,9, 0,0,1, 66,1,8, 0,0,0,1, 68,1,7,
                          0,0,1, 38,1,6, 0,0,0,1, 38,1,0,0,3,1])
        let unit = try XCTUnwrap(IPhoneHEVC.parse(bytes, keyframe: true))
        XCTAssertEqual(unit.parameters?.vps, Data([64,1,9]))
        XCTAssertEqual(unit.parameters?.sps, Data([66,1,8]))
        XCTAssertEqual(unit.parameters?.pps, Data([68,1,7]))
        XCTAssertEqual(unit.payload, Data([0,0,0,3,38,1,6, 0,0,0,6,38,1,0,0,3,1]))
    }

    func testIncompleteKeyframeAndTruncatedUnitsAreRejected() {
        let slice = Data([0,0,1,2,1,4])
        XCTAssertNil(IPhoneHEVC.parse(slice, keyframe: true))
        XCTAssertEqual(IPhoneHEVC.parse(slice, keyframe: false)?.payload, Data([0,0,0,3,2,1,4]))
        for bytes in [Data(), Data([1,2,3]), Data([0,0,1,2]), Data([0,0,1,64,1])] {
            XCTAssertNil(IPhoneHEVC.parse(bytes, keyframe: false))
        }
    }

    func testOverloadDiscardsDependenciesAndRequestsOneKeyframe() {
        var queue = IPhoneFrameQueue()
        let key = IPhoneFrame(bytes: Data(), keyframe: true, time: 1)
        let delta = IPhoneFrame(bytes: Data(), keyframe: false, time: 2)
        queue.push(key)
        queue.push(delta)
        queue.push(delta)
        queue.push(delta)
        queue.push(delta)
        let dropped = queue.take()
        XCTAssertNil(dropped.frame)
        XCTAssertTrue(dropped.requestKeyframe)
        queue.push(delta)
        XCTAssertFalse(queue.take().requestKeyframe)
        queue.push(key)
        queue.push(delta)
        XCTAssertEqual(queue.take().frame?.time, 1)
        XCTAssertEqual(queue.take().frame?.time, 2)
        queue.recover()
        queue.push(delta)
        XCTAssertNil(queue.take().frame)
    }
}
