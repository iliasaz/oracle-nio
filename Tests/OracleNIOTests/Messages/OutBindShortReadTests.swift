//===----------------------------------------------------------------------===//
//
// This source file is part of the OracleNIO open source project
//
// Copyright (c) 2024 Timo Zacherl and the OracleNIO project authors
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

private typealias RowData = OracleBackendMessage.RowData

/// An out-bind row (`RETURNING … INTO`, a PL/SQL OUT bind) carries a UB4 row count per returning
/// bind and an SB4 "actual bytes" after every value. TNS decoding is per packet, so either field can
/// land in the NEXT packet. Both were read with `?? 0`: a missing field decoded as zero, the row was
/// accepted as complete, and the field's byte was left at the head of the next packet, where it was
/// read as a message ID. The SB4 case was observed live (2026-12-16, a 26ai ADB): the next packet
/// began `00 04 …`, and decoding failed with "Received a message with messageID '0'".
@Suite(.timeLimit(.minutes(5))) struct OutBindShortReadTests {

    /// `INSERT … RETURNING ID INTO :1`, one NUMBER out-bind.
    private static func returningContext(
        capabilities: Capabilities = .init()
    ) -> OracleBackendMessageDecoder.Context {
        var binds = OracleBindings()
        binds.append(OracleRef(dataType: .number), bindName: "1", isReturning: true)
        let statement = OracleStatement(
            unsafeSQL: "INSERT INTO T (A) VALUES (1) RETURNING ID INTO :1", binds: binds)
        let context = OracleBackendMessageDecoder.Context(capabilities: capabilities)
        context.statementContext = StatementContext(statement: statement)
        return context
    }

    /// `BEGIN :1 := 1; END;`, one NUMBER OUT bind (the non-returning out-bind path).
    private static func plsqlContext() -> OracleBackendMessageDecoder.Context {
        var binds = OracleBindings()
        binds.append(OracleRef(dataType: .number), bindName: "1", isReturning: false)
        let statement = OracleStatement(unsafeSQL: "BEGIN :1 := 1; END;", binds: binds)
        let context = OracleBackendMessageDecoder.Context(capabilities: .init())
        context.statementContext = StatementContext(statement: statement)
        return context
    }

    // MARK: RowData, the two short reads

    @Test func returningRowWithoutActualBytesRequestsMoreData() {
        var buffer = ByteBuffer(bytes: [
            1, 1,  // row count: 1
            2, 0xC1, 0x02,  // NUMBER 1
            // SB4 actual bytes: in the next packet
        ])
        #expect(throws: MissingDataDecodingError.Trigger()) {
            try RowData.decode(from: &buffer, context: Self.returningContext())
        }
    }

    @Test func returningRowWithoutRowCountRequestsMoreData() {
        var buffer = ByteBuffer()  // the row count is in the next packet
        #expect(throws: MissingDataDecodingError.Trigger()) {
            try RowData.decode(from: &buffer, context: Self.returningContext())
        }
    }

    @Test func plsqlOutBindWithoutActualBytesRequestsMoreData() {
        var buffer = ByteBuffer(bytes: [
            2, 0xC1, 0x02,  // NUMBER 1
            // SB4 actual bytes: in the next packet
        ])
        #expect(throws: MissingDataDecodingError.Trigger()) {
            try RowData.decode(from: &buffer, context: Self.plsqlContext())
        }
    }

    @Test func completeReturningRowStillDecodes() throws {
        var buffer = ByteBuffer(bytes: [
            1, 1,  // row count: 1
            2, 0xC1, 0x02,  // NUMBER 1
            0,  // SB4 actual bytes: 0
        ])
        let row = try RowData.decode(from: &buffer, context: Self.returningContext())
        #expect(row == .init(columns: [.data(ByteBuffer(bytes: [2, 0xC1, 0x02]))]))
        #expect(buffer.readableBytes == 0)
    }

    @Test func returningRowWithZeroRowsStillDecodes() throws {
        var buffer = ByteBuffer(bytes: [0])  // row count: 0
        let row = try RowData.decode(from: &buffer, context: Self.returningContext())
        #expect(row == .init(columns: [.data(ByteBuffer(bytes: [0]))]))
        #expect(buffer.readableBytes == 0)
    }

    // MARK: The live response, through the packet decoder

    /// The second packet exactly as a 26ai ADB sent it (memento-graph on OMK, 2026-12-16T17:55:37Z):
    /// data flags END_OF_REQUEST, then the SB4 left over from the first packet's out-bind row (`00`),
    /// then ORA-01403 with row count 1, then END_OF_RESPONSE (`1d`).
    private static let liveSecondPacket =
        "00 00 00 58 06 20 00 00 20 00 00 04 01 01 02 cd 4f 01 01 02 05 7b 00 00 01 0a 00 03 00 00 00 00 00 03 25 40 31 00 00 03 04 eb cf 00 00 00 1d 00 00 00 00 00 00 02 05 7b 01 01 01 03 00 19 4f 52 41 2d 30 31 34 30 33 3a 20 6e 6f 20 64 61 74 61 20 66 6f 75 6e 64 0a 1d"

    /// A data packet that ends inside an out-bind row, just before its SB4.
    private static let firstPacket: [UInt8] = [
        0, 0, 0, 16,  // length (large SDU): 8 header + 2 data flags + 6 payload
        6, 0, 0, 0,  // type DATA, flags, header checksum
        0, 0,  // data flags
        7,  // message ID: row data
        1, 1,  // row count: 1
        2, 0xC1, 0x02,  // NUMBER 1
    ]

    @Test func liveSplitOutBindResponseDecodes() throws {
        var capabilities = Capabilities()
        capabilities.protocolVersion = Constants.TNS_VERSION_DESIRED  // large SDU lengths
        capabilities.supportsEndOfRequest = true
        let context = Self.returningContext(capabilities: capabilities)
        let channel = EmbeddedChannel(
            handler: ByteToMessageHandler(OracleBackendMessageDecoder(context: context)))
        defer { _ = try? channel.finish() }

        let second = try Array(hexString: Self.liveSecondPacket.replacing(" ", with: ""))
        #expect(second.count == 0x58)
        try channel.writeInbound(ByteBuffer(bytes: Self.firstPacket))
        try channel.writeInbound(ByteBuffer(bytes: second))

        var messages: [OracleBackendMessage] = []
        while let containers = try channel.readInbound(as: OracleBackendMessageDecoder.InboundOut.self) {
            for container in containers { messages.append(contentsOf: container.messages) }
        }
        #expect(messages.count == 2, "\(messages)")
        guard case .rowData(let row) = messages.first else {
            Issue.record("expected the out-bind row first, got \(messages)")
            return
        }
        #expect(row == .init(columns: [.data(ByteBuffer(bytes: [2, 0xC1, 0x02]))]))
        guard case .error(let error) = messages.last else {
            Issue.record("expected ORA-01403 last, got \(messages)")
            return
        }
        #expect(error.number == 1403)
        #expect(error.rowCount == 1)
        #expect(error.message == "ORA-01403: no data found")
    }
}
