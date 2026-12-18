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

/// A connection error that arrives while an async consumer waits for rows used to trap the process.
/// The channel handler failed the row stream before detaching it, and the row stream finished its
/// consumer before marking itself consumed. Finishing the consumer terminates the sequence, whose
/// delegate cancels the stream, which still looked live, so it called back into the handler. The
/// handler still held the stream, and the state machine, already closing, hit
/// `preconditionFailure("Tried to cancel stream without active statement")`. Observed live
/// (2026-12-17/18): memento-graph exited 133 four times in 20 hours, each time on a message
/// decoding failure.
@Suite(.timeLimit(.minutes(5))) struct StreamErrorReentrancyTests {

    /// Stands in for `OracleMessageDecodingError`, which `ByteToMessageHandler` passes to
    /// `errorCaught` when the decoder throws.
    struct DecodingFailure: Error {}

    private static let describeInfo = DescribeInfo(columns: [
        .init(
            name: "ID", dataType: .number, dataTypeSize: 0, precision: 11, scale: 127,
            bufferSize: 2, nullsAllowed: true, typeScheme: nil, typeName: nil,
            domainSchema: nil, domainName: nil, annotations: [:], vectorDimensions: nil,
            vectorFormat: nil)
    ])

    @Test func aDecodingFailureWhileAConsumerWaitsFailsTheConsumerWithoutTrapping() async throws {
        let (connection, channel) = try await makeAsyncTestingConnection()

        async let result = connection.execute("SELECT 1 FROM dual")
        #expect(try await channel.waitForOutboundWrite(as: OracleFrontendMessage.self) == .execute)
        // describe info + row header: the statement succeeds and hands back its row stream
        try await injectBackendMessages(
            [.describeInfo(Self.describeInfo), .rowHeader(.init())], into: channel)
        let rows = try await result

        // an async consumer waiting for the first row
        let consumer = Task {
            var iterator = rows.makeAsyncIterator()
            return try await iterator.next()
        }
        try await Task.sleep(for: .milliseconds(100))

        try await channel.pipeline
            .context(handlerType: ByteToMessageHandler<OracleBackendMessageDecoder>.self)
            .map { $0.fireErrorCaught(DecodingFailure()) }
            .get()

        do {
            _ = try await consumer.value
            Issue.record("the consumer must see the connection error")
        } catch let error as OracleSQLError {
            #expect(error.code == .connectionError)
        }
        // The connection is now closing. Depending on the cleanup path it either closed the
        // channel already or wrote a Logoff and waits for its answer: give that answer, so the
        // connection is never deinitialized open. Every wait is bounded, so a regression fails
        // instead of hanging the run.
        // The cleanup fires the error down the pipeline too; the testing channel would rethrow it
        // from the next call, so take it here.
        try? await channel.throwIfErrorCaught()
        var sawLogoff = false
        while let message = try await channel.readOutbound(as: OracleFrontendMessage.self) {
            if message == .logoff { sawLogoff = true }
        }
        if sawLogoff {
            try await channel.writeInbound(
                OracleBackendMessageDecoder.Container(messages: [
                    .status(.init(callStatus: 0, endToEndSequenceNumber: 0))
                ]))
        }
        for _ in 0..<200 where channel.isActive {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(connection.isClosed, "the connection must close after the decoding failure")
    }
}
