import FirebaseFirestore
import Foundation
import os

/// 부모가 바꾼 제한이 아이 폰에 걸렸는지 확인한다. 전체 잠금 카드(`LockCardViewModel`)와 사용 시간 화면
/// (`LimitsViewModel`)이 함께 쓴다. 정본은 안드로이드 `guardian/ChildApply.kt`.
///
/// 아이 폰은 설정 문서를 지켜보고 있어 명령 없이도 곧 반영하지만, "저장했다"와 "걸렸다"는 다르다.
/// `query_usage` 를 보내면 아이 폰이 설정을 다시 읽고 권한 상태를 올린 뒤 완료라고 답하므로, 왕복 한 번으로
/// 둘 다 확인된다.
@MainActor
struct ChildApply {

    nonisolated static let sendTimeoutMillis: Int64 = 15_000
    nonisolated static let answerTimeoutMillis: Int64 = 60_000

    /// 아이 폰의 대답. `none` 은 못 보냈거나, 대답이 없거나, 실패한 것.
    enum Answer: Equatable, Sendable { case done, outdated, none }

    struct Outcome: Equatable, Sendable {
        let answer: Answer
        var usage: UsageDoc? = nil
    }

    typealias CommandSend = @Sendable (String, String, String, [String: String]) async throws -> String
    typealias CommandObserve = @Sendable (
        String, String, String, @escaping (CommandDoc) -> Void, @escaping (Error) -> Void
    ) -> ListenerRegistration
    typealias UsageFetch = @Sendable (String, String) async throws -> UsageDoc?
    typealias Sleep = @Sendable (Int64) async -> Void

    let familyId: String
    let childUid: String
    let usageFetch: UsageFetch
    let commandSend: CommandSend
    let commandObserve: CommandObserve
    let sleep: Sleep
    /// 대답을 듣는 리스너를 붙였을 때. 화면이 닫힐 때 바로 뗄 수 있게 부른 쪽이 받아 둔다.
    var listenerOpened: (ListenerRegistration) -> Void = { _ in }

    /// 아이 폰에 오늘 사용 시간을 올려 달라고 하고, 대답이 오면 그 기록을 읽는다.
    func refreshUsage() async -> Outcome {
        let answer = await sendAndWait(CommandType.queryUsage)
        guard answer == .done else { return Outcome(answer: answer) }
        do {
            return Outcome(answer: .done, usage: try await usageFetch(familyId, childUid))
        } catch {
            Self.logger.warning("사용 기록 읽기 실패: \(error.localizedDescription)")
            return Outcome(answer: .none)
        }
    }

    /// 명령을 보내고 아이 폰의 대답을 기다린다. 듣는 동안만 리스너를 붙이고 반드시 뗀다 — 부른 쪽의
    /// `Task` 가 취소되면 스트림이 끝나면서 같은 `defer` 를 지난다.
    private func sendAndWait(_ type: String) async -> Answer {
        let send = commandSend
        let family = familyId
        let child = childUid
        let commandId: String
        do {
            guard let id = try await firstToFinish(timeoutMillis: Self.sendTimeoutMillis, sleep: sleep, operation: {
                try await send(family, child, type, [:])
            }) else { return .none }
            commandId = id
        } catch {
            Self.logger.warning("명령 실패: \(type, privacy: .public) \(error.localizedDescription)")
            return .none
        }
        guard !Task.isCancelled else { return .none }

        let (stream, continuation) = AsyncStream<Answer>.makeStream()
        let registration = commandObserve(family, child, commandId, { @Sendable command in
            if command.state == CommandState.done {
                continuation.yield(.done)
                continuation.finish()
            } else if command.state == CommandState.failed {
                continuation.yield(command.error == CommandType.errorUnknownType ? .outdated : .none)
                continuation.finish()
            }
        }, { @Sendable _ in
            continuation.yield(.none)
            continuation.finish()
        })
        listenerOpened(registration)
        let wait = sleep
        let timeout = Task {
            await wait(Self.answerTimeoutMillis)
            continuation.yield(.none)
            continuation.finish()
        }
        defer {
            timeout.cancel()
            registration.remove()
        }
        for await answer in stream { return answer }
        return .none
    }

    nonisolated private static let logger = Logger(subsystem: "com.kidcare.family", category: "ChildApply")
}
