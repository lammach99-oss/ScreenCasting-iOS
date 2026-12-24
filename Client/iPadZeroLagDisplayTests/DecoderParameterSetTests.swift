import XCTest
import CoreMedia
import CoreVideo
@testable import iPadCasting

final class DecoderParameterSetTests: XCTestCase {
    #if targetEnvironment(simulator)
    func testPadRemoteDrainsPhotoBurstButCastingKeepsOneDependent() throws {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        let config = try XCTUnwrap(RemoteAVCConfiguration(remoteAVCConfig))
        let sets = Data([0,0,0,13]) + config.sps + Data([0,0,0,4]) + config.pps
        for (remote, avc, count) in [(true, false, 3), (true, true, 3), (true, false, 16),
                                     (true, true, 16), (false, false, 3)] {
            let network = NetworkManager(capabilities: .init(family: .pad))
            defer { network.stopForTesting() }
            network.controlSendForAudioTesting = { _, done in done(nil) }
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: remote)
            let decoder = network.decoderForTesting
            network.beginTransferWriterForTesting()
            if avc {
                decoder.replaceAVCFormatForTesting = { _, _ in true }
                network.beginRemoteMonitorForTesting(acceptedFeatures: 0x04000003, offerAVC: true)
                for _ in 0..<128 { if network.writerIdleForTesting { break } }
                network.receiveIdentityWireForTesting(type: .videoConfigV2, payload: remoteAVCConfig)
                for _ in 0..<128 { if network.writerIdleForTesting { break } }
                XCTAssertTrue(network.writerIdleForTesting)
                XCTAssertFalse(decoder.usingHEVCForTesting)
            }
            XCTAssertTrue(decoder.configureRefreshRate(120))
            let submitted = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
            var decoded = [UInt32]()
            decoder.submitDecodeForTesting = { sequence in
                decoded.append(sequence)
                if sequence == 1 {
                    submitted.signal()
                    XCTAssertEqual(finish.wait(timeout: .now() + 5), .success)
                }
                return pixel
            }
            func receive(_ sequence: UInt32, at time: TimeInterval) {
                network.networkQueueForTesting.sync { network.connectionVideoReceivedAtForTesting = time }
                var payload = avc ? Data([0,0,0,5,65,226,40,7,140]) : Data([0,0,0,3,2,1,128])
                if sequence == 1 {
                    payload = avc ? sets : Data()
                    let size = 1_410_000 - payload.count - 4
                    let offset = payload.count
                    payload.append(Data(count: 4))
                    payload.storeLittleEndian(UInt32(size).byteSwapped, at: offset)
                    payload.append(avc ? Data([101,184,74]) : Data([38,1,128]))
                    payload.append(Data(repeating: 1, count: size - 3))
                }
                network.receiveIdentityWireForTesting(type: .video, payload: payload,
                    flags: WireProtocol.videoFlagLengthPrefixed | (sequence == 1 ? WireProtocol.videoFlagIDR : 0),
                    sequence: sequence)
            }
            decoder.setMailboxClockForTesting(to: 105.9103)
            receive(1, at: 105.9101)
            XCTAssertEqual(submitted.wait(timeout: .now() + 2), .success)
            receive(2, at: 105.9103)
            decoder.setMailboxClockForTesting(to: 105.9126)
            for sequence in UInt32(3)...UInt32(count) { receive(sequence, at: 105.9126) }
            // The first delta was already over the 120 Hz budget at 105.9195.
            decoder.setMailboxClockForTesting(to: 105.9200)
            finish.signal()
            for _ in 0...count { decoder.sessionQueueForTesting.sync {} }
            XCTAssertEqual(decoded, remote ? Array(UInt32(1)...UInt32(count)) : [1])
            if remote {
                decoder.setMailboxClockForTesting(to: 105.937)
                receive(17, at: 105.937)
                decoder.sessionQueueForTesting.sync {}
                XCTAssertEqual(decoded.last, 17)
            }
        }
    }

    func testChangedParametersOnDependentWaitForIDRWithoutRepeatedSets() throws {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        for avc in [false, true] {
            let decoder = DecoderManager()
            defer { decoder.invalidate() }
            decoder.setMailboxClockForTesting(to: 100)
            var installed: [UInt8] = []
            var submitted: [UInt32] = []
            decoder.replaceHEVCFormatForTesting = { _, _, pps in installed.append(pps.last ?? 0); return true }
            decoder.replaceAVCFormatForTesting = { _, pps in installed.append(pps.last ?? 0); return true }
            decoder.submitDecodeForTesting = { submitted.append($0); return pixel }
            if avc { XCTAssertTrue(decoder.configureH264(sps: Data([0x67, 1]), pps: Data([0x68, 1]))) }
            func receive(_ sequence: UInt32, _ sets: [UInt8], idr: Bool) {
                let header: UInt8 = avc ? (idr ? 0x65 : 0x41) : (idr ? 0x26 : 0x02)
                let bytes = sets + [0, 0, 1, header, 1, 0x80]
                decoder.processInputData(Data(bytes), sequence: sequence, isIDR: idr, receivedAt: 100)
                decoder.sessionQueueForTesting.sync {}
            }
            receive(1, avc ? [] : [0, 0, 1, 0x40, 1, 0, 0, 1, 0x42, 1, 0, 0, 1, 0x44, 1], idr: true)
            receive(2, [0, 0, 1, avc ? 0x68 : 0x44, 2], idr: false)
            receive(3, [], idr: false)
            XCTAssertEqual(installed, [1])
            XCTAssertEqual(submitted, [1])
            receive(4, [], idr: true)
            receive(5, [], idr: false)
            XCTAssertEqual(installed, [1, 2])
            XCTAssertEqual(submitted, [1, 4, 5])
        }
    }

    func testFailedHEVCReplacementRejectsAccessUnitAndRetriesOnIDR() throws {
        let decoder = DecoderManager()
        defer { decoder.invalidate() }
        let generation = decoder.currentSessionGeneration
        decoder.setMailboxClockForTesting(to: 100)
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        var attempts: [UInt8] = []
        var submitted: [UInt32] = []
        let recovery = expectation(description: "rejecting a format requests an IDR")
        decoder.onRecoveryNeeded = { recovery.fulfill() }
        decoder.replaceHEVCFormatForTesting = { _, _, pps in
            let value = pps.last ?? 0
            attempts.append(value)
            return value == 0x10 || attempts.count == 3
        }
        decoder.submitDecodeForTesting = { sequence in
            submitted.append(sequence)
            return pixel
        }
        func receive(_ sequence: UInt32, pps: UInt8?, idr: Bool = true) {
            var bytes: [UInt8] = []
            if let pps {
                bytes = [0, 0, 1, 0x40, 1, 0x11, 0, 0, 1, 0x42, 1, 0x12,
                         0, 0, 1, 0x44, 1, pps]
            }
            bytes += [0, 0, 1, idr ? 0x26 : 0x02, 1, 0x80]
            decoder.processInputData(Data(bytes), sequence: sequence, isIDR: idr, receivedAt: 100)
            decoder.sessionQueueForTesting.sync {}
        }
        receive(1, pps: 0x10)
        receive(2, pps: 0x20)
        receive(3, pps: nil, idr: false)
        receive(4, pps: 0x20)
        receive(5, pps: nil, idr: false)
        wait(for: [recovery], timeout: 1)
        XCTAssertEqual(attempts, [0x10, 0x20, 0x20])
        XCTAssertEqual(submitted, [1, 4, 5])
        XCTAssertEqual(decoder.currentSessionGeneration, generation)
    }

    func testRepeatedSessionCreationFailuresBackOff() {
        for avc in [false, true] {
            let decoder = DecoderManager()
            defer { decoder.invalidate() }
            decoder.setMailboxClockForTesting(to: 100)
            var attempts = 0
            decoder.replaceHEVCFormatForTesting = { _, _, _ in attempts += 1; return false }
            decoder.replaceAVCFormatForTesting = { _, _ in attempts += 1; return attempts == 1 }
            if avc { XCTAssertTrue(decoder.configureH264(sps: Data([0x67, 1]), pps: Data([0x68, 1]))) }
            attempts = 1
            let sets: [UInt8] = avc ? [0, 0, 1, 0x67, 2, 0, 0, 1, 0x68, 2]
                : [0, 0, 1, 0x40, 1, 1, 0, 0, 1, 0x42, 1, 1, 0, 0, 1, 0x44, 1, 1]
            for sequence in UInt32(1)...20 {
                decoder.processInputData(Data(sets + [0, 0, 1, avc ? 0x65 : 0x26, 1, 0x80]),
                                         sequence: sequence, isIDR: true, receivedAt: 100)
                decoder.sessionQueueForTesting.sync {}
            }
            // One immediate retry, then waits hold the ticket. Leave room for a slow runner.
            XCTAssertGreaterThanOrEqual(attempts, 3)
            XCTAssertLessThan(attempts, 8)
        }
    }
    #endif

    func testDeadSessionsBackOffUntilReset() {
        var retry = DecoderRebuildBackoff()
        let now = DispatchTime.now()
        for milliseconds in [0, 250, 500, 1000, 2000, 2000] {
            retry.failed(at: now)
            XCTAssertEqual(retry.retryAt, now + .milliseconds(milliseconds))
        }
        retry = DecoderRebuildBackoff()
        XCTAssertNil(retry.retryAt)
        retry.failed(at: now)
        XCTAssertEqual(retry.retryAt, now)
    }

    func testIdenticalParameterSetsCreateOneDecoderSession() {
        let vps = Data([0x40, 0x01])
        let sps = Data([0x42, 0x01, 0x0a])
        let pps = Data([0x44, 0x01, 0x80])
        var gate = HevcParameterSetSessionGate()
        let factory = DecoderSessionFactorySpy()

        XCTAssertTrue(gate.replaceIfChanged(vps: vps, sps: sps, pps: pps) {
            factory.create()
        })
        XCTAssertFalse(gate.replaceIfChanged(vps: vps, sps: sps, pps: pps) {
            factory.create()
        })

        XCTAssertEqual(factory.createCount, 1)
        XCTAssertEqual(
            HevcParameterSetSignature(vps: vps, sps: sps, pps: pps),
            HevcParameterSetSignature(vps: vps, sps: sps, pps: pps))
    }

    func testChangedPPSCreatesExactlyOneAdditionalDecoderSession() {
        let vps = Data([0x40, 0x01])
        let sps = Data([0x42, 0x01, 0x0a])
        var gate = HevcParameterSetSessionGate()
        let factory = DecoderSessionFactorySpy()

        XCTAssertTrue(gate.replaceIfChanged(
            vps: vps, sps: sps, pps: Data([0x44, 0x01, 0x80])) {
            factory.create()
        })
        XCTAssertTrue(gate.replaceIfChanged(
            vps: vps, sps: sps, pps: Data([0x44, 0x01, 0x81])) {
            factory.create()
        })
        XCTAssertFalse(gate.replaceIfChanged(
            vps: vps, sps: sps, pps: Data([0x44, 0x01, 0x81])) {
            factory.create()
        })

        XCTAssertEqual(factory.createCount, 2)
    }

    func testFactoryFailureIsRetryableAndOldSetReversionRecreates() {
        let vps = Data([0x40, 0x01])
        let sps = Data([0x42, 0x01, 0x0a])
        let ppsA = Data([0x44, 0x01, 0x80])
        let ppsB = Data([0x44, 0x01, 0x81])
        var gate = HevcParameterSetSessionGate()
        let factory = DecoderSessionFactorySpy()

        XCTAssertTrue(gate.replaceIfChanged(vps: vps, sps: sps, pps: ppsA) {
            factory.create()
        })
        XCTAssertFalse(gate.replaceIfChanged(vps: vps, sps: sps, pps: ppsB) {
            factory.create(succeeds: false)
        })
        XCTAssertEqual(
            gate.activeParameterSetSignature,
            HevcParameterSetSignature(vps: vps, sps: sps, pps: ppsA))
        XCTAssertTrue(gate.replaceIfChanged(vps: vps, sps: sps, pps: ppsB) {
            factory.create()
        })
        XCTAssertTrue(gate.replaceIfChanged(vps: vps, sps: sps, pps: ppsA) {
            factory.create()
        })
        XCTAssertFalse(gate.replaceIfChanged(vps: vps, sps: sps, pps: ppsA) {
            factory.create()
        })

        XCTAssertEqual(factory.createCount, 4)
    }

    func testAccessUnitInitializerDefaultsToAnnexB() {
        let unit = AccessUnit(
            owner: AccessUnitOwner(data: Data([1, 2])),
            sequence: 1,
            sessionGeneration: 1,
            isIDR: true,
            receivedAt: 0)
        XCTAssertFalse(unit.isLengthPrefixed)
    }

    func testRetainedCanonicalBlockOwnsStableBytesUntilCoreMediaFree() {
        let canonical = Data([
            0, 0, 0, 2, 0x40, 1,
            0, 0, 0, 3, 0x26, 2, 3
        ])
        var releases = 0
        var blockBuffer: CMBlockBuffer?
        weak var weakStorage: RetainedDataBlockStorage?

        autoreleasepool {
            let owner = AccessUnitOwner(data: canonical) { releases += 1 }
            let lifetime = DecodeSubmissionLifetime(
                owner: owner,
                sequence: 7,
                decodeStartedAt: 0)
            var storage: RetainedDataBlockStorage? = RetainedDataBlockStorage(
                lifetime: lifetime,
                offset: 6)
            weakStorage = storage
            blockBuffer = storage?.makeBlockBuffer()
            storage = nil

            XCTAssertNotNil(blockBuffer)
            XCTAssertNotNil(weakStorage)
            lifetime.finish()
            XCTAssertEqual(releases, 1)

            var lengthAtOffset = 0
            var totalLength = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            XCTAssertEqual(
                CMBlockBufferGetDataPointer(
                    blockBuffer!,
                    atOffset: 0,
                    lengthAtOffsetOut: &lengthAtOffset,
                    totalLengthOut: &totalLength,
                    dataPointerOut: &dataPointer),
                noErr)
            XCTAssertEqual(totalLength, canonical.count - 6)
            XCTAssertEqual(
                Array(UnsafeRawBufferPointer(
                    start: dataPointer,
                    count: totalLength)),
                Array(canonical.dropFirst(6)))
        }

        XCTAssertNotNil(weakStorage)
        blockBuffer = nil
        XCTAssertNil(weakStorage)
        XCTAssertEqual(releases, 1)
    }

    func testCanonicalAccessUnitKeepsFrameBytesInRetainedDataRange() throws {
        let canonical = Data([
            0, 0, 0, 2, 0x40, 1,
            0, 0, 0, 3, 0x26, 2, 3
        ])
        let ranges = try XCTUnwrap(LengthPrefixedNALScanner.ranges(in: canonical))
        XCTAssertEqual(ranges, [4..<6, 10..<13])
        XCTAssertEqual(
            HevcCanonicalAccessUnit.frameRange(
                in: canonical,
                nalRanges: ranges),
            6..<13)
    }
}

private final class DecoderSessionFactorySpy {
    private(set) var createCount = 0

    func create(succeeds: Bool = true) -> Bool {
        createCount += 1
        return succeeds
    }
}

extension DecoderParameterSetTests {
    // AvcDecoderTests.cs Sps(), Pps(), Idr(), Delta() at 320 x 192.
    private var remoteAVCConfig: Data {
        Data([2,0,73,0,2,1,66,30, 9,0,0,0,0,0,0,0,
              64,1,192,0,64,1,192,0, 60,0,1,0,192,198,45,0,
              8,1,1,1,13,1,4,2, 1,0,0,0,13,0,4,0, 0,0,0,0,0,0,0,0,
              103,66,192,30,218,5,6,105,184,8,104,8,16,104,206,60,128])
    }

    func testRemoteAVCGoldenControlsAndDecoderRejection() throws {
        XCTAssertEqual(RemoteAVCConfiguration.preferences,
                       Data([1,0,24,0,2,2,1,1,0,15,112,8,60,0,100,52,0,0,0,0,0,0,0,0]))
        let config = try XCTUnwrap(RemoteAVCConfiguration(remoteAVCConfig))
        let ready = Data([2,0,24,0,2,1,0,0,9,0,0,0,0,0,0,0,64,1,192,0,0,0,0,0])
        XCTAssertNil(config.ack(serial: 8, ready: true))
        XCTAssertEqual(config.ack(serial: 9, ready: true), ready)
        var rejected = ready
        rejected[6] = 2
        XCTAssertEqual(config.ack(serial: 9, ready: false), rejected)
        var failed = Data([1,0,24,0,2,2,3,0,9,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0])
        XCTAssertTrue(RemoteAVCConfiguration.validFailure(failed))
        failed[8] = 0
        XCTAssertFalse(RemoteAVCConfiguration.validFailure(failed))
        for i in [0,2,4,5,6,7,8,16,20,24,28,32,36,38,40,41,44,46,48,56,65,69,70] {
            var bad = remoteAVCConfig
            bad[i] = bad[i] == 0 ? 1 : 0
            XCTAssertNil(RemoteAVCConfiguration(bad), "offset " + String(i))
        }
    }

    func testRemoteAVCRequiresMatchingSetsIDRAndSliceReference() throws {
        let config = try XCTUnwrap(RemoteAVCConfiguration(remoteAVCConfig))
        let sets = Data([0,0,0,13]) + config.sps + Data([0,0,0,4]) + config.pps
        let idr = Data([0,0,0,244,101,184,74]) + Data(repeating: 39, count: 240) + Data([128])
        let delta = Data([0,0,0,5,65,226,40,7,140])
        XCTAssertTrue(config.accepts(sets + idr, restart: true))
        XCTAssertTrue(config.accepts(delta, restart: false))
        XCTAssertFalse(config.accepts(idr, restart: true))
        XCTAssertFalse(config.accepts(sets + delta, restart: true))
        XCTAssertFalse(config.accepts(sets + idr, restart: false))
        var wrong = sets + idr
        wrong[5] = 77
        XCTAssertFalse(config.accepts(wrong, restart: true))
        wrong = sets + idr
        wrong[sets.count + 5] = 0xb4
        XCTAssertFalse(config.accepts(wrong, restart: true))
    }

    func testRemoteAVCSecureDesktopOrChangedSourceRequiresReconnect() throws {
        let config = try XCTUnwrap(RemoteAVCConfiguration(remoteAVCConfig))
        func source(_ x: Int32 = 0, _ width: UInt32 = 320, _ desktop: UInt8 = 1,
                    _ epoch: UInt64 = 1, _ token: UInt64 = 1) -> RemoteInputContextCommand {
            .init(state: 1, desktop: desktop, token: token, desktopEpoch: epoch,
                  left: x, top: 0, width: width, height: 192)
        }
        XCTAssertTrue(config.matches(source()))
        XCTAssertFalse(config.matches(source(0, 640)))
        XCTAssertTrue(RemoteAVCConfiguration.sameSource(source(), source(0, 320, 1, 1, 2)))
        for changed in [source(1), source(0, 640), source(0, 320, 2), source(0, 320, 1, 2)] {
            XCTAssertFalse(RemoteAVCConfiguration.sameSource(source(), changed))
        }
    }
}

extension DecoderParameterSetTests {
    func testCastH264DeltaNALHeadersKeepLengthPrefixAndSkipOnlyAVCSets() throws {
        for header: UInt8 in [0x41, 0x43, 0x45] {
            let sample = Data([0,0,0,2,0x67,1, 0,0,0,2,0x68,2, 0,0,0,2,header,3])
            let ranges = try XCTUnwrap(LengthPrefixedNALScanner.ranges(in: sample))
            XCTAssertEqual(HevcCanonicalAccessUnit.frameRange(in: sample, nalRanges: ranges, codec: .h264), 12..<18)
            XCTAssertEqual(HevcCanonicalAccessUnit.frameRange(in: sample, nalRanges: Array(ranges.suffix(1)),
                codec: .h264), 12..<18)
            XCTAssertNil(HevcCanonicalAccessUnit.frameRange(in: sample, nalRanges: Array(ranges.suffix(1))))
        }
    }

    func testAVCDeltaKeepsFourByteLengthEvenWhenHeaderLooksLikeHEVCVPS() throws {
        let bytes = Data([0,0,0,5,65,226,40,7,140])
        let ranges = try XCTUnwrap(LengthPrefixedNALScanner.ranges(in: bytes))
        XCTAssertEqual(HevcCanonicalAccessUnit.frameRange(in: bytes, nalRanges: ranges, codec: .h264), 0..<9)
        XCTAssertNil(HevcCanonicalAccessUnit.frameRange(in: bytes, nalRanges: ranges))
    }

    func testRemoteAVCConfigTimeoutDuplicateFocusParkAndFreshRestart() throws {
        let config = try XCTUnwrap(RemoteAVCConfiguration(remoteAVCConfig))
        var stream = RemoteAVCStream()
        stream.deadline = 9
        XCTAssertFalse(stream.prepare(config, now: 9))
        XCTAssertTrue(stream.prepare(config, now: 1))
        XCTAssertFalse(stream.prepare(config, now: 2))
        XCTAssertNil(stream.installed(serial: 8, generation: 1, ready: true))
        let delta = Data([0,0,0,5,65,226,40,7,140])
        let sets = Data([0,0,0,13]) + config.sps + Data([0,0,0,4]) + config.pps
        let restart = sets + Data([0,0,0,244,101,184,74]) + Data(repeating: 39, count: 240) + Data([128])
        XCTAssertEqual(stream.admit(restart, flags: 3, generation: 1, parked: false), .reject)
        let ack = try XCTUnwrap(stream.installed(serial: 9, generation: 1, ready: true))
        XCTAssertEqual(stream.admit(restart, flags: 3, generation: 1, parked: false), .reject)
        var staleAck = ack
        staleAck[8] = 8
        XCTAssertFalse(stream.startACK(staleAck))
        XCTAssertTrue(stream.startACK(ack))
        XCTAssertFalse(stream.startACK(ack))
        XCTAssertEqual(stream.admit(delta, flags: 2, generation: 1, parked: false), .reject)
        XCTAssertEqual(stream.admit(restart, flags: 1, generation: 1, parked: false), .reject)
        XCTAssertEqual(stream.admit(restart, flags: 3, generation: 1, parked: false), .decode)
        stream.park()
        XCTAssertEqual(stream.admit(restart, flags: 3, generation: 1, parked: true), .drop)
        XCTAssertTrue(stream.resume(serial: 9, generation: 2))
        XCTAssertEqual(stream.admit(delta, flags: 2, generation: 2, parked: false), .drop)
        XCTAssertEqual(stream.admit(restart, flags: 3, generation: 2, parked: false), .decode)
        XCTAssertEqual(stream.admit(delta, flags: 2, generation: 2, parked: false), .decode)
        stream = RemoteAVCStream()
        XCTAssertNil(stream.installed(serial: 9, generation: 2, ready: true))
    }

    #if targetEnvironment(simulator)
    func testRemoteAVCAllowsOnlyHeaderOnlyAncillaryNALsAlongsidePictures() throws {
        let decoder = DecoderManager()
        defer { decoder.invalidate() }
        let config = try XCTUnwrap(RemoteAVCConfiguration(remoteAVCConfig))
        decoder.replaceAVCFormatForTesting = { _, _ in true }
        XCTAssertTrue(decoder.configureH264(sps: config.sps, pps: config.pps))
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        decoder.setMailboxClockForTesting(to: 10)
        var submitted = [UInt32]()
        decoder.submitDecodeForTesting = { submitted.append($0); return pixel }
        let sets = Data([0,0,0,13]) + config.sps + Data([0,0,0,4]) + config.pps
        let idr = Data([0,0,0,3,101,184,74])
        let delta = Data([0,0,0,5,65,226,40,7,140])
        for header: UInt8 in [6, 10, 11, 12] {
            let extra = Data([0,0,0,1,header])
            XCTAssertNil(LengthPrefixedNALScanner.ranges(in: extra + delta))
            let unit = header == 6 ? sets + extra + idr : delta + extra
            XCTAssertTrue(config.accepts(unit, restart: header == 6))
            decoder.processInputData(unit, sequence: UInt32(header), isIDR: header == 6,
                isLengthPrefixed: true, receivedAt: 10, phoneCodec: .h264)
            decoder.sessionQueueForTesting.sync {}
        }
        XCTAssertEqual(submitted, [6, 10, 11, 12])
        for header: UInt8 in [0x41, 0x65, 0x67, 0x68, 9, 0x66, 0x86] {
            let empty = Data([0,0,0,1,header])
            XCTAssertFalse(config.accepts(empty + delta, restart: false))
            decoder.processInputData(sets + empty, sequence: UInt32(header), isIDR: true,
                isLengthPrefixed: true, receivedAt: 10, phoneCodec: .h264)
            decoder.sessionQueueForTesting.sync {}
        }
        XCTAssertEqual(submitted, [6, 10, 11, 12])
    }

    func testRemoteAVCStaleSuccessfulDecodeCannotUnlockReconnectedDecoder() throws {
        let decoder = DecoderManager()
        defer { decoder.invalidate() }
        let config = try XCTUnwrap(RemoteAVCConfiguration(remoteAVCConfig))
        decoder.replaceAVCFormatForTesting = { _, _ in true }
        XCTAssertTrue(decoder.configureH264(sps: config.sps, pps: config.pps))
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        decoder.setMailboxClockForTesting(to: 100)
        decoder.onFrameDecoded = { _, _, _ in XCTFail("Stale frame escaped") }
        decoder.submitDecodeForTesting = { _ in
            decoder.beginSession(generation: 99)
            return pixel
        }
        decoder.processInputData(Data([0,0,0,3,101,184,74]), sequence: 2, isIDR: true,
                                 isLengthPrefixed: true, receivedAt: 100)
        decoder.sessionQueueForTesting.sync {}
        decoder.submitDecodeForTesting = nil
        XCTAssertEqual(decoder.currentSessionGeneration, 99)
        XCTAssertFalse(decoder.hasDecodedAVCRootForTesting)
        decoder.invalidate()
        XCTAssertTrue(decoder.usingHEVCForTesting)
    }

    func testRemoteAVCWriterPreparesBeforeACKAndRejectsUnavailableDecoder() throws {
        for ready in [false, true] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let network = NetworkManager(userDefaults: defaults)
            defer { network.stopForTesting() }
            let sent = expectation(description: "AVC decoder ACK")
            var writes = [Data]()
            var prepared = false
            network.controlSendForAudioTesting = { bytes, done in
                writes.append(bytes)
                if bytes[5] == 137 {
                    XCTAssertTrue(prepared)
                    sent.fulfill()
                }
                done(nil)
            }
            let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            network.beginTransferWriterForTesting()
            network.decoderForTesting.replaceAVCFormatForTesting = { _, _ in prepared = true; return ready }
            network.beginRemoteMonitorForTesting(acceptedFeatures: 0x04000003, requestUDP: true, offerAVC: true)
            network.requestCurrentSettingsForTesting(generation: owner.generation)
            network.receiveCaptureTargetWireForTesting(type: .videoConfigV2, payload: remoteAVCConfig,
                                                       generation: owner.generation, connection: owner.connection)
            wait(for: [sent], timeout: 2)
            let controls = writes.filter { $0[5] >= 135 }
            XCTAssertEqual(controls.map { $0[5] }, [135,137])
            XCTAssertEqual(controls.first.map { Data($0.dropFirst(16)) }, RemoteAVCConfiguration.preferences)
            let ack = try XCTUnwrap(controls.last)
            XCTAssertEqual(ack[22], ready ? 0 : 2)
            XCTAssertEqual(ack[24], 9)
            XCTAssertFalse(writes.contains { $0[5] == WireMessageType.settingsGet.rawValue || $0[5] == 126 })
            guard ready else { continue }
            network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: 1,
                desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
            let config = try XCTUnwrap(RemoteAVCConfiguration(remoteAVCConfig))
            let sets = Data([0,0,0,13]) + config.sps + Data([0,0,0,4]) + config.pps
            let restart = sets + Data([0,0,0,244,101,184,74]) + Data(repeating: 39, count: 240) + Data([128])
            var decoded: UInt64?
            network.captureTargetDecodeForTesting = { _, _, decoder in decoded = decoder }
            network.receiveCaptureTargetWireForTesting(type: .video, payload: restart, flags: 3, sequence: 23,
                                                       generation: owner.generation, connection: owner.connection)
            let generation = try XCTUnwrap(decoded)
            XCTAssertFalse(network.remoteInputReadyForTesting)
            let size = CGSize(width: 320, height: 192)
            network.recordCapturePresentation(sequence: 23, generation: generation &+ 1, sourceSize: size)
            network.recordCapturePresentation(sequence: 24, generation: generation, sourceSize: size)
            XCTAssertFalse(network.remoteInputReadyForTesting)
            network.recordCapturePresentation(sequence: 23, generation: generation, sourceSize: size)
            XCTAssertTrue(network.remoteInputReadyForTesting)
        }
    }
    #endif
}
