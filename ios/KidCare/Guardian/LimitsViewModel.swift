import FirebaseFirestore
import Foundation
import os

/// 부모가 아이 폰의 사용 시간 제한을 정하는 화면의 판단. 정본은 안드로이드 `guardian/LimitsActivity.kt`.
///
/// 설정은 **[저장]을 눌러야 나간다** — 앱 여러 개를 고르는 동안 하나마다 아이 폰에 명령을 보내면 쓰기가 그만큼
/// 늘고, 부모가 정하다 만 중간 상태가 아이 폰에 먼저 걸린다. "30분 풀어주기"만 곧바로 나간다.
///
/// "저장했어요"와 "아이 폰에 적용했어요"를 나눠 말한다. 아이 폰이 꺼져 있으면 설정은 서버에 있을 뿐 아직 안
/// 걸린 것이다. "적용했어요"는 아이 폰이 설정을 받았고, 사용 기록까지 올려 권한이 켜져 있다고 확인된 때에만
/// 말한다.
@Observable
@MainActor
final class LimitsViewModel: Identifiable {

    static let unlockMillis: Int64 = 30 * 60_000
    static let defaultTotalMinutes = 180
    static let totalChoices = [30, 60, 90, 120, 150, 180, 240, 300, 360, 480]
    /// 고르는 목록의 "제한 없음". 0 은 "못 쓰게 막기"라 따로 있어야 한다.
    static let noLimit = -1
    static let appChoices = [noLimit, 0, 15, 30, 45, 60, 90, 120, 180, 240]
    /// 사용 시간 띠에 색을 따로 주는 앱 수와, 아래에 이름을 적는 앱 수.
    static let ribbonApps = 4
    static let legendApps = 3
    static let appColorCount = 5

    /// 앱 목록 한 줄.
    struct AppRow: Equatable, Identifiable {
        let packageName: String
        let label: String
        let usedMinutes: Int
        /// `nil` = 제한 없음, 0 = 못 쓰게 막음.
        let limitMinutes: Int?
        let detail: String
        /// 가장 많이 쓴 앱을 1 로 한 막대 길이. 안 쟀거나 0분이면 `nil`(막대 없음).
        let barFraction: Double?
        var id: String { packageName }
        var blocked: Bool { limitMinutes == 0 }
    }

    /// 사용 시간 띠의 한 조각. `colorIndex` 가 `nil` 이면 "나머지"다.
    struct Segment: Equatable, Identifiable {
        let id: String
        let minutes: Int
        let colorIndex: Int?
    }

    struct Legend: Equatable, Identifiable {
        let id: String
        let text: String
        let colorIndex: Int
    }

    /// 서버(또는 폰에 남은 값)에 저장돼 있는 값. `nil` 이면 아직 못 읽었다 — 그동안 편집을 막는다.
    private(set) var saved: LimitsDoc?
    var draft = LimitsDoc()
    private(set) var usage: UsageDoc?
    private(set) var 아이폰_아이 = false
    private(set) var 아이_폰이_옛_버전 = false
    private(set) var 확인_중 = false
    private(set) var 대답_없음 = false
    /// 저장·풀어주기의 결과 줄.
    private(set) var 상태_문구: String?
    private(set) var 저장_중 = false

    let familyId: String
    let childUid: String
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }

    typealias LimitsFetch = @Sendable (String, String) async throws -> LimitsDoc

    private let platforms: ChildPlatformStore
    private let 읽기_전용: Bool
    private let memberFetch: @Sendable (String, String) async throws -> MemberDoc?
    private let limitsFetch: LimitsFetch
    private let limitsCached: LimitsFetch
    private let usageFetch: ChildApply.UsageFetch
    private let usageCached: ChildApply.UsageFetch
    private let limitsSave: @Sendable (String, String, LimitsDoc) async throws -> Void
    private let unlockSave: @Sendable (String, String, Int64) async throws -> Void
    private let commandSend: ChildApply.CommandSend
    private let commandObserve: ChildApply.CommandObserve
    private let serverNow: @Sendable (String) async throws -> Int64
    private let deviceNow: @Sendable () -> Int64
    private let sleep: ChildApply.Sleep
    private let zone: TimeZone

    @ObservationIgnored private var 닫혔다 = false
    @ObservationIgnored private var listeners: [ListenerRegistration] = []

    init(
        familyId: String,
        childUid: String,
        platforms: ChildPlatformStore = ChildPlatformStore(),
        읽기_전용: Bool = ReadOnlyCheck.isOn,
        memberFetch: @escaping @Sendable (String, String) async throws -> MemberDoc? = FamilyRepository.fetchMember,
        limitsFetch: @escaping LimitsFetch = LimitRepository.fetchLimits,
        limitsCached: @escaping LimitsFetch = LimitRepository.cachedLimits,
        usageFetch: @escaping ChildApply.UsageFetch = LimitRepository.fetchUsage,
        usageCached: @escaping ChildApply.UsageFetch = LimitRepository.cachedUsage,
        limitsSave: @escaping @Sendable (String, String, LimitsDoc) async throws -> Void = LimitRepository.saveLimits,
        unlockSave: @escaping @Sendable (String, String, Int64) async throws -> Void = LimitRepository.setUnlockUntil,
        commandSend: @escaping ChildApply.CommandSend = CommandRepository.send,
        commandObserve: @escaping ChildApply.CommandObserve = CommandRepository.observeOne,
        serverNow: @escaping @Sendable (String) async throws -> Int64 = { familyId in
            try await FamilyRepository.serverNow(familyId: familyId, uid: AuthGateway.currentUid())
        },
        deviceNow: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        sleep: @escaping ChildApply.Sleep = { millis in
            try? await Task.sleep(nanoseconds: UInt64(millis) * 1_000_000)
        },
        zone: TimeZone = .current
    ) {
        self.familyId = familyId
        self.childUid = childUid
        self.platforms = platforms
        self.읽기_전용 = 읽기_전용
        self.memberFetch = memberFetch
        self.limitsFetch = limitsFetch
        self.limitsCached = limitsCached
        self.usageFetch = usageFetch
        self.usageCached = usageCached
        self.limitsSave = limitsSave
        self.unlockSave = unlockSave
        self.commandSend = commandSend
        self.commandObserve = commandObserve
        self.serverNow = serverNow
        self.deviceNow = deviceNow
        self.sleep = sleep
        self.zone = zone
    }

    // MARK: - 화면이 그리는 값

    var 편집할_수_있나: Bool { saved != nil && !아이폰_아이 }

    /// 저장하지 않은 변경이 있는가. 풀어주기 시각은 곧바로 나가는 값이라 비교에서 뺀다.
    var 바뀐_것이_있다: Bool {
        guard var a = saved else { return false }
        var b = draft
        a.unlockUntil = 0
        b.unlockUntil = 0
        return a != b
    }

    var 저장할_수_있나: Bool { 편집할_수_있나 && 바뀐_것이_있다 && !저장_중 }

    var 풀려_있다: Bool { draft.unlockUntil > deviceNow() }

    /// 걸린 제한이 없으면 풀어줄 것도 없다.
    var 풀어줄_수_있나: Bool {
        편집할_수_있나 && !저장_중 && (풀려_있다 || saved?.걸린_것이_있다 == true)
    }

    /// 오늘 날짜의 사용 기록만 "오늘 값"이다. 어제 것을 오늘처럼 보여주지 않는다.
    var 오늘_기록: UsageDoc? {
        guard let usage, usage.dayKey == DayPicker.todayKey(zone: zone, nowMillis: deviceNow()) else { return nil }
        return usage
    }

    /// 사용 기록 접근이 꺼진 폰이 올린 0분은 "안 썼다"가 아니라 "모른다"이다.
    private var 잰_기록: UsageDoc? {
        guard let report = 오늘_기록, report.usageAccess else { return nil }
        return report
    }

    var 오늘_문구: String {
        guard let report = 잰_기록 else { return String(localized: "limits_today_unknown") }
        return String(format: String(localized: "limits_today_format"), Self.시간(report.totalMinutes))
    }

    var 확인_문구: String? {
        if 대답_없음 { return String(localized: "limits_no_answer") }
        var parts: [String] = []
        if 풀려_있다 {
            parts.append(String(format: String(localized: "limits_unlocked_until"), Self.시각(draft.unlockUntil)))
        } else {
            if draft.locked { parts.append(String(localized: "lock_title_on")) }
            if let report = 오늘_기록 {
                parts.append(String(format: String(localized: "limits_checked_format"), Self.시각(report.updatedAt)))
            }
        }
        if 확인_중 { parts.append(String(localized: "limits_asking")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 아이폰 아이 > 옛 버전 > 권한 빠짐. 하나만 말한다(안드로이드 `render`).
    var 경고_문구: String? {
        if 아이폰_아이 { return String(localized: "limits_ios") }
        if 아이_폰이_옛_버전 { return String(localized: "limits_child_outdated") }
        if let usage, !usage.usageAccess || !usage.blocker { return String(localized: "limits_permission_missing") }
        return nil
    }

    /// 오늘 시간을 많이 쓴 순서의 앱.
    private var 쓴_앱: [AppLimitDoc] {
        (잰_기록?.apps ?? []).enumerated()
            .filter { $0.element.minutes > 0 }
            .sorted { a, b in
                a.element.minutes != b.element.minutes ? a.element.minutes > b.element.minutes : a.offset < b.offset
            }
            .map(\.element)
    }

    var 띠_조각: [Segment] {
        let used = 쓴_앱
        var segments = used.prefix(Self.ribbonApps).map {
            Segment(id: $0.packageName, minutes: $0.minutes, colorIndex: Self.앱_색_번호($0.packageName))
        }
        let rest = used.dropFirst(Self.ribbonApps).reduce(0) { $0 + $1.minutes }
        if rest > 0 { segments.append(Segment(id: "", minutes: rest, colorIndex: nil)) }
        return segments
    }

    var 띠_범례: [Legend] {
        쓴_앱.prefix(Self.legendApps).map {
            Legend(id: $0.packageName, text: "\($0.label)  \(Self.시간($0.minutes))",
                   colorIndex: Self.앱_색_번호($0.packageName))
        }
    }

    /// **저장된** 설정에서 정해 둔 앱 먼저, 그다음 많이 쓴 순, 그다음 이름. 고르는 중인 값으로 정렬하면 스위치를
    /// 켜는 순간 줄이 달아난다. 정해 둔 앱은 아이 폰 목록에서 사라져도(삭제) 보여야 지울 수 있다.
    var 앱_줄: [AppRow] {
        guard 편집할_수_있나 else { return [] }
        var limits: [String: AppLimitDoc] = [:]
        for app in draft.apps { limits[app.packageName] = app }
        var used: [String: AppLimitDoc] = [:]
        for app in usage?.apps ?? [] { used[app.packageName] = app }
        let today = 오늘_기록 != nil
        let measured = 잰_기록 != nil
        let pinned = Set((saved?.apps ?? []).map(\.packageName))

        struct Raw { let package: String; let label: String; let minutes: Int }
        let raws = Set(used.keys).union(limits.keys).map { package in
            Raw(package: package,
                label: used[package]?.label ?? limits[package]?.label ?? package,
                minutes: today ? used[package]?.minutes ?? 0 : 0)
        }.sorted { a, b in
            let aPinned = pinned.contains(a.package)
            let bPinned = pinned.contains(b.package)
            if aPinned != bPinned { return aPinned }
            if a.minutes != b.minutes { return a.minutes > b.minutes }
            if a.label != b.label { return a.label < b.label }
            return a.package < b.package
        }
        let longest = raws.map(\.minutes).max() ?? 0
        return raws.map { raw in
            let limit = limits[raw.package]?.minutes
            return AppRow(
                packageName: raw.package,
                label: raw.label,
                usedMinutes: raw.minutes,
                limitMinutes: limit,
                detail: Self.앱_설명(limit: limit, used: raw.minutes, measured: measured),
                barFraction: measured && raw.minutes > 0 && longest > 0
                    ? Double(max(raw.minutes * 100 / longest, 3)) / 100 : nil
            )
        }
    }

    static func 앱_설명(limit: Int?, used: Int, measured: Bool) -> String {
        if limit == 0 { return String(localized: "limits_blocked") }
        let usedText = measured ? 시간(used) : "—"
        if let limit {
            return String(format: String(localized: "limits_app_row_format"), usedText, 시간(limit))
        }
        // 위 형식에 "제한 없음"을 끼우면 "제한 제한 없음"이 된다.
        guard measured else { return String(localized: "limits_none") }
        return String(format: String(localized: "limits_today_format"), usedText)
            + " · " + String(localized: "limits_none")
    }

    /// 앱마다 늘 같은 색. 정본 `LimitsActivity.appColor` — 코틀린 `String.hashCode` 그대로라 두 폰의 색이 같다.
    static func 앱_색_번호(_ packageName: String) -> Int {
        Int(KotlinMath.javaHashCode(packageName) & 0x7fff_ffff) % appColorCount
    }

    // MARK: - 편집

    func 전체_시간을_켠다(_ on: Bool) {
        guard 편집할_수_있나 else { return }
        draft.totalMinutes = on ? Self.defaultTotalMinutes : 0
    }

    /// `분` 이 `nil` 이면 제한 없음, 0 이면 못 쓰게 막기.
    func 앱_시간을_정한다(_ row: AppRow, 분: Int?) {
        guard 편집할_수_있나 else { return }
        draft.apps.removeAll { $0.packageName == row.packageName }
        if let 분, 분 >= 0 {
            draft.apps.append(AppLimitDoc(packageName: row.packageName, label: row.label, minutes: 분))
        }
    }

    // MARK: - 서버

    /// 폰에 남아 있는 값을 먼저 그리고, 서버 값으로 바꾼다. 부모가 그 사이에 고치기 시작했으면 고친 것을 덮지
    /// 않는다.
    func 읽는다() async {
        guard !닫혔다 else { return }
        아이폰_아이 = platforms.platform(childUid: childUid) == .iOS
        if !아이폰_아이 {
            do {
                try await 보인다(limits: limitsCached, usage: usageCached)
            } catch {
                Self.logger.debug("저장해 둔 값이 없다: \(error.localizedDescription)")
            }
        }
        guard !닫혔다 else { return }
        do {
            // 아이폰 아이인지는 두 자리에서 본다. 안드로이드는 멤버 문서만 보지만(`LimitsActivity.load`), 그 필드가
            // 생기기 전에 연결한 아이폰 아이는 상태 문서에만 적혀 있어 이 폰의 기억(`ChildPlatformStore`)도 본다.
            let member = try await memberFetch(familyId, childUid)
            guard !닫혔다 else { return }
            아이폰_아이 = (member.map { ChildPlatform.of(platform: $0.platform) } == .iOS)
                || platforms.platform(childUid: childUid) == .iOS
            if 아이폰_아이 { return }
            try await 보인다(limits: limitsFetch, usage: usageFetch)
            guard !닫혔다 else { return }
            await 사용_시간을_묻는다()
        } catch is CancellationError {
        } catch LimitRepositoryError.offline {
            guard !닫혔다 else { return }
            상태_문구 = String(localized: "pairing_offline")
        } catch {
            guard !닫혔다 else { return }
            상태_문구 = errorMessage(error)
        }
    }

    private func 보인다(limits: LimitsFetch, usage fetchUsage: ChildApply.UsageFetch) async throws {
        let doc = try await limits(familyId, childUid)
        guard !닫혔다 else { return }
        if 바뀐_것이_있다 {
            // 이 화면에서 고치는 값이 아닌 두 필드만 새 값을 따라간다.
            draft.locked = doc.locked
            draft.unlockUntil = doc.unlockUntil
        } else {
            draft = doc
        }
        saved = doc
        let report = try await fetchUsage(familyId, childUid)
        guard !닫혔다 else { return }
        if let report { usage = report }
    }

    /// 아이 폰에 오늘 사용 시간을 올려 달라고 하고, 대답이 오면 다시 읽는다.
    func 사용_시간을_묻는다() async {
        // 읽기 전용 확인(-readOnlyCheck)에서는 진짜 아이 폰에 명령을 쓰지 않는다.
        guard !닫혔다, !읽기_전용, !아이폰_아이, !확인_중 else { return }
        확인_중 = true
        대답_없음 = false
        let answer = await 사용_기록을_새로_받는다()
        guard !닫혔다 else { return }
        확인_중 = false
        대답_없음 = answer == .none
    }

    func 저장한다() async {
        guard !닫혔다, !읽기_전용, 편집할_수_있나, !저장_중 else { return }
        저장_중 = true
        defer { 저장_중 = false }
        let doc = draft
        상태_문구 = String(localized: "limits_saving")
        do {
            // 오프라인이면 쓰기는 대기열에 남아 나중에 나간다.
            let save = limitsSave
            let family = familyId
            let child = childUid
            let written = try await firstToFinish(timeoutMillis: ChildApply.sendTimeoutMillis, sleep: sleep) {
                try await save(family, child, doc)
                return true
            } ?? false
            guard !닫혔다 else { return }
            saved = doc
            await 아이_폰에_적용한다(written)
        } catch is CancellationError {
        } catch {
            guard !닫혔다 else { return }
            상태_문구 = errorMessage(error)
        }
    }

    func 풀어주기를_토글한다() async {
        guard !닫혔다, !읽기_전용, 편집할_수_있나, !저장_중 else { return }
        저장_중 = true
        defer { 저장_중 = false }
        상태_문구 = String(localized: "limits_saving")
        do {
            let now = try await serverNow(familyId)
            guard !닫혔다 else { return }
            let until: Int64 = draft.unlockUntil > now ? 0 : now + Self.unlockMillis
            let save = unlockSave
            let family = familyId
            let child = childUid
            let written = try await firstToFinish(timeoutMillis: ChildApply.sendTimeoutMillis, sleep: sleep) {
                try await save(family, child, until)
                return true
            } ?? false
            guard !닫혔다 else { return }
            saved?.unlockUntil = until
            draft.unlockUntil = until
            await 아이_폰에_적용한다(written)
        } catch is CancellationError {
        } catch {
            guard !닫혔다 else { return }
            상태_문구 = errorMessage(error)
        }
    }

    func 정리한다() {
        닫혔다 = true
        listeners.forEach { $0.remove() }
        listeners = []
    }

    /// 설정이 아이 폰에 실제로 걸렸는지 확인해 그 결과를 말한다.
    private func 아이_폰에_적용한다(_ written: Bool) async {
        let answer = written ? await 사용_기록을_새로_받는다() : .none
        guard !닫혔다 else { return }
        let ready = usage.map { $0.usageAccess && $0.blocker } ?? false
        let 결과: String.LocalizationValue
        if answer == .outdated {
            결과 = "limits_child_outdated"
        } else if answer != .done {
            결과 = "limits_saved_waiting"
        } else if usage?.canLock != true && draft.apps.contains(where: { $0.minutes == 0 }) {
            // 막기를 모르는 옛 아이 앱은 "완료"라고 답해도 아무것도 안 막는다.
            결과 = "limits_child_outdated"
        } else if !ready && draft.걸린_것이_있다 {
            결과 = "limits_permission_missing"
        } else {
            결과 = "limits_saved_applied"
        }
        // 삭제 막기 안내는 결과 **뒤에 덧붙인다** — 바꿔치면 적용됐는지 알 수 없다.
        let 막기를_권한다 = answer == .done && ready && usage?.uninstallGuard == false && draft.걸린_것이_있다
        상태_문구 = 막기를_권한다
            ? String(localized: 결과) + "\n" + String(localized: "limits_guard_missing")
            : String(localized: 결과)
    }

    private func 사용_기록을_새로_받는다() async -> ChildApply.Answer {
        var apply = ChildApply(
            familyId: familyId, childUid: childUid, usageFetch: usageFetch,
            commandSend: commandSend, commandObserve: commandObserve, sleep: sleep
        )
        apply.listenerOpened = { [weak self] in self?.listeners.append($0) }
        let outcome = await apply.refreshUsage()
        guard !닫혔다 else { return .none }
        아이_폰이_옛_버전 = outcome.answer == .outdated
        if let report = outcome.usage { usage = report }
        return outcome.answer
    }

    // MARK: - 글자

    static func 시간(_ minutes: Int) -> String {
        durationText(SegmentSummarizer.duration(millis: Int64(minutes) * 60_000))
    }

    static func 시계(_ minute: Int) -> String {
        String(format: String(localized: "schedule_time_format"), minute / 60, minute % 60)
    }

    nonisolated static func 시각(_ millis: Int64) -> String {
        Date(timeIntervalSince1970: Double(millis) / 1000).formatted(date: .omitted, time: .shortened)
    }

    nonisolated private static let logger = Logger(subsystem: "com.kidcare.family", category: "LimitsViewModel")
}
