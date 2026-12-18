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

/// After a connection error — above all a message decoding failure — the inbound byte stream can no
/// longer be trusted, so a Logoff written then is never answered in a form the decoder can read. The
/// connection used to close WITH a Logoff and wait for that answer: the channel stayed open, and
/// `OracleClient`'s pool, which learns of a dead connection only through its channel's close future,
/// kept leasing it. Observed live (2026-12-16 onward): 20-47 leases per incident failed with
/// `clientClosesConnection` over 20-90 s after one decoding failure.
@Suite(.timeLimit(.minutes(5))) struct DecodeErrorCloseTests {

    /// Stands in for `OracleMessageDecodingError`, which `ByteToMessageHandler` passes to
    /// `errorCaught` when the decoder throws.
    struct DecodingFailure: Error {}

    private func statement(
        _ sql: OracleStatement = "SELECT 1 FROM dual"
    ) -> (StatementContext, EventLoopPromise<OracleRowStream>) {
        let promise = EmbeddedEventLoop().makePromise(of: OracleRowStream.self)
        promise.fail(OracleSQLError.uncleanShutdown)  // we don't care about the error at all.
        return (StatementContext(statement: sql, promise: promise), promise)
    }

    /// Waits, bounded, for the channel to close.
    private func closes(_ channel: NIOAsyncTestingChannel) async -> Bool {
        for _ in 0..<200 where channel.isActive {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return !channel.isActive
    }

    private func fireDecodingFailure(into channel: NIOAsyncTestingChannel) async throws {
        try await channel.pipeline
            .context(handlerType: ByteToMessageHandler<OracleBackendMessageDecoder>.self)
            .map { $0.fireErrorCaught(DecodingFailure()) }
            .get()
    }

    @Test func aConnectionErrorDuringAStatementClosesWithoutALogoff() throws {
        let (context, promise) = self.statement()
        var state = ConnectionStateMachine.readyForStatement()
        _ = state.enqueue(task: .statement(context))
        let action = state.errorHappened(.connectionError(underlying: DecodingFailure()))
        guard case .failStatement(let failed, _, let cleanup) = action else {
            Issue.record("expected .failStatement, got \(action)")
            return
        }
        #expect(failed.futureResult === promise.futureResult)
        #expect(try #require(cleanup).action == .closeWithoutLogoff)
        #expect(state.readyForStatementReceived() == .wait)
    }

    @Test func aDecodingFailureWhileReadyClosesWithoutALogoff() throws {
        var state = ConnectionStateMachine.readyForStatement()
        guard
            case .closeConnectionAndCleanup(let cleanup) = state.errorHappened(
                .connectionError(underlying: DecodingFailure()))
        else {
            Issue.record("expected .closeConnectionAndCleanup")
            return
        }
        #expect(cleanup.action == .closeWithoutLogoff)
    }

    // An unexpected (but decodable) message keeps the stream in sync, so it still logs off.
    @Test func anUnexpectedMessageStillLogsOff() throws {
        let (context, _) = self.statement()
        var state = ConnectionStateMachine.readyForStatement()
        _ = state.enqueue(task: .statement(context))
        let action = state.errorHappened(
            .unexpectedBackendMessage(.status(.init(callStatus: 0, endToEndSequenceNumber: 0))))
        guard case .failStatement(_, _, let cleanup) = action else {
            Issue.record("expected .failStatement, got \(action)")
            return
        }
        #expect(try #require(cleanup).action == .close)
    }

    // Through a real channel handler: the statement fails with the connection error, the channel
    // closes, and nothing — no Logoff — is written after the Execute.
    @Test func aDecodingFailureClosesTheChannel() async throws {
        let (connection, channel) = try await makeAsyncTestingConnection()

        async let result = connection.execute("SELECT 1 FROM dual")
        #expect(try await channel.waitForOutboundWrite(as: OracleFrontendMessage.self) == .execute)
        try await self.fireDecodingFailure(into: channel)

        do {
            _ = try await result
            Issue.record("the statement must fail")
        } catch let error as OracleSQLError {
            #expect(error.code == .connectionError)
        }
        #expect(await closes(channel), "the channel must close")
        #expect(connection.isClosed)
        #expect(try await channel.readOutbound(as: OracleFrontendMessage.self) == nil)
    }
}
