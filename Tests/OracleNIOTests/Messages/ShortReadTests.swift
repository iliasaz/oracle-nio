//===----------------------------------------------------------------------===//
//
// This source file is part of the OracleNIO open source project
//
// Copyright (c) 2026 Timo Zacherl and the OracleNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE for license information
// See CONTRIBUTORS.md for the list of OracleNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import NIOCore
import NIOEmbedded
import Testing

@testable import OracleNIO

/// Fork issue 16: TNS decoding is per packet, so any field of any message can be the first byte
/// of the next packet. A decoder that reads such a field as absent or zero accepts the message as
/// complete and leaves the field's bytes to be decoded as the next message ID; one that skips with
/// a bare `moveReaderIndex(forwardBy:)` traps instead. Observed live (memento-graph, 2026-12-18):
/// after fork issue 13 a 26ai reply still split right before a trailing `00`, and the next packet
/// failed with "Received a message with messageID '0'".
///
/// Two properties, per decoder and for whole replies:
/// - every strict prefix of a valid message asks for more data (never decodes, never traps);
/// - a reply decodes to the same messages wherever it is split into two packets.
@Suite(.timeLimit(.minutes(5))) struct ShortReadTests {

    // MARK: Helpers

    private static func isNeedMoreData(_ error: any Error) -> Bool {
        if error is MissingDataDecodingError.Trigger { return true }
        if let partial = error as? OraclePartialDecodingError {
            return partial.category == .expectedAtLeastNRemainingBytes
        }
        return false
    }

    /// Every strict prefix of `bytes` must ask for more data; the whole of it must decode and
    /// consume every byte.
    private static func expectEveryPrefixNeedsMoreData<T>(
        _ bytes: [UInt8],
        sourceLocation: SourceLocation = #_sourceLocation,
        _ decode: (inout ByteBuffer) throws -> T
    ) {
        for length in 0..<bytes.count {
            var buffer = ByteBuffer(bytes: bytes[0..<length])
            do {
                let value = try decode(&buffer)
                Issue.record(
                    "a \(length)-byte prefix of \(bytes.count) decoded as complete: \(value)",
                    sourceLocation: sourceLocation)
            } catch {
                #expect(
                    Self.isNeedMoreData(error),
                    "a \(length)-byte prefix failed with \(error) instead of asking for more data",
                    sourceLocation: sourceLocation)
            }
        }
        var whole = ByteBuffer(bytes: bytes)
        #expect(throws: Never.self, sourceLocation: sourceLocation) { _ = try decode(&whole) }
        #expect(whole.readableBytes == 0, "bytes left after the whole message", sourceLocation: sourceLocation)
    }

    private static func context(
        _ sql: String = "SELECT ID FROM T",
        options: StatementOptions = .init(),
        capabilities: Capabilities = .init()
    ) -> OracleBackendMessageDecoder.Context {
        let context = OracleBackendMessageDecoder.Context(capabilities: capabilities)
        let promise = EmbeddedEventLoop().makePromise(of: OracleRowStream.self)
        promise.fail(StatementContext.TestComplete())
        context.statementContext = StatementContext(
            statement: OracleStatement(unsafeSQL: sql), options: options,
            logger: OracleConnection.noopLogger, promise: promise)
        return context
    }

    // MARK: Messages (payloads, after the message ID byte)

    /// RowHeader: flags, requests, iteration, iterations, buffer length, bit vector count 0,
    /// rxhrid count 0 -- the trailing `00` the live reply split before.
    static let rowHeader: [UInt8] = [0x00, 0x01, 0x01, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00]
    /// RowHeader with a one-byte bit vector and a two-byte rxhrid.
    static let rowHeaderWithBitVectorAndRxhrid: [UInt8] = [
        0x00, 0x01, 0x01, 0x00, 0x01, 0x01, 0x00,
        0x01, 0x01, 0x01, 0xFF,  // bit vector: count 1, repeated length, the byte
        0x01, 0x02, 0x02, 0xAA, 0xBB,  // rxhrid: count 2, chunk of 2
    ]
    /// Status: call status 1, end-to-end sequence number 0xa59d.
    static let status: [UInt8] = [0x01, 0x01, 0x02, 0xA5, 0x9D]
    /// One NUMBER column named ID, at TTC field version 24 (every optional field present).
    static let describeInfo: [UInt8] = [
        0x00,  // chunked prefix (empty)
        0x00,  // max row size
        0x01, 0x01, 0x01,  // column count 1, then one skipped byte
        0x02, 0x00, 0x00, 0x00,  // NUMBER, flags, precision, scale
        0x01, 0x16, 0x00, 0x00,  // buffer size 22, max array elements, cont flags
        0x00, 0x00, 0x00, 0x00,  // OID count, version, charset id, csfrm
        0x01, 0x16, 0x00, 0x01, 0x00,  // size 22, oaccolid, nulls allowed, v7 name length
        0x01, 0x02, 0x02, 0x49, 0x44,  // name "ID"
        0x00, 0x00, 0x01, 0x01, 0x00,  // type schema, type name, position 1, uds flag
        0x00, 0x00, 0x00,  // domain schema, domain name, annotations
        0x00, 0x00, 0x00,  // vector dimensions, format, flags
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00,  // current date, dcbflag, dcbmdbz, dcbmnpr, dcbmxpr, dcbqcky
    ]
    /// ORA-01403 with row count 1 and no ROWID, as the second live reply carried it.
    static let noDataFound: [UInt8] =
        [0x01, 0x01, 0x02, 0xA5, 0x9D, 0x01, 0x01, 0x02, 0x05, 0x7B, 0x00, 0x00, 0x01, 0x0A, 0x00,
         0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00,
         0x00, 0x00, 0x43, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x05, 0x7B, 0x01, 0x01, 0x01,
         0x03, 0x00, 0x19] + Array("ORA-01403: no data found\n".utf8)
    /// The same error with a two-byte logical rowid (oerrdd).
    static let noDataFoundWithLogicalRowID: [UInt8] =
        Array(noDataFound[0..<35]) + [0x01, 0x02, 0x02, 0xAA, 0xBB] + Array(noDataFound[36...])  // byte 35 is the oerrdd count
    /// sessRet piggyback, one key/value pair, session flags 0.
    static let sessRetPiggyback: [UInt8] = [
        0x04,  // sessRet
        0x00, 0x00, 0x00,  // number and length of DTYs
        0x00, 0x01, 0x00,  // one element, skipped length
        0x00, 0x01, 0x01, 0x6B,  // key "k"
        0x00, 0x01, 0x01, 0x76,  // value "v"
        0x00, 0x00,  // flags
        0x00, 0x00, 0x00, 0x00,  // session flags
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00,  // session id, serial number
    ]
    static let syncPiggyback: [UInt8] = [
        0x05, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00,
        0x00, 0x01, 0x01, 0x6B, 0x00, 0x01, 0x01, 0x76, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    ]
    static let ltxIDPiggyback: [UInt8] = [0x07, 0x00, 0x00, 0x00, 0x02, 0xAA, 0xBB]
    static let osPidMtsPiggyback: [UInt8] = [0x02, 0x00, 0x01, 0x02, 0xAA, 0xBB]
    /// One bind (OUT), with a one-byte fast-fetch bit vector and a two-byte ROWID.
    static let inOutVector: [UInt8] = [
        0x00, 0x01, 0x01, 0x00, 0x00, 0x00,  // flag, requests 1, iterations 0, this time, uac length
        0x01, 0x01, 0xFF, 0x01, 0x02, 0xAA, 0xBB,  // bit vector, ROWID
        0x20,  // direction
    ]
    /// A query's return parameters: one al8o4l, no al8txl, one key/value pair, nothing trailing.
    static let queryParameter: [UInt8] = [
        0x01, 0x01, 0x00, 0x00,  // one al8o4l (skipped), al8txl 0
        0x01, 0x01,  // one pair
        0x01, 0x03, 0x03, 0x41, 0x42, 0x43,  // key "ABC"
        0x01, 0x02, 0x02, 0xAA, 0xBB,  // value (skipped)
        0x00, 0x00,  // keyword number, trailing count
    ]
    static let queryParameterRowCounts: [UInt8] = queryParameter + [0x01, 0x02, 0x01, 0x07, 0x01, 0x09]
    /// Authentication parameters: one key/value pair.
    static let authParameter: [UInt8] = [
        0x01, 0x01, 0x00, 0x01, 0x4B,  // one pair, skipped UB4, key "K"
        0x01, 0x01, 0x01, 0x56, 0x00,  // value length, value "V", flags
    ]
    static let dataTypes: [UInt8] = [0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]

    // MARK: Every prefix asks for more data

    @Test func rowHeader() {
        Self.expectEveryPrefixNeedsMoreData(Self.rowHeader) {
            try OracleBackendMessage.RowHeader.decode(from: &$0, context: Self.context())
        }
        Self.expectEveryPrefixNeedsMoreData(Self.rowHeaderWithBitVectorAndRxhrid) {
            try OracleBackendMessage.RowHeader.decode(from: &$0, context: Self.context())
        }
    }

    @Test func status() {
        Self.expectEveryPrefixNeedsMoreData(Self.status) {
            try OracleBackendMessage.Status.decode(from: &$0, context: Self.context())
        }
    }

    @Test func describeInfo() {
        Self.expectEveryPrefixNeedsMoreData(Self.describeInfo) {
            try DescribeInfo.decode(from: &$0, context: Self.context())
        }
    }

    @Test func backendError() {
        var capabilities = Capabilities()
        capabilities.ttcFieldVersion = Constants.TNS_CCAP_FIELD_VERSION_MAX
        Self.expectEveryPrefixNeedsMoreData(Self.noDataFound) {
            try BackendError.decode(from: &$0, context: Self.context(capabilities: capabilities))
        }
        Self.expectEveryPrefixNeedsMoreData(Self.noDataFoundWithLogicalRowID) {
            try BackendError.decode(from: &$0, context: Self.context(capabilities: capabilities))
        }
    }

    @Test(arguments: [
        ShortReadTests.sessRetPiggyback, ShortReadTests.syncPiggyback,
        ShortReadTests.ltxIDPiggyback, ShortReadTests.osPidMtsPiggyback,
    ])
    func serverSidePiggyback(bytes: [UInt8]) {
        Self.expectEveryPrefixNeedsMoreData(bytes) {
            try OracleBackendMessage.ServerSidePiggyback.decode(from: &$0, context: Self.context())
        }
    }

    @Test func inOutVector() {
        Self.expectEveryPrefixNeedsMoreData(Self.inOutVector) {
            try OracleBackendMessage.InOutVector.decode(from: &$0, context: Self.context())
        }
    }

    @Test func queryParameter() {
        Self.expectEveryPrefixNeedsMoreData(Self.queryParameter) {
            try OracleBackendMessage.QueryParameter.decode(from: &$0, context: Self.context())
        }
        var options = StatementOptions()
        options.arrayDMLRowCounts = true
        Self.expectEveryPrefixNeedsMoreData(Self.queryParameterRowCounts) {
            try OracleBackendMessage.QueryParameter.decode(
                from: &$0, context: Self.context("INSERT INTO T VALUES (1)", options: options))
        }
    }

    @Test func authParameter() {
        Self.expectEveryPrefixNeedsMoreData(Self.authParameter) {
            try OracleBackendMessage.Parameter.decode(
                from: &$0, context: OracleBackendMessageDecoder.Context(capabilities: .init()))
        }
    }

    @Test func dataTypes() {
        Self.expectEveryPrefixNeedsMoreData(Self.dataTypes) {
            try OracleBackendMessage.DataTypes.decode(from: &$0, context: Self.context())
        }
    }

    // MARK: A reply decodes the same wherever it is split

    private static func dataPacket(_ payload: ArraySlice<UInt8>, last: Bool) -> ByteBuffer {
        var packet = ByteBuffer()
        packet.writeInteger(UInt32(8 + 2 + payload.count))  // large-SDU length
        packet.writeInteger(UInt8(6))  // DATA
        packet.writeInteger(UInt8(0))  // flags
        packet.writeInteger(UInt16(0))  // header checksum
        packet.writeInteger(last ? Constants.TNS_DATA_FLAGS_END_OF_REQUEST : UInt16(0))
        packet.writeBytes(payload)
        return packet
    }

    private static func decode(
        _ packets: [ByteBuffer], context: OracleBackendMessageDecoder.Context
    ) throws -> [OracleBackendMessage] {
        let channel = EmbeddedChannel(
            handler: ByteToMessageHandler(OracleBackendMessageDecoder(context: context)))
        defer { _ = try? channel.finish() }
        for packet in packets { try channel.writeInbound(packet) }
        var messages: [OracleBackendMessage] = []
        while let containers = try channel.readInbound(as: OracleBackendMessageDecoder.InboundOut.self) {
            for container in containers { messages.append(contentsOf: container.messages) }
        }
        return messages
    }

    private static func expectDecodesTheSameWhereverSplit(
        _ reply: [UInt8],
        sourceLocation: SourceLocation = #_sourceLocation,
        context makeContext: () -> OracleBackendMessageDecoder.Context
    ) throws {
        let whole = try Self.decode([Self.dataPacket(reply[...], last: true)], context: makeContext())
        #expect(!whole.isEmpty, sourceLocation: sourceLocation)
        for split in 1..<reply.count {
            do {
                let parts = try Self.decode(
                    [Self.dataPacket(reply[..<split], last: false), Self.dataPacket(reply[split...], last: true)],
                    context: makeContext())
                #expect(parts == whole, "split at byte \(split) of \(reply.count)", sourceLocation: sourceLocation)
            } catch {
                Issue.record("split at byte \(split) of \(reply.count): \(error)", sourceLocation: sourceLocation)
            }
        }
    }

    private static var largeSDU: Capabilities {
        var capabilities = Capabilities()
        capabilities.protocolVersion = Constants.TNS_VERSION_DESIRED
        capabilities.supportsEndOfRequest = true
        return capabilities
    }

    /// A one-row query: describe info, row header, row data, ORA-01403, end of response.
    @Test func aQueryReplyDecodesTheSameWhereverSplit() throws {
        let reply: [UInt8] =
            [0x10] + Self.describeInfo + [0x06] + Self.rowHeader + [0x07, 0x02, 0xC1, 0x02]
            + [0x04] + Self.noDataFound + [0x1D]
        try Self.expectDecodesTheSameWhereverSplit(reply) { Self.context(capabilities: Self.largeSDU) }
    }

    /// A one-row query whose return parameters (session state, e.g. CURRENT_SCHEMA) come right
    /// before ORA-01403, as an execute reply carries them.
    static let queryReplyWithReturnParameters: [UInt8] =
        [0x10] + describeInfo + [0x06] + rowHeader + [0x07, 0x02, 0xC1, 0x02]
        + [0x08] + queryParameter + [0x04] + noDataFound + [0x1D]

    @Test func aQueryReplyWithReturnParametersDecodesTheSameWhereverSplit() throws {
        try Self.expectDecodesTheSameWhereverSplit(Self.queryReplyWithReturnParameters) {
            Self.context(capabilities: Self.largeSDU)
        }
    }

    /// The live signature: the reply split right before the return parameters' trailing count, so
    /// the second packet is `00`, ORA-01403, end of response -- the shape both live second
    /// packets had. Before fork issue 16 the count was read as absent and the second packet failed
    /// with "Received a message with messageID '0'".
    @Test func theLiveSplitBeforeTheReturnParametersTrailingCountDecodes() throws {
        let reply = Self.queryReplyWithReturnParameters
        let split = reply.count - 1 - (1 + Self.noDataFound.count) - 1  // before the trailing 00
        #expect(Array(reply[split..<(split + 2)]) == [0x00, 0x04])
        let whole = try Self.decode(
            [Self.dataPacket(reply[...], last: true)], context: Self.context(capabilities: Self.largeSDU))
        let parts = try Self.decode(
            [Self.dataPacket(reply[..<split], last: false), Self.dataPacket(reply[split...], last: true)],
            context: Self.context(capabilities: Self.largeSDU))
        #expect(parts == whole)
    }

    /// The same, opened by a session-state piggyback and with a bit vector and an rxhrid.
    @Test func aPiggybackedQueryReplyDecodesTheSameWhereverSplit() throws {
        let reply: [UInt8] =
            [0x17] + Self.sessRetPiggyback + [0x10] + Self.describeInfo
            + [0x06] + Self.rowHeaderWithBitVectorAndRxhrid + [0x07, 0x02, 0xC1, 0x02]
            + [0x04] + Self.noDataFoundWithLogicalRowID + [0x1D]
        try Self.expectDecodesTheSameWhereverSplit(reply) { Self.context(capabilities: Self.largeSDU) }
    }

    /// `INSERT … RETURNING ID INTO :1`: the out-bind row, ORA-01403, end of response (fork issue 13).
    @Test func aReturningReplyDecodesTheSameWhereverSplit() throws {
        let reply: [UInt8] = [0x07, 0x01, 0x01, 0x02, 0xC1, 0x02, 0x00] + [0x04] + Self.noDataFound + [0x1D]
        try Self.expectDecodesTheSameWhereverSplit(reply) {
            var binds = OracleBindings()
            binds.append(OracleRef(dataType: .number), bindName: "1", isReturning: true)
            let context = OracleBackendMessageDecoder.Context(capabilities: Self.largeSDU)
            context.statementContext = StatementContext(
                statement: OracleStatement(
                    unsafeSQL: "INSERT INTO T (A) VALUES (1) RETURNING ID INTO :1", binds: binds))
            return context
        }
    }
}
