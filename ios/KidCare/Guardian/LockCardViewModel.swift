import FirebaseFirestore
import Foundation

/// 관리 탭 맨 위의 "전체 잠금" 카드의 판단. 누르면 곧바로 나간다. 정본은 안드로이드 `guardian/LockCard.kt`.
///
/// 카드의 모양은 **서버에 저장된 값**을 따라간다(문서를 지켜본다). 아이 폰에 실제로 걸렸는지는 아래 상태 줄이
/// 따로 말한다(`ChildApply`).
@Observable
@MainActor
final class LockCardViewModel {

    typealias LimitsObserve = @Sendable (
        String, String, @escaping (LimitsDoc) -> Void, @escaping (Error) -> Void
    ) -> ListenerRegistration

    let familyId: String
    let childUid: String?

    private(set) var doc: LimitsDoc?
    private(set) var 바쁨 = false
    private(set) var 상태_문구: String?
    private var 멤버가_아이폰 = false
    /// "30분 풀어주기"가 끝나는 순간 화면이 다시 그려지게 시각을 상태로 든다.
    private var 지금: Int64 = 0

    private let platforms: ChildPlatformStore
    private let 읽기_전용: Bool
    private let limitsObserve: LimitsObserve
    private let memberFetch: @Sendable (String, String) async throws -> MemberDoc?
    private let usageFetch: ChildApply.UsageFetch
    private let lockSave: @Sendable (String, String, Bool) async throws -> Void
    private let commandSend: ChildApply.CommandSend
    private let commandObserve: ChildApply.CommandObserve
    private let deviceNow: @Sendable () -> Int64
    private let sleep: ChildApply.Sleep

    @ObservationIgnored private var 시작함 = false
    @ObservationIgnored private var 닫혔다 = false
    @ObservationIgnored private var listeners: [ListenerRegistration] = []
    @ObservationIgnored private var 만료_작업: Task<Void, Never>?
    @ObservationIgnored private var 폰_종류_작업: Task<Void, Never>?

    init(
        familyId: String,
        childUid: String?,
        platforms: ChildPlatformStore = ChildPlatformStore(),
        읽기_전용: Bool = ReadOnlyCheck.isOn,
        limitsObserve: @escaping LimitsObserve = LimitRepository.observeLimits,
        memberFetch: @escaping @Sendable (String, String) async throws -> MemberDoc? = FamilyRepository.fetchMember,
        usageFetch: @escaping ChildApply.UsageFetch = LimitRepository.fetchUsage,
        lockSave: @escaping @Sendable (String, String, Bool) async throws -> Void = LimitRepository.setLocked,
        commandSend: @escaping ChildApply.CommandSend = CommandRepository.send,
        commandObserve: @escaping ChildApply.CommandObserve = CommandRepository.observeOne,
        deviceNow: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        sleep: @escaping ChildApply.Sleep = { millis in
            try? await Task.sleep(nanoseconds: UInt64(millis) * 1_000_000)
        }
    ) {
        self.familyId = familyId
        self.childUid = childUid
        self.platforms = platforms
        self.읽기_전용 = 읽기_전용
        self.limitsObserve = limitsObserve
        self.memberFetch = memberFetch
        self.usageFetch = usageFetch
        self.lockSave = lockSave
        self.commandSend = commandSend
        self.commandObserve = commandObserve
        self.deviceNow = deviceNow
        self.sleep = sleep
        지금 = deviceNow()
    }

    // MARK: - 화면이 그리는 값

    /// 아이폰 아이에게는 못 건다. 멤버 문서와 이 폰의 기억(상태 문서에서 본 값) 둘 중 하나라도 아이폰이면 그렇다.
    var 아이폰_아이: Bool {
        if 멤버가_아이폰 { return true }
        guard let childUid else { return false }
        return platforms.platform(childUid: childUid) == .iOS
    }

    /// 지금 잠겨 있는가. "30분 풀어주기" 중에는 아니다.
    var 잠겨_있나: Bool {
        guard let doc else { return false }
        return doc.locked && doc.unlockUntil <= 지금
    }

    var 누를_수_있나: Bool { doc != nil && !아이폰_아이 && !바쁨 }

    var 제목: String {
        잠겨_있나 ? String(localized: "lock_title_on") : String(localized: "lock_title_off")
    }

    var 설명: String {
        if 아이폰_아이 { return String(localized: "limits_ios") }
        if 잠겨_있나 { return String(localized: "lock_on_desc") }
        if let doc, doc.locked {
            return String(format: String(localized: "limits_unlocked_until"), LimitsViewModel.시각(doc.unlockUntil))
        }
        return String(localized: "lock_off_desc")
    }

    var 버튼_글: String {
        잠겨_있나 ? String(localized: "lock_release_button") : String(localized: "lock_button")
    }

    // MARK: - 시작과 정리

    /// 화면이 보일 때마다 불러도 된다 — 처음 한 번만 구독하고, 매번 시각을 새로 본다.
    func 시작한다() {
        guard !닫혔다 else { return }
        지금 = deviceNow()
        guard !시작함, let childUid else { return }
        시작함 = true
        listeners.append(limitsObserve(familyId, childUid, { [weak self] doc in
            Task { @MainActor in self?.반영한다(doc) }
        }, { [weak self] error in
            Task { @MainActor in self?.구독이_실패했다(error) }
        }))
        let fetch = memberFetch
        let family = familyId
        폰_종류_작업 = Task { [weak self] in
            do {
                let member = try await fetch(family, childUid)
                guard let self, !self.닫혔다 else { return }
                self.멤버가_아이폰 = member.map { ChildPlatform.of(platform: $0.platform) } == .iOS
            } catch {
                // 못 읽으면 이 폰의 기억으로 본다.
            }
        }
    }

    func 정리한다() {
        닫혔다 = true
        listeners.forEach { $0.remove() }
        listeners = []
        만료_작업?.cancel()
        폰_종류_작업?.cancel()
    }

    private func 반영한다(_ doc: LimitsDoc) {
        guard !닫혔다 else { return }
        self.doc = doc
        지금 = deviceNow()
        풀림이_끝나면_다시_그린다(doc.unlockUntil)
    }

    private func 구독이_실패했다(_ error: Error) {
        guard !닫혔다 else { return }
        상태_문구 = errorMessage(error)
    }

    private func 풀림이_끝나면_다시_그린다(_ until: Int64) {
        만료_작업?.cancel()
        let wait = until - 지금
        guard wait > 0 else { return }
        let sleep = sleep
        만료_작업 = Task { [weak self] in
            await sleep(wait + 500)
            guard !Task.isCancelled, let self, !self.닫혔다 else { return }
            self.지금 = self.deviceNow()
        }
    }

    // MARK: - 누르기

    func 누른다() async {
        // 읽기 전용 확인(-readOnlyCheck)에서는 진짜 아이 폰을 잠그지 않는다.
        guard !닫혔다, !읽기_전용, let childUid else { return }
        지금 = deviceNow()
        guard 누를_수_있나 else { return }
        let lock = !잠겨_있나
        바쁨 = true
        defer {
            바쁨 = false
            지금 = deviceNow()
        }
        상태_문구 = String(localized: "limits_saving")
        do {
            // 오프라인이면 쓰기는 대기열에 남아 나중에 나간다.
            let save = lockSave
            let family = familyId
            let written = try await firstToFinish(timeoutMillis: ChildApply.sendTimeoutMillis, sleep: sleep) {
                try await save(family, childUid, lock)
                return true
            } ?? false
            guard !닫혔다 else { return }
            var outcome = ChildApply.Outcome(answer: .none)
            if written {
                var apply = ChildApply(
                    familyId: familyId, childUid: childUid, usageFetch: usageFetch,
                    commandSend: commandSend, commandObserve: commandObserve, sleep: sleep
                )
                apply.listenerOpened = { [weak self] in self?.listeners.append($0) }
                outcome = await apply.refreshUsage()
            }
            guard !닫혔다 else { return }
            상태_문구 = Self.결과_문구(잠금: lock, outcome)
        } catch is CancellationError {
        } catch {
            guard !닫혔다 else { return }
            상태_문구 = errorMessage(error)
        }
    }

    /// 정본 `LockCard.message`.
    static func 결과_문구(잠금: Bool, _ outcome: ChildApply.Outcome) -> String {
        if outcome.answer == .outdated { return String(localized: "limits_child_outdated") }
        if outcome.answer != .done { return String(localized: "limits_saved_waiting") }
        if !잠금 { return String(localized: "lock_released") }
        // 전체 잠금을 모르는 옛 아이 앱은 "완료"라고 답해도 아무것도 안 잠근다.
        guard let usage = outcome.usage, usage.canLock else { return String(localized: "limits_child_outdated") }
        if !usage.blocker { return String(localized: "lock_needs_blocker") }
        if !usage.uninstallGuard {
            return String(localized: "lock_done") + "\n" + String(localized: "limits_guard_missing")
        }
        return String(localized: "lock_done")
    }
}
