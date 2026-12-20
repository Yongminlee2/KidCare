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
    /// 고르는 목록의 "보통(전체 잠금 때 막힘)". 0 은 "못 쓰게 막기"라 따로 있어야 한다.
    static let noLimit = -1
    /// 고르는 목록의 "잠가도 쓸 수 있게".
    static let always = -2
    static let appChoices = [noLimit, always, 0, 15, 30, 45, 60, 90, 120, 180, 240]
    /// 설정 앱은 "잠가도 쓰기"가 없다 — 열려 있으면 아이가 이 기능을 끈다.
    static let settingsPackage = "com.android.settings"
    static let favoriteNameLength = 20
    /// "기본만 허용"에서 기본 앱 말고도 남기는 것: 카카오톡, 플레이 스토어, 앨범, 달력, 계산기. 정본은 안드로이드
    /// `LimitsActivity.BASICS_ONLY_ALSO`.
    static let basicsOnlyAlso: Set<String> = [
        "com.kakao.talk",
        "com.android.vending",
        "com.sec.android.gallery3d", "com.google.android.apps.photos", "com.android.gallery3d",
        "com.samsung.android.calendar", "com.google.android.calendar", "com.android.calendar",
        "com.sec.android.app.popupcalculator", "com.google.android.calculator",
        "com.android.calculator2",
    ]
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
        /// 아이 폰이 기본 앱(문자·카메라 등)으로 본 것.
        let basic: Bool
        /// 전체 잠금·밤·폰 전체 시간에서 빠지는 앱.
        let exempt: Bool
        let detail: String
        /// 가장 많이 쓴 앱을 1 로 한 막대 길이. 안 쟀거나 0분이면 `nil`(막대 없음).
        let barFraction: Double?
        /// 막을 수 없는 앱(전화 앱 등). 시간만 보여준다.
        var fixed: Bool = false
        var id: String { packageName }
        var blocked: Bool { limitMinutes == 0 }
    }

    /// 사용 시간 띠의 한 조각. `colorIndex` 가 `nil` 이면 "나머지"다.
    struct Segment: Equatable, Identifiable {
        let id: String
        let minutes: Int
        let colorIndex: Int?
    }

    /// 즐겨찾기 목록 칩 하나.
    struct Favorite: Equatable, Identifiable {
        let doc: FavoriteDoc
        /// "공부 시간 (3)"
        let title: String
        /// 지금 막은 앱이 이 목록과 똑같다.
        let active: Bool
        /// 늘 있는 "기본만 허용". 바꾸거나 지울 수 없다.
        let builtin: Bool
        /// 부모가 같은 이름으로 목록을 만들어도 두 칩이 섞이지 않는다.
        var id: String { (builtin ? "basics:" : "list:") + doc.name }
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
    /// 지난 날을 보는 중이면 그 날(dayKey), 오늘이면 `nil`.
    private(set) var pastDay: String?
    private(set) var pastUsage: UsageDoc?
    private(set) var 지난_날_읽는_중 = false
    /// 아이 폰의 앱 아이콘(패키지 → 그림). 아직 못 받은 앱은 첫 글자로 보인다.
    private(set) var 아이콘: [String: Data] = [:]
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
    typealias IconsFetch = @Sendable (String, String, String) async throws -> AppIconsDoc?

    private let platforms: ChildPlatformStore
    private let 읽기_전용: Bool
    private let memberFetch: @Sendable (String, String) async throws -> MemberDoc?
    private let limitsFetch: LimitsFetch
    private let limitsCached: LimitsFetch
    private let usageFetch: ChildApply.UsageFetch
    private let usageCached: ChildApply.UsageFetch
    private let limitsSave: @Sendable (String, String, LimitsDoc) async throws -> Void
    private let unlockSave: @Sendable (String, String, Int64) async throws -> Void
    private let iconsFetch: IconsFetch
    private let usageDayFetch: @Sendable (String, String, String) async throws -> UsageDoc?
    private let commandSend: ChildApply.CommandSend
    private let commandObserve: ChildApply.CommandObserve
    private let serverNow: @Sendable (String) async throws -> Int64
    private let deviceNow: @Sendable () -> Int64
    private let sleep: ChildApply.Sleep
    private let zone: TimeZone

    @ObservationIgnored private var 닫혔다 = false
    @ObservationIgnored private var listeners: [ListenerRegistration] = []
    @ObservationIgnored private var 받은_아이콘_버전 = ""
    /// 아이콘은 크므로 화면을 기다리게 하지 않고 따로 받는다.
    @ObservationIgnored private(set) var 아이콘_작업: Task<Void, Never>?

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
        iconsFetch: @escaping IconsFetch = LimitRepository.fetchIcons,
        usageDayFetch: @escaping @Sendable (String, String, String) async throws -> UsageDoc? = LimitRepository.fetchUsageDay,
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
        self.iconsFetch = iconsFetch
        self.usageDayFetch = usageDayFetch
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
        if pastDay != nil {
            if let past = pastUsage, past.usageAccess {
                return String(format: String(localized: "timeline_summary_day"), Self.시간(past.totalMinutes))
            }
            return 지난_날_읽는_중 ? "…" : String(localized: "timeline_empty")
        }
        guard let report = 잰_기록 else { return String(localized: "limits_today_unknown") }
        return String(format: String(localized: "limits_today_format"), Self.시간(report.totalMinutes))
    }

    var 확인_문구: String? {
        if pastDay != nil { return nil }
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

    /// 보고 있는 날에 많이 쓴 순서의 앱.
    private var 쓴_앱: [AppUsageDoc] {
        let report = pastDay == nil ? 잰_기록 : pastUsage
        return ((report?.apps ?? []) + (report?.others ?? [])).enumerated()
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

    /// 지난 날은 아래 목록이 오늘 것이라 여기에 모두 적는다.
    var 띠_범례: [Legend] {
        쓴_앱.prefix(pastDay == nil ? Self.legendApps : Int.max).map {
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
        var used: [String: AppUsageDoc] = [:]
        for app in (usage?.apps ?? []) + (usage?.others ?? []) { used[app.packageName] = app }
        let fixed = Set((usage?.others ?? []).map(\.packageName))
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
            let locked = fixed.contains(raw.package)
            let limit = locked ? nil : limits[raw.package]?.minutes
            let basic = used[raw.package]?.basic == true
            let exempt = locked || 빠지는_앱인가(raw.package, basic: basic)
            return AppRow(
                packageName: raw.package,
                label: raw.label,
                usedMinutes: raw.minutes,
                limitMinutes: limit,
                basic: basic,
                exempt: exempt,
                detail: Self.앱_설명(limit: limit, exempt: exempt, used: raw.minutes, measured: measured),
                barFraction: measured && raw.minutes > 0 && longest > 0
                    ? Double(max(raw.minutes * 100 / longest, 3)) / 100 : nil,
                fixed: locked
            )
        }
    }

    static func 앱_설명(limit: Int?, exempt: Bool, used: Int, measured: Bool) -> String {
        if limit == 0 { return String(localized: "limits_blocked") }
        let usedText = measured ? 시간(used) : "—"
        // 시간 제한 형식에는 오늘 사용 시간이 이미 들어 있다.
        if let limit {
            return String(format: String(localized: "limits_app_row_format"), usedText, 시간(limit))
        }
        let rule = exempt ? String(localized: "limits_always") : String(localized: "limits_none")
        guard measured else { return rule }
        return String(format: String(localized: "limits_today_format"), usedText) + " · " + rule
    }

    /// 고치는 중인 값으로 본다. 정본 `LimitsActivity.isExempt`.
    private func 빠지는_앱인가(_ packageName: String, basic: Bool) -> Bool {
        packageName != Self.settingsPackage
            && (draft.alwaysOn.contains(packageName) || (basic && !draft.lockable.contains(packageName)))
    }

    /// 이 앱의 고르기 목록. 설정 앱에는 "잠가도 쓸 수 있게"가 없다.
    func 선택지(_ row: AppRow) -> [Int] {
        row.packageName == Self.settingsPackage ? Self.appChoices.filter { $0 != Self.always } : Self.appChoices
    }

    /// 고르기 목록에서 지금 값.
    func 지금_선택(_ row: AppRow) -> Int {
        row.limitMinutes ?? (row.exempt ? Self.always : Self.noLimit)
    }

    private var 막은_앱: [String] { draft.apps.filter { $0.minutes == 0 }.map(\.packageName) }

    var 풀_것이_있나: Bool { 편집할_수_있나 && !막은_앱.isEmpty }

    var 즐겨찾기: [Favorite] {
        guard 편집할_수_있나 else { return [] }
        let blocked = Set(막은_앱)
        let basics = 기본만_허용.map {
            Favorite(doc: $0, title: $0.name, active: Set($0.packages) == blocked, builtin: true)
        }
        return [basics].compactMap { $0 } + draft.favorites.map {
            Favorite(doc: $0, title: "\($0.name) (\($0.packages.count))", active: Set($0.packages) == blocked,
                     builtin: false)
        }
    }

    /// 늘 있는 목록: 기본 앱([basicsOnlyAlso] 와 아이 폰이 기본이라 한 문자·카메라·시계·연락처·메모)만 남기고
    /// 모두 막는다. 전화는 애초에 막을 수 없어 목록에 없다. 저장해 두지 않고 지금의 앱 목록에서 만든다 — 새로
    /// 깔린 앱도 다시 누르면 막힌다.
    private var 기본만_허용: FavoriteDoc? {
        let blocked = (usage?.apps ?? [])
            .filter { !$0.basic && !Self.basicsOnlyAlso.contains($0.packageName) }
            .map(\.packageName)
        guard !blocked.isEmpty else { return nil }
        return FavoriteDoc(name: String(localized: "limits_favorite_default"), packages: blocked)
    }

    /// 새 목록 이름을 묻는 창의 제목 — 칩의 "+ " 를 뗀다.
    static var 새_목록_제목: String {
        let text = String(localized: "limits_favorite_save")
        return text.hasPrefix("+ ") ? String(text.dropFirst(2)) : text
    }

    /// 앱마다 늘 같은 색. 정본 `LimitsActivity.appColor` — 코틀린 `String.hashCode` 그대로라 두 폰의 색이 같다.
    static func 앱_색_번호(_ packageName: String) -> Int {
        Int(KotlinMath.javaHashCode(packageName) & 0x7fff_ffff) % appColorCount
    }

    // MARK: - 지난 날

    private var 오늘_키: String { DayPicker.todayKey(zone: zone, nowMillis: deviceNow()) }

    var 날짜_제목: String {
        dayHeaderText(DayPicker.header(dayKey: pastDay ?? 오늘_키, zone: zone, nowMillis: deviceNow()))
    }

    func 날짜를_넘긴다(_ days: Int) async {
        guard !닫혔다, !아이폰_아이 else { return }
        let today = 오늘_키
        let next = DayPicker.shift(dayKey: pastDay ?? today, days: days)
        pastDay = next < today ? next : nil
        await 지난_날을_읽는다()
    }

    private func 지난_날을_읽는다() async {
        pastUsage = nil
        지난_날_읽는_중 = pastDay != nil
        guard let day = pastDay else { return }
        do {
            let report = try await usageDayFetch(familyId, childUid, day)
            // 읽는 사이에 다른 날로 넘겼으면 버린다.
            guard !닫혔다, pastDay == day else { return }
            pastUsage = report
            지난_날_읽는_중 = false
        } catch is CancellationError {
        } catch {
            guard !닫혔다, pastDay == day else { return }
            상태_문구 = errorMessage(error)
        }
    }

    // MARK: - 편집

    func 전체_시간을_켠다(_ on: Bool) {
        guard 편집할_수_있나 else { return }
        draft.totalMinutes = on ? Self.defaultTotalMinutes : 0
    }

    /// 앱 줄의 "막기" 스위치. `분` 이 `nil` 이면 제한 없음, 0 이면 못 쓰게 막기.
    func 앱_시간을_정한다(_ row: AppRow, 분: Int?) {
        guard 편집할_수_있나 else { return }
        draft.apps.removeAll { $0.packageName == row.packageName }
        if let 분, 분 >= 0 {
            draft.apps.append(AppLimitDoc(packageName: row.packageName, label: row.label, minutes: 분))
        }
    }

    /// 앱 하나를 어떻게 할지 고른 값: 보통 / 잠가도 쓰기 / 막기 / 하루 시간. 정본 `LimitsActivity.pickPolicy`.
    func 앱을_고른다(_ row: AppRow, 선택: Int) {
        guard 편집할_수_있나 else { return }
        let package = row.packageName
        switch 선택 {
        case Self.noLimit:
            앱_시간을_정한다(row, 분: nil)
            draft.alwaysOn.removeAll { $0 == package }
            // 기본 앱은 "보통"을 따로 적어야 잠글 때 막힌다.
            if row.basic {
                draft.lockable.removeAll { $0 == package }
                draft.lockable.append(package)
            }
        case Self.always:
            앱_시간을_정한다(row, 분: nil)
            if !row.basic {
                draft.alwaysOn.removeAll { $0 == package }
                draft.alwaysOn.append(package)
            }
            draft.lockable.removeAll { $0 == package }
        default:
            앱_시간을_정한다(row, 분: 선택)
        }
    }

    // MARK: - 한 번에 막기·즐겨찾기 (바꾸고 바로 저장해 아이 폰에 건다)

    /// "잠가도 쓰기"를 뺀 모든 앱을 막는다.
    func 모두_막는다() async {
        let targets = (usage?.apps ?? []).filter { !빠지는_앱인가($0.packageName, basic: $0.basic) }
        let names = Set(targets.map(\.packageName))
        var changed = draft
        changed.apps = draft.apps.filter { !names.contains($0.packageName) }
            + targets.map { AppLimitDoc(packageName: $0.packageName, label: $0.label, minutes: 0) }
        await 바꾸고_저장한다(changed)
    }

    /// 막은 것만 풀고 하루 시간은 둔다.
    func 모두_푼다() async {
        var changed = draft
        changed.apps.removeAll { $0.minutes == 0 }
        await 바꾸고_저장한다(changed)
    }

    /// 막은 앱을 이 묶음과 똑같게 만든다. 앱별 하루 시간은 묶음에 든 앱만 바뀐다.
    func 즐겨찾기를_건다(_ favorite: FavoriteDoc) async {
        var changed = draft
        changed.apps = draft.apps.filter { $0.minutes != 0 && !favorite.packages.contains($0.packageName) }
            + favorite.packages.map { AppLimitDoc(packageName: $0, label: 앱_이름($0), minutes: 0) }
        await 바꾸고_저장한다(changed)
    }

    /// 새 목록의 이름을 물어도 되는가. 막은 앱이 없으면 그 말을 하고 false.
    func 목록을_만들_수_있나() -> Bool {
        guard 편집할_수_있나 else { return false }
        if 막은_앱.isEmpty {
            상태_문구 = String(localized: "limits_favorite_need_blocked")
            return false
        }
        return true
    }

    /// 지금 막은 앱에 이름을 붙여 저장한다. 같은 이름이 있으면 그 자리를 바꾼다.
    func 즐겨찾기를_저장한다(이름: String) async {
        let name = String(이름.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.favoriteNameLength))
        let blocked = 막은_앱
        guard !name.isEmpty, !blocked.isEmpty else { return }
        var changed = draft
        let favorite = FavoriteDoc(name: name, packages: blocked)
        if let index = changed.favorites.firstIndex(where: { $0.name == name }) {
            changed.favorites[index] = favorite
        } else {
            changed.favorites.append(favorite)
        }
        await 바꾸고_저장한다(changed)
    }

    /// 목록의 앱을 지금 막은 앱으로 바꾼다.
    func 즐겨찾기를_바꾼다(_ favorite: FavoriteDoc) async {
        guard 목록을_만들_수_있나() else { return }
        await 즐겨찾기를_저장한다(이름: favorite.name)
    }

    func 즐겨찾기를_지운다(_ favorite: FavoriteDoc) async {
        var changed = draft
        if let index = changed.favorites.firstIndex(of: favorite) { changed.favorites.remove(at: index) }
        await 바꾸고_저장한다(changed)
    }

    private func 앱_이름(_ packageName: String) -> String {
        usage?.apps.first { $0.packageName == packageName }?.label
            ?? draft.apps.first { $0.packageName == packageName }?.label
            ?? packageName
    }

    /// 저장 중이면 아무것도 바꾸지 않는다.
    private func 바꾸고_저장한다(_ changed: LimitsDoc) async {
        guard !닫혔다, !읽기_전용, 편집할_수_있나, !저장_중 else { return }
        draft = changed
        await 저장한다()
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
        아이콘을_받는다()
    }

    /// 아이콘이 바뀌었을 때만 받는다. 못 받아도 화면은 글자 아이콘으로 돈다.
    private func 아이콘을_받는다() {
        let version = usage?.iconsVersion ?? ""
        guard !닫혔다, !version.isEmpty, version != 받은_아이콘_버전, 아이콘_작업 == nil else { return }
        let fetch = iconsFetch
        let family = familyId
        let child = childUid
        아이콘_작업 = Task { [weak self] in
            do {
                let doc = try await fetch(family, child, version)
                guard let self, !self.닫혔다 else { return }
                if let doc {
                    self.아이콘 = doc.icons
                    self.받은_아이콘_버전 = doc.version
                }
            } catch {
                Self.logger.warning("앱 아이콘을 못 받았다: \(error.localizedDescription)")
            }
            self?.아이콘_작업 = nil
        }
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
        // 아이 폰이 방금 지난 날들을 올렸을 수 있다.
        if pastDay != nil && pastUsage == nil { await 지난_날을_읽는다() }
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
        아이콘_작업?.cancel()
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
        아이콘을_받는다()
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
