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
        XCTAssertEqual(first.frames.first?.time, 1)
        queue.push(delta)
        XCTAssertEqual(queue.take().frames.first?.time, 2)
        queue.push(full)
        queue.push(delta)
        let dropped = queue.take()
        XCTAssertTrue(dropped.frames.isEmpty)
        XCTAssertNotEqual(first.revision, dropped.revision)
        XCTAssertTrue(dropped.requestKeyframe)
        queue.push(IPhoneFrame(bytes: Data(count: full.bytes.count + 1), keyframe: true, time: 3))
        let oversized = queue.take()
        XCTAssertTrue(oversized.frames.isEmpty)
        XCTAssertTrue(oversized.requestKeyframe)
        XCTAssertEqual(queue.overflows, 2)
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

    @MainActor func testBurstDuringDeliveryDrainsInOrderInOneMainTurn() async throws {
        let bytes = try IPhoneTestVideo.frame().bytes
        let done = expectation(description: "Batch delivered")
        var times: [UInt64] = []
        var sink: IPhoneCallbacks!
        sink = IPhoneCallbacks(state: { _, _ in }, video: { unit, time in
            XCTAssertNotNil(unit)
            if time == 0 {
                for i in 1...12 {
                    sink.frame(IPhoneFrame(bytes: bytes, keyframe: i == 1, time: UInt64(i)))
                }
            } else {
                times.append(time)
                if time == 1 {
                    DispatchQueue.main.async {
                        XCTAssertEqual(times, (1...12).map { UInt64($0) })
                        done.fulfill()
                    }
                }
            }
            return true
        }, request: { XCTFail("Unexpected recovery") })
        defer { sink.stop(); sink = nil }
        sink.frame(IPhoneFrame(bytes: bytes, keyframe: true, time: 0))
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(sink.queueStats().largestBatch, 12)
        XCTAssertEqual(sink.queueStats().overflows, 0)
    }

    @MainActor func testRecoveryBetweenBatchFramesSkipsRemainingDeltas() async throws {
        let bytes = try IPhoneTestVideo.frame().bytes
        let done = expectation(description: "Replacement delivered")
        var times: [UInt64] = []
        var sink: IPhoneCallbacks!
        sink = IPhoneCallbacks(state: { _, _ in }, video: { _, time in
            times.append(time)
            switch time {
            case 0:
                for i in 1...3 {
                    sink.frame(IPhoneFrame(bytes: bytes, keyframe: false, time: UInt64(i)))
                }
            case 1:
                sink.frame(IPhoneFrame(bytes: bytes, keyframe: true, time: 4))
                sink.discardDependencies()
            case 4: done.fulfill()
            default: XCTFail("Stale delta")
            }
            return true
        }, request: { XCTFail("Unexpected request") })
        defer { sink.stop(); sink = nil }
        sink.frame(IPhoneFrame(bytes: bytes, keyframe: true, time: 0))
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(times, [0, 1, 4])
    }

    @MainActor func testRejectedBatchFrameDrainsWaitingKeyframeAndDeltas() async throws {
        let bytes = try IPhoneTestVideo.frame().bytes
        let done = expectation(description: "Replacement batch delivered")
        var times: [UInt64] = []
        var sink: IPhoneCallbacks!
        sink = IPhoneCallbacks(state: { _, _ in }, video: { unit, time in
            times.append(time)
            switch time {
            case 0:
                for i in 1...3 {
                    sink.frame(IPhoneFrame(bytes: bytes, keyframe: false, time: UInt64(i)))
                }
            case 1:
                sink.frame(IPhoneFrame(bytes: bytes, keyframe: true, time: 4))
                sink.frame(IPhoneFrame(bytes: bytes, keyframe: false, time: 5))
                return false
            case 4: XCTAssertEqual(unit?.keyframe, true)
            case 5: done.fulfill()
            default: XCTFail("Stale delta")
            }
            return true
        }, request: { XCTFail("Unexpected request") })
        defer { sink.stop(); sink = nil }
        sink.frame(IPhoneFrame(bytes: bytes, keyframe: true, time: 0))
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(times, [0, 1, 4, 5])
    }

    @MainActor func testStopDuringDeliveryDropsRestOfBatch() async throws {
        let bytes = try IPhoneTestVideo.frame().bytes
        let done = expectation(description: "Delivery returned")
        var times: [UInt64] = []
        var sink: IPhoneCallbacks!
        sink = IPhoneCallbacks(state: { _, _ in }, video: { _, time in
            times.append(time)
            if time == 0 {
                for i in 1...3 {
                    sink.frame(IPhoneFrame(bytes: bytes, keyframe: false, time: UInt64(i)))
                }
            } else if time == 1 {
                sink.stop()
                DispatchQueue.main.async { done.fulfill() }
            }
            return true
        }, request: { XCTFail("Unexpected request") })
        defer { sink.stop(); sink = nil }
        sink.frame(IPhoneFrame(bytes: bytes, keyframe: true, time: 0))
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(times, [0, 1])
    }

    func testFailurePreservesWaitingKeyframeButInvalidatesOlderBatch() {
        var queue = IPhoneFrameQueue()
        queue.push(IPhoneFrame(bytes: Data([1]), keyframe: true, time: 0))
        let old = queue.take()
        queue.push(IPhoneFrame(bytes: Data([1]), keyframe: true, time: 1))
        queue.push(IPhoneFrame(bytes: Data([2]), keyframe: false, time: 2))
        queue.recover(requestKeyframe: false)
        queue.push(IPhoneFrame(bytes: Data([3]), keyframe: false, time: 3))
        let next = queue.take()
        XCTAssertEqual(next.revision, old.revision + 1)
        XCTAssertEqual(next.frames.map(\.time), [1, 2, 3])
        XCTAssertFalse(next.requestKeyframe)
    }

    func testFailureWithoutWaitingKeyframeDiscardsDeltasUntilNextKeyframe() {
        var queue = IPhoneFrameQueue()
        queue.push(IPhoneFrame(bytes: Data(), keyframe: true, time: 0))
        let old = queue.take()
        queue.push(IPhoneFrame(bytes: Data(), keyframe: false, time: 1))
        queue.recover(requestKeyframe: false)
        queue.push(IPhoneFrame(bytes: Data(), keyframe: false, time: 2))
        let dropped = queue.take()
        XCTAssertEqual(dropped.revision, old.revision + 1)
        XCTAssertTrue(dropped.frames.isEmpty)
        XCTAssertFalse(dropped.requestKeyframe)
        queue.push(IPhoneFrame(bytes: Data(), keyframe: true, time: 3))
        XCTAssertEqual(queue.take().frames.map(\.time), [3])
    }

    func testKeyframeReplacesOnlyWaitingFrames() {
        var queue = IPhoneFrameQueue()
        queue.push(IPhoneFrame(bytes: Data(count: 16 * 1024 * 1024), keyframe: true, time: 1))
        queue.push(IPhoneFrame(bytes: Data([1]), keyframe: true, time: 2))
        queue.push(IPhoneFrame(bytes: Data([2]), keyframe: false, time: 3))
        let batch = queue.take()
        XCTAssertFalse(batch.requestKeyframe)
        XCTAssertEqual(batch.revision, 0)
        XCTAssertEqual(batch.frames.map(\.time), [2, 3])
    }

    func testOverloadDiscardsDependenciesAndRequestsOneKeyframe() {
        var queue = IPhoneFrameQueue()
        let key = IPhoneFrame(bytes: Data(), keyframe: true, time: 1)
        let delta = IPhoneFrame(bytes: Data(), keyframe: false, time: 2)
        queue.push(key)
        for _ in 1..<120 { queue.push(delta) }
        let full = queue.take()
        XCTAssertEqual(full.frames.count, 120)
        XCTAssertEqual(queue.largestBatch, 120)
        XCTAssertEqual(queue.overflows, 0)
        XCTAssertFalse(full.requestKeyframe)
        queue.push(key)
        for _ in 0..<120 { queue.push(delta) }
        let dropped = queue.take()
        XCTAssertTrue(dropped.frames.isEmpty)
        XCTAssertTrue(dropped.requestKeyframe)
        queue.push(delta)
        XCTAssertFalse(queue.take().requestKeyframe)
        XCTAssertEqual(queue.overflows, 1)
        queue.push(key)
        queue.push(delta)
        XCTAssertEqual(queue.take().frames.map(\.time), [1, 2])
        queue.recover()
        queue.push(delta)
        XCTAssertTrue(queue.take().frames.isEmpty)
    }
}
