import FirebaseAuth
import FirebaseFirestore
import Foundation
import Testing
import UIKit
import os
@testable import KidCare

/// 안드로이드 2026-10-09 ~ 11-27 업데이트를 옮긴 것들: 30일 기록 정리, 지도에 아이 위치 먼저, 사용 시간 제한.

private let 서울 = TimeZone(identifier: "Asia/Seoul")!

/// 2026-11-28 09:00 KST.
private let 지금: Int64 = 1_795_824_000_000

// MARK: - 기록 정리의 판정

struct HistoryRetentionTests {

    @Test("기능 이전(2026-10-09 전)에 만든 가족과 createdAt 이 없는 가족은 안 지운다")
    func 옛_가족은_남긴다() {
        let cutoff = HistoryRetention.keepFamiliesCreatedBefore
        #expect(!HistoryRetention.mayDelete(createdAt: nil, keepHistory: nil))
        #expect(!HistoryRetention.mayDelete(createdAt: 0, keepHistory: nil))
        #expect(!HistoryRetention.mayDelete(createdAt: cutoff - 1, keepHistory: false))
        #expect(HistoryRetention.mayDelete(createdAt: cutoff, keepHistory: nil))
        #expect(HistoryRetention.mayDelete(createdAt: cutoff + 1, keepHistory: false))
    }

    @Test("keepHistory 가 켜진 가족은 안 지운다")
    func 영구_보관() {
        #expect(!HistoryRetention.mayDelete(createdAt: HistoryRetention.keepFamiliesCreatedBefore + 1, keepHistory: true))
    }

    @Test("기준 시각은 안드로이드와 같다 — 2026-10-08T15:00:00Z, 30일, 183일")
    func 안드로이드와_같은_값() {
        let iso = ISO8601DateFormatter()
        let date = iso.date(from: "2026-10-08T15:00:00Z")!
        #expect(HistoryRetention.keepFamiliesCreatedBefore == Int64(date.timeIntervalSince1970 * 1000))
        #expect(HistoryRetention.keepDays == 30)
        #expect(HistoryRetention.keepRecordDays == 183)
        #expect(HistoryRetention.trailCutoffDayKey(todayKey: "2026-11-28") == "2026-10-29")
        #expect(HistoryRetention.eventCutoff(now: 지금) == 지금 - 30 * HistoryRetention.dayMillis)
        #expect(HistoryRetention.commandCutoff(now: 지금) == 지금 - 183 * HistoryRetention.dayMillis)
    }
}

private actor 가짜_정리_서버: HistoryBackend {
    let facts: HistoryFamilyFacts?
    private(set) var 부른_것: [String] = []

    init(_ facts: HistoryFamilyFacts?) { self.facts = facts }

    func confirmedFamily(familyId: String) async -> HistoryFamilyFacts? { facts }
    func deleteTrails(familyId: String, childUid: String, beforeDayKey: String) async {
        부른_것.append("trails \(childUid) \(beforeDayKey)")
    }
    func deleteEvents(familyId: String, before at: Int64) async { 부른_것.append("events \(at)") }
    func deleteCommands(familyId: String, childUid: String, before createdAt: Int64) async {
        부른_것.append("commands \(childUid) \(createdAt)")
    }
}

struct HistoryCleanerTests {

    private static let 지울_수_있는_가족 = HistoryFamilyFacts(
        createdAt: HistoryRetention.keepFamiliesCreatedBefore + 1, keepHistory: nil
    )

    @Test("서버에서 확인하지 못하면 아무것도 지우지 않는다")
    func 확인_못_하면_안_지운다() async {
        let server = 가짜_정리_서버(nil)
        let defaults = TestDefaults.isolated("HistoryCleaner")
        await HistoryCleaner.cleanGuardianSide(
            familyId: "f", childUids: ["a"], backend: server, defaults: defaults, now: 지금, zone: 서울
        )
        await #expect(server.부른_것.isEmpty)
    }

    @Test("보호자 폰은 사건(30일)과 아이마다의 명령(183일)을 지운다")
    func 보호자_쪽() async {
        let server = 가짜_정리_서버(Self.지울_수_있는_가족)
        await HistoryCleaner.cleanGuardianSide(
            familyId: "f", childUids: ["a", "b"], backend: server,
            defaults: TestDefaults.isolated("HistoryCleaner"), now: 지금, zone: 서울
        )
        let 부른_것 = await server.부른_것
        #expect(부른_것 == [
            "events \(HistoryRetention.eventCutoff(now: 지금))",
            "commands a \(HistoryRetention.commandCutoff(now: 지금))",
            "commands b \(HistoryRetention.commandCutoff(now: 지금))",
        ])
    }

    @Test("아이 폰은 30일 전 날짜 미만의 하루 기록만 지운다")
    func 아이_쪽() async {
        let server = 가짜_정리_서버(Self.지울_수_있는_가족)
        await HistoryCleaner.cleanChildTrails(
            familyId: "f", childUid: "a", backend: server,
            defaults: TestDefaults.isolated("HistoryCleaner"), now: 지금, zone: 서울
        )
        let 부른_것 = await server.부른_것
        #expect(부른_것 == ["trails a 2026-10-29"])
    }

    @Test("하루에 한 번만 돈다 — 실패(확인 못 함)한 날도 다시 안 돌고, 다음 날 다시 돈다")
    func 하루_한_번() async {
        let defaults = TestDefaults.isolated("HistoryCleaner")
        let 실패 = 가짜_정리_서버(nil)
        await HistoryCleaner.cleanChildTrails(familyId: "f", childUid: "a", backend: 실패, defaults: defaults, now: 지금, zone: 서울)
        let 성공 = 가짜_정리_서버(Self.지울_수_있는_가족)
        await HistoryCleaner.cleanChildTrails(familyId: "f", childUid: "a", backend: 성공, defaults: defaults, now: 지금 + 60_000, zone: 서울)
        await #expect(성공.부른_것.isEmpty)
        await HistoryCleaner.cleanChildTrails(
            familyId: "f", childUid: "a", backend: 성공, defaults: defaults,
            now: 지금 + HistoryRetention.dayMillis, zone: 서울
        )
        await #expect(성공.부른_것.count == 1)
    }

    @Test("가족에서 빠지면 오늘 돌았다는 표시도 지운다")
    @MainActor func 가족에서_빠지면_지운다() {
        #expect(LeaveFamilyModel.이_앱의_키_머리.contains { HistoryCleaner.lastDayKey.hasPrefix($0) })
    }
}

// MARK: - 에뮬레이터: 규칙이 정리와 제한 쓰기를 허용하는가

@Suite(.serialized)
@MainActor
struct UpdateParityEmulatorTests {

    init() async { await EmulatorHarness.start() }

    private func 가족을_만든다() async throws -> (guardian: String, family: String, code: String) {
        let guardianUid = try await EmulatorHarness.freshUser()
        let familyId = try await FamilyRepository.createFamily(guardianUid: guardianUid)
        let invite = try await FamilyRepository.createInvite(familyId: familyId, role: .child, previousCode: nil)
        return (guardianUid, familyId, invite.code)
    }

    @Test("보호자는 오래된 명령과 사건을 지울 수 있고 새 것은 남는다")
    func 보호자_정리() async throws {
        let (_, familyId, code) = try await 가족을_만든다()
        let child = try await EmulatorHarness.freshChildSession()
        try await EmulatorHarness.joinAsChild(child, familyId: familyId, joinCode: code)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let family = Firestore.firestore().collection("families").document(familyId)
        let commands = family.collection("children").document(child.uid).collection("commands")
        try await commands.document("old").setData(["state": "pending", "createdAt": now - 200 * HistoryRetention.dayMillis])
        try await commands.document("new").setData(["state": "pending", "createdAt": now])
        let events = child.db.collection("families").document(familyId).collection("events")
        try await events.document("old").setData(["childUid": child.uid, "read": false, "at": now - 6 * HistoryRetention.dayMillis])
        try await events.document("new").setData(["childUid": child.uid, "read": false, "at": now])

        let backend = FirestoreHistoryBackend()
        let facts = await backend.confirmedFamily(familyId: familyId)
        #expect((facts?.createdAt ?? 0) > 0)
        #expect(facts?.keepHistory == nil)
        await backend.deleteCommands(familyId: familyId, childUid: child.uid, before: HistoryRetention.commandCutoff(now: now))
        // 사건은 규칙이 7일보다 옛 것을 만들지 못하게 해서, 지우기 권한은 자르는 시각을 당겨 확인한다.
        await backend.deleteEvents(familyId: familyId, before: now - 3 * HistoryRetention.dayMillis)

        let 남은_명령 = try await commands.getDocuments(source: .server).documents.map(\.documentID)
        let 남은_사건 = try await family.collection("events").getDocuments(source: .server).documents.map(\.documentID)
        #expect(남은_명령 == ["new"])
        #expect(남은_사건 == ["new"])
    }

    @Test("아이는 옛 하루 기록만 지운다 — app-usage 와 최근 날짜는 남는다. 가입한 아이폰은 platform 을 적는다")
    func 아이_정리() async throws {
        let (_, familyId, code) = try await 가족을_만든다()
        let childUid = try await EmulatorHarness.freshUser()
        _ = try await FamilyRepository.joinFamily(code: code, uid: childUid, expectedRole: .child, displayName: "")
        let member = try await FamilyRepository.fetchMember(familyId: familyId, uid: childUid)
        #expect(member?.platform == "ios", "안드로이드 사용 시간 화면이 이 값으로 아이폰 아이를 안다")

        let trails = Firestore.firestore().collection("families").document(familyId)
            .collection("children").document(childUid).collection("trails")
        for id in ["2026-09-01", "2026-10-28", "2026-10-29", "2026-11-27", "app-usage"] {
            try await trails.document(id).setData(["x": 1])
        }
        await FirestoreHistoryBackend().deleteTrails(familyId: familyId, childUid: childUid, beforeDayKey: "2026-10-29")
        let 남은 = try await trails.getDocuments(source: .server).documents.map(\.documentID).sorted()
        #expect(남은 == ["2026-10-29", "2026-11-27", "app-usage"])
    }

    @Test("보호자는 제한을 저장하고, 잠금과 풀어주기는 그 필드만 병합한다")
    func 제한_저장() async throws {
        let (_, familyId, code) = try await 가족을_만든다()
        // 규칙은 실제 아이 멤버의 설정만 쓰게 한다(isChildMember).
        let child = try await EmulatorHarness.freshChildSession()
        try await EmulatorHarness.joinAsChild(child, familyId: familyId, joinCode: code)
        let 아이 = child.uid
        let 빈_것 = try await LimitRepository.fetchLimits(familyId: familyId, childUid: 아이)
        #expect(빈_것 == LimitsDoc())
        var doc = LimitsDoc()
        doc.totalMinutes = 120
        doc.nightEnabled = true
        doc.apps = [AppLimitDoc(packageName: "com.a", label: "게임", minutes: 30)]
        doc.alwaysOn = ["com.b"]
        doc.lockable = ["com.android.camera"]
        doc.favorites = [FavoriteDoc(name: "공부 시간", packages: ["com.a", "com.c"])]
        try await LimitRepository.saveLimits(familyId: familyId, childUid: 아이, doc: doc)
        try await LimitRepository.setUnlockUntil(familyId: familyId, childUid: 아이, until: 12345)

        let ref = Firestore.firestore().collection("families").document(familyId)
            .collection("children").document(아이).collection("settings").document("limits")
        let data = try await ref.getDocument(source: .server).data()
        #expect(Set(data?.keys ?? [:].keys) == Set(LimitRepository.savedFields + ["unlockUntil"]),
                "안드로이드 LimitsDoc 과 필드 이름이 같아야 아이 폰이 읽는다")
        doc.unlockUntil = 12345
        let 읽은_것 = try await LimitRepository.fetchLimits(familyId: familyId, childUid: 아이)
        #expect(읽은_것 == doc)

        // 전체 잠금은 남아 있던 풀어주기를 끝내고, 그 뒤의 [저장]은 화면이 들고 있던 옛 값으로 잠금을 되돌리지 않는다.
        try await LimitRepository.setLocked(familyId: familyId, childUid: 아이, locked: true)
        doc.totalMinutes = 60
        doc.apps = []
        try await LimitRepository.saveLimits(familyId: familyId, childUid: 아이, doc: doc)
        let 잠근_뒤 = try await LimitRepository.fetchLimits(familyId: familyId, childUid: 아이)
        #expect(잠근_뒤.locked)
        #expect(잠근_뒤.unlockUntil == 0)
        #expect(잠근_뒤.totalMinutes == 60)
        #expect(잠근_뒤.apps.isEmpty, "빈 목록은 앱 목록을 통째로 지운다")
        let 캐시 = try await LimitRepository.cachedLimits(familyId: familyId, childUid: 아이)
        #expect(캐시 == 잠근_뒤)
        let 사용 = try await LimitRepository.fetchUsage(familyId: familyId, childUid: 아이)
        #expect(사용 == nil)

        // 아이콘은 아이 폰만 올리고 보호자는 읽는다(trails 규칙). 안드로이드의 Blob 은 아이폰에서 Data 다.
        let 처음 = try await LimitRepository.fetchIcons(familyId: familyId, childUid: 아이, version: "1-x")
        #expect(처음 == nil)
        try await child.db.collection("families").document(familyId)
            .collection("children").document(아이).collection("trails").document("app-icons")
            .setData(["version": "1-x", "icons": [["packageName": "com.a", "image": Data([1, 2, 3])]]])
        let 아이콘 = try await LimitRepository.fetchIcons(familyId: familyId, childUid: 아이, version: "1-x")
        #expect(아이콘 == AppIconsDoc(version: "1-x", icons: ["com.a": Data([1, 2, 3])]))
    }

    @Test("아이 폰이 올린 지난 날 사용 기록을 보호자가 읽는다 — 없는 날은 nil")
    func 지난_날_사용_읽기() async throws {
        let (guardian, familyId, code) = try await 가족을_만든다()
        let child = try await EmulatorHarness.freshChildSession()
        try await EmulatorHarness.joinAsChild(child, familyId: familyId, joinCode: code)
        #expect(Auth.auth().currentUser?.uid == guardian, "읽는 쪽은 보호자 세션이어야 한다")
        try await child.db.collection("families").document(familyId)
            .collection("children").document(child.uid).collection("trails").document("usage-2026-11-27")
            .setData([
                "dayKey": "2026-11-27", "totalMinutes": 75, "usageAccess": true,
                "apps": [["packageName": "com.a", "label": "게임", "minutes": 75]],
                "others": [["packageName": "com.phone", "label": "전화", "minutes": 5]],
            ])
        let 그날 = try await LimitRepository.fetchUsageDay(familyId: familyId, childUid: child.uid, dayKey: "2026-11-27")
        #expect(그날?.totalMinutes == 75)
        #expect(그날?.apps.map(\.packageName) == ["com.a"])
        #expect(그날?.others.map(\.packageName) == ["com.phone"])
        let 없는_날 = try await LimitRepository.fetchUsageDay(familyId: familyId, childUid: child.uid, dayKey: "2026-11-20")
        #expect(없는_날 == nil)
    }
}

// MARK: - 사용 시간 화면의 판단

private final class 가짜_제한_서버: Sendable {
    struct 상태 {
        var 명령: [String] = []
        var 저장: [LimitsDoc] = []
        var 풀기: [Int64] = []
        var 한도_읽기 = 0
        /// 명령 종류별 아이 폰의 대답. 없으면 대답하지 않는다.
        var 대답: [String: (state: String, error: String)] = ["query_usage": ("done", "")]
        var 사용 = UsageDoc()
        var 한도 = LimitsDoc()
        /// 폰에 남아 있는 설정. `nil` 이면 남은 것이 없다.
        var 남은_한도: LimitsDoc?
        var 잠금: [Bool] = []
        var 아이콘: AppIconsDoc?
        var 아이콘_읽기: [String] = []
        var 지난_사용: [String: UsageDoc] = [:]
        var 지난_읽기: [String] = []
    }
    let 잠금: OSAllocatedUnfairLock<상태>

    init(_ 초기: 상태 = 상태()) { 잠금 = OSAllocatedUnfairLock(uncheckedState: 초기) }

    var 지금_상태: 상태 { 잠금.withLockUnchecked { $0 } }
}

@MainActor
struct LimitsViewModelTests {

    private static func 오늘_사용(권한: Bool = true) -> UsageDoc {
        var usage = UsageDoc()
        usage.dayKey = "2026-11-28"
        usage.updatedAt = 지금
        usage.totalMinutes = 50
        usage.apps = [
            AppUsageDoc(packageName: "b", label: "나", minutes: 40),
            AppUsageDoc(packageName: "a", label: "가", minutes: 10),
        ]
        usage.usageAccess = 권한
        usage.blocker = 권한
        usage.uninstallGuard = 권한
        usage.canLock = true
        return usage
    }

    private func 만든다(
        _ server: 가짜_제한_서버,
        memberPlatform: String = "",
        platforms: ChildPlatformStore = ChildPlatformStore(defaults: TestDefaults.isolated("Limits")),
        읽기_전용: Bool = false
    ) -> LimitsViewModel {
        LimitsViewModel(
            familyId: "f", childUid: "c", platforms: platforms, 읽기_전용: 읽기_전용,
            memberFetch: { _, _ in
                var member = MemberDoc(role: .child, displayName: "", updatedAt: 0, joinedAt: 0)
                member.platform = memberPlatform
                return member
            },
            limitsFetch: { _, _ in
                server.잠금.withLockUnchecked { $0.한도_읽기 += 1; return $0.한도 }
            },
            limitsCached: { _, _ in
                guard let doc = server.지금_상태.남은_한도 else { throw LimitRepositoryError.offline }
                return doc
            },
            usageFetch: { _, _ in server.지금_상태.사용 },
            usageCached: { _, _ in nil },
            iconsFetch: { _, _, version in
                server.잠금.withLockUnchecked { $0.아이콘_읽기.append(version); return $0.아이콘 }
            },
            usageDayFetch: { _, _, day in
                server.잠금.withLockUnchecked { $0.지난_읽기.append(day); return $0.지난_사용[day] }
            },
            limitsSave: { _, _, doc in server.잠금.withLockUnchecked { $0.저장.append(doc) } },
            unlockSave: { _, _, until in server.잠금.withLockUnchecked { $0.풀기.append(until) } },
            commandSend: { _, _, type, _ in
                server.잠금.withLockUnchecked { $0.명령.append(type) }
                return type
            },
            commandObserve: { _, _, id, onChange, _ in
                if let reply = server.지금_상태.대답[id] {
                    onChange(CommandDoc(id: id, ["type": id, "state": reply.state, "error": reply.error]))
                }
                return TestListenerRegistration()
            },
            serverNow: { _ in 지금 },
            deviceNow: { 지금 },
            sleep: { millis in
                // 대답 기다리기(60초)만 곧바로 끝낸다. 보내기(15초) 경주는 쓰기가 이기게 길게 둔다.
                if millis == 60_000 {
                    try? await Task.sleep(nanoseconds: 30_000_000)
                } else {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            },
            zone: 서울
        )
    }

    @Test("날짜를 넘기면 그 날의 문서를 읽고, 오늘까지 오면 다시 오늘을 본다")
    func 지난_날_넘기기() async {
        var 상태 = 가짜_제한_서버.상태()
        상태.사용 = Self.오늘_사용()
        var 어제 = Self.오늘_사용()
        어제.dayKey = "2026-11-27"
        어제.totalMinutes = 75
        어제.apps = [AppUsageDoc(packageName: "y", label: "어제앱", minutes: 75)]
        상태.지난_사용 = ["2026-11-27": 어제]
        let server = 가짜_제한_서버(상태)
        let model = 만든다(server)
        await model.읽는다()
        let 오늘_제목 = model.날짜_제목

        await model.날짜를_넘긴다(-1)
        #expect(model.pastDay == "2026-11-27")
        #expect(model.날짜_제목 != 오늘_제목)
        #expect(model.오늘_문구.contains("1"))
        #expect(model.확인_문구 == nil)
        #expect(model.띠_범례.map(\.id) == ["y"])
        // 아래 목록은 지난 날을 봐도 오늘 것이다(막기 스위치가 거기 있다).
        #expect(model.앱_줄.map(\.packageName) == ["b", "a"])

        await model.날짜를_넘긴다(-1)
        #expect(model.pastDay == "2026-11-26")
        #expect(model.pastUsage == nil)
        #expect(model.오늘_문구 == String(localized: "timeline_empty"))
        #expect(model.띠_범례.isEmpty)

        await model.날짜를_넘긴다(1)
        await model.날짜를_넘긴다(1)
        #expect(model.pastDay == nil)
        #expect(model.날짜_제목 == 오늘_제목)
        #expect(model.띠_범례.map(\.id) == ["b", "a"])
        #expect(server.지금_상태.지난_읽기 == ["2026-11-27", "2026-11-26", "2026-11-27"])

        // 내일로는 못 간다.
        await model.날짜를_넘긴다(1)
        #expect(model.pastDay == nil)
    }

    @Test("막을 수 없는 앱은 시간만 보이고, 막기 대상에는 안 들어간다")
    func 막을_수_없는_앱() async {
        var 상태 = 가짜_제한_서버.상태()
        var 오늘 = Self.오늘_사용()
        오늘.others = [AppUsageDoc(packageName: "phone", label: "전화", minutes: 90)]
        상태.사용 = 오늘
        // 예전에 걸어 둔 제한이 남아 있어도 막은 것처럼 보이지 않는다.
        상태.한도.apps = [AppLimitDoc(packageName: "phone", label: "전화", minutes: 0)]
        let server = 가짜_제한_서버(상태)
        let model = 만든다(server)
        await model.읽는다()

        let 전화 = model.앱_줄.first { $0.packageName == "phone" }
        #expect(전화?.fixed == true)
        #expect(전화?.limitMinutes == nil)
        #expect(전화?.blocked == false)
        #expect(전화?.usedMinutes == 90)
        #expect(model.앱_줄.filter(\.fixed).count == 1)
        #expect(model.띠_범례.first?.id == "phone")

        await model.모두_막는다()
        let 막힌_앱 = Set((server.지금_상태.저장.last?.apps ?? []).filter { $0.minutes == 0 && $0.packageName != "phone" }.map(\.packageName))
        #expect(막힌_앱 == ["a", "b"])
    }

    @Test("아이폰 아이(멤버 문서)는 읽지도 명령을 만들지도 않고 못 건다고 말한다")
    func 아이폰_아이() async {
        let server = 가짜_제한_서버()
        let vm = 만든다(server, memberPlatform: "ios")
        await vm.읽는다()
        await vm.저장한다()
        await vm.풀어주기를_토글한다()
        await vm.사용_시간을_묻는다()
        #expect(vm.아이폰_아이)
        #expect(!vm.편집할_수_있나)
        #expect(vm.경고_문구 == String(localized: "limits_ios"))
        let s = server.지금_상태
        #expect(s.명령.isEmpty && s.저장.isEmpty && s.풀기.isEmpty && s.한도_읽기 == 0)
    }

    @Test("멤버 문서에 platform 이 없는 옛 아이폰 아이는 상태 문서에서 기억한 값으로 안다")
    func 옛_아이폰_아이() async {
        let platforms = ChildPlatformStore(defaults: TestDefaults.isolated("Limits"))
        platforms.remember(childUid: "c", platform: .iOS)
        let server = 가짜_제한_서버()
        let vm = 만든다(server, platforms: platforms)
        await vm.읽는다()
        #expect(vm.아이폰_아이)
        #expect(server.지금_상태.명령.isEmpty)
    }

    @Test("들어오면 사용 시간을 묻고, 저장하면 한 번 더 물어 걸렸는지까지 확인한다")
    func 저장하고_적용() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = Self.오늘_사용()
        let server = 가짜_제한_서버(초기)
        let vm = 만든다(server)
        await vm.읽는다()
        #expect(server.지금_상태.명령 == ["query_usage"])
        #expect(vm.오늘_기록?.totalMinutes == 50)
        #expect(!vm.저장할_수_있나, "바뀐 것이 없으면 저장 버튼은 꺼져 있다")
        vm.전체_시간을_켠다(true)
        #expect(vm.draft.totalMinutes == 180)
        #expect(vm.저장할_수_있나)
        await vm.저장한다()
        let s = server.지금_상태
        #expect(s.명령 == ["query_usage", "query_usage"])
        #expect(s.저장.map(\.totalMinutes) == [180])
        #expect(vm.상태_문구 == String(localized: "limits_saved_applied"))
        #expect(!vm.바뀐_것이_있다)
    }

    @Test("아이 폰의 권한이 꺼져 있으면 적용했다고 말하지 않는다")
    func 권한_빠짐() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = Self.오늘_사용(권한: false)
        let vm = 만든다(가짜_제한_서버(초기))
        await vm.읽는다()
        vm.전체_시간을_켠다(true)
        await vm.저장한다()
        #expect(vm.상태_문구 == String(localized: "limits_permission_missing"))
    }

    @Test("옛 버전 아이 폰(unknown type)은 업데이트하라고 말한다")
    func 옛_버전() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.대답 = ["query_usage": ("failed", "unknown type")]
        let vm = 만든다(가짜_제한_서버(초기))
        await vm.읽는다()
        #expect(vm.아이_폰이_옛_버전)
        vm.전체_시간을_켠다(true)
        await vm.저장한다()
        #expect(vm.상태_문구 == String(localized: "limits_child_outdated"))
    }

    @Test("아이 폰이 대답하지 않으면 저장만 됐다고 말한다")
    func 대답_없음() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.대답 = [:]
        let vm = 만든다(가짜_제한_서버(초기))
        await vm.읽는다()
        #expect(vm.대답_없음)
        vm.전체_시간을_켠다(true)
        await vm.저장한다()
        #expect(vm.상태_문구 == String(localized: "limits_saved_waiting"))
    }

    @Test("삭제 막기가 꺼져 있으면 적용했다는 말 뒤에 켜 달라고 덧붙인다")
    func 삭제_막기_꺼짐() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = Self.오늘_사용()
        초기.사용.uninstallGuard = false
        let vm = 만든다(가짜_제한_서버(초기))
        await vm.읽는다()
        vm.전체_시간을_켠다(true)
        await vm.저장한다()
        #expect(vm.상태_문구 == String(localized: "limits_saved_applied") + "\n" + String(localized: "limits_guard_missing"))
    }

    @Test("막기를 모르는 아이 앱에 앱을 막으면 업데이트하라고 말한다")
    func 막기를_모르는_앱() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = Self.오늘_사용()
        초기.사용.canLock = false
        let vm = 만든다(가짜_제한_서버(초기))
        await vm.읽는다()
        vm.앱_시간을_정한다(vm.앱_줄[0], 분: 0)
        await vm.저장한다()
        #expect(vm.상태_문구 == String(localized: "limits_child_outdated"))
    }

    @Test("폰에 남은 값을 먼저 보이고 서버 값으로 바꾼다")
    func 남은_값_먼저() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.남은_한도 = { var d = LimitsDoc(); d.totalMinutes = 60; return d }()
        초기.한도.totalMinutes = 120
        let vm = 만든다(가짜_제한_서버(초기))
        await vm.읽는다()
        #expect(vm.saved?.totalMinutes == 120)
        #expect(vm.draft.totalMinutes == 120)
    }

    @Test("사용 기록 접근이 꺼진 폰의 0분은 '안 썼다'가 아니다 — 오늘 시간과 띠를 보이지 않는다")
    func 못_잰_값() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = Self.오늘_사용(권한: false)
        let vm = 만든다(가짜_제한_서버(초기))
        await vm.읽는다()
        #expect(vm.오늘_문구 == String(localized: "limits_today_unknown"))
        #expect(vm.띠_조각.isEmpty && vm.띠_범례.isEmpty)
        #expect(vm.앱_줄.allSatisfy { $0.barFraction == nil })
        #expect(vm.앱_줄.first?.detail == String(localized: "limits_none"))
    }

    @Test("띠는 많이 쓴 네 앱과 나머지 한 조각, 범례는 셋이다")
    func 띠() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = Self.오늘_사용()
        초기.사용.apps = [("a", 5), ("b", 60), ("c", 30), ("d", 20), ("e", 10), ("f", 3), ("g", 0)]
            .map { AppUsageDoc(packageName: $0.0, label: $0.0, minutes: $0.1) }
        let vm = 만든다(가짜_제한_서버(초기))
        await vm.읽는다()
        #expect(vm.띠_조각.map(\.minutes) == [60, 30, 20, 10, 8])
        #expect(vm.띠_조각.last?.colorIndex == nil)
        #expect(vm.띠_범례.map(\.id) == ["b", "c", "d"])
        #expect(vm.앱_줄.first { $0.packageName == "b" }?.barFraction == 1)
        #expect(vm.앱_줄.first { $0.packageName == "f" }?.barFraction == 0.05)
    }

    @Test("앱 색 번호는 안드로이드의 String.hashCode 와 같다")
    func 앱_색() {
        #expect(LimitsViewModel.앱_색_번호("com.a") == 2)
        #expect(LimitsViewModel.앱_색_번호("com.kakao.talk") == 3)
    }

    @Test("30분 풀어주기는 서버 시각 +30분을 병합하고, 다시 누르면 0 으로 잠근다")
    func 풀어주기() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.한도.totalMinutes = 60
        let server = 가짜_제한_서버(초기)
        let vm = 만든다(server)
        await vm.읽는다()
        #expect(vm.풀어줄_수_있나)
        await vm.풀어주기를_토글한다()
        #expect(vm.풀려_있다)
        await vm.풀어주기를_토글한다()
        #expect(!vm.풀려_있다)
        #expect(server.지금_상태.풀기 == [지금 + 30 * 60_000, 0])
        #expect(!vm.바뀐_것이_있다, "풀어주기는 저장할 변경이 아니다")
    }

    @Test("걸린 제한이 없으면 풀어줄 것도 없고, 잠겨 있으면 확인 줄이 잠금을 먼저 말한다")
    func 풀어줄_것() async {
        let 빈 = 만든다(가짜_제한_서버())
        await 빈.읽는다()
        #expect(!빈.풀어줄_수_있나)

        var 초기 = 가짜_제한_서버.상태()
        초기.한도.locked = true
        초기.사용 = Self.오늘_사용()
        let 잠긴 = 만든다(가짜_제한_서버(초기))
        await 잠긴.읽는다()
        #expect(잠긴.풀어줄_수_있나)
        #expect(잠긴.확인_문구?.hasPrefix(String(localized: "lock_title_on") + " · ") == true)
    }

    @Test("읽기 전용 확인에서는 명령도 저장도 만들지 않는다")
    func 읽기_전용() async {
        let server = 가짜_제한_서버()
        let vm = 만든다(server, 읽기_전용: true)
        await vm.읽는다()
        vm.전체_시간을_켠다(true)
        await vm.저장한다()
        await vm.풀어주기를_토글한다()
        let s = server.지금_상태
        #expect(s.명령.isEmpty && s.저장.isEmpty && s.풀기.isEmpty)
    }

    @Test("앱 줄은 저장해 둔 앱 먼저, 그다음 많이 쓴 순이다 — 고르는 동안에는 줄이 달아나지 않는다")
    func 앱_줄() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = Self.오늘_사용()
        초기.한도.apps = [AppLimitDoc(packageName: "gone", label: "지운 앱", minutes: 15)]
        let vm = 만든다(가짜_제한_서버(초기))
        await vm.읽는다()
        #expect(vm.앱_줄.map(\.packageName) == ["gone", "b", "a"])
        vm.앱_시간을_정한다(vm.앱_줄[2], 분: 0)
        #expect(vm.앱_줄.map(\.packageName) == ["gone", "b", "a"])
        #expect(vm.앱_줄[2].blocked)
        #expect(vm.앱_줄[2].detail == String(localized: "limits_blocked"))
        vm.앱_시간을_정한다(vm.앱_줄[2], 분: nil)
        #expect(vm.draft.apps.map(\.packageName) == ["gone"])
        #expect(!vm.바뀐_것이_있다)
        #expect(LimitsViewModel.appChoices.prefix(3) == [LimitsViewModel.noLimit, LimitsViewModel.always, 0])
    }

    /// 보통 앱, 기본 앱(문자), "보통"으로 바꾼 기본 앱(시계), 부모가 허용한 앱, 설정.
    private static func 앱이_여럿() -> 가짜_제한_서버.상태 {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = 오늘_사용()
        초기.사용.apps = [
            AppUsageDoc(packageName: "game", label: "게임", minutes: 50),
            AppUsageDoc(packageName: "sms", label: "문자", minutes: 4, basic: true),
            AppUsageDoc(packageName: "clock", label: "시계", minutes: 3, basic: true),
            AppUsageDoc(packageName: "dict", label: "사전", minutes: 2),
            AppUsageDoc(packageName: LimitsViewModel.settingsPackage, label: "설정", minutes: 1, basic: true),
        ]
        초기.한도.lockable = ["clock"]
        초기.한도.alwaysOn = ["dict"]
        return 초기
    }

    private func 줄(_ vm: LimitsViewModel, _ package: String) -> LimitsViewModel.AppRow {
        vm.앱_줄.first { $0.packageName == package }!
    }

    @Test("기본 앱과 허용한 앱은 잠가도 쓰고, 설정은 어떻게 골라도 빠지지 않는다")
    func 빠지는_앱() async {
        let vm = 만든다(가짜_제한_서버(Self.앱이_여럿()))
        await vm.읽는다()
        #expect(vm.앱_줄.filter(\.exempt).map(\.packageName).sorted() == ["dict", "sms"])
        #expect(vm.지금_선택(줄(vm, "sms")) == LimitsViewModel.always)
        #expect(vm.지금_선택(줄(vm, "clock")) == LimitsViewModel.noLimit)
        #expect(!vm.선택지(줄(vm, LimitsViewModel.settingsPackage)).contains(LimitsViewModel.always))
        #expect(vm.선택지(줄(vm, "game")).contains(LimitsViewModel.always))
        #expect(줄(vm, "sms").detail
                == String(format: String(localized: "limits_today_format"), LimitsViewModel.시간(4))
                + " · " + String(localized: "limits_always"))
    }

    @Test("앱을 고른 값은 안드로이드와 같은 칸에 적힌다")
    func 앱_고르기() async {
        let vm = 만든다(가짜_제한_서버(Self.앱이_여럿()))
        await vm.읽는다()
        vm.앱을_고른다(줄(vm, "sms"), 선택: LimitsViewModel.noLimit)
        #expect(vm.draft.lockable == ["clock", "sms"])
        vm.앱을_고른다(줄(vm, "sms"), 선택: LimitsViewModel.always)
        #expect(vm.draft.lockable == ["clock"])
        #expect(vm.draft.alwaysOn == ["dict"], "기본 앱은 '보통' 표시만 지우면 허용이다")
        vm.앱을_고른다(줄(vm, "game"), 선택: LimitsViewModel.always)
        #expect(vm.draft.alwaysOn == ["dict", "game"])
        vm.앱을_고른다(줄(vm, "game"), 선택: 30)
        #expect(vm.draft.apps == [AppLimitDoc(packageName: "game", label: "게임", minutes: 30)])
        #expect(vm.draft.alwaysOn == ["dict", "game"], "시간을 정해도 허용 표시는 남는다")
        vm.앱을_고른다(줄(vm, "game"), 선택: LimitsViewModel.noLimit)
        #expect(vm.draft.apps.isEmpty && vm.draft.alwaysOn == ["dict"])
        #expect(vm.draft.lockable == ["clock"], "보통 앱은 lockable 에 적지 않는다")
    }

    @Test("모두 막기는 허용한 앱을 빼고 막아 바로 저장하고, 모두 풀기는 막은 것만 푼다")
    func 모두_막기() async {
        var 초기 = Self.앱이_여럿()
        초기.한도.apps = [AppLimitDoc(packageName: "sms", label: "문자", minutes: 15)]
        let server = 가짜_제한_서버(초기)
        let vm = 만든다(server)
        await vm.읽는다()
        #expect(!vm.풀_것이_있나)
        await vm.모두_막는다()
        let 막음 = server.지금_상태.저장.last!
        #expect(막음.apps.filter { $0.minutes == 0 }.map(\.packageName).sorted()
                == ["clock", LimitsViewModel.settingsPackage, "game"].sorted())
        #expect(막음.apps.contains { $0.packageName == "sms" && $0.minutes == 15 })
        #expect(vm.상태_문구 == String(localized: "limits_saved_applied"))
        #expect(vm.풀_것이_있나)
        await vm.모두_푼다()
        #expect(server.지금_상태.저장.last!.apps.map(\.packageName) == ["sms"])
        #expect(!vm.바뀐_것이_있다)
    }

    @Test("즐겨찾기: 막은 앱이 있어야 만들고, 같은 이름은 갈아 끼우고, 누르면 막은 앱이 목록과 같아진다")
    func 즐겨찾기() async {
        var 초기 = Self.앱이_여럿()
        초기.한도.apps = [AppLimitDoc(packageName: "sms", label: "문자", minutes: 15)]
        let server = 가짜_제한_서버(초기)
        let vm = 만든다(server)
        await vm.읽는다()
        #expect(!vm.목록을_만들_수_있나())
        #expect(vm.상태_문구 == String(localized: "limits_favorite_need_blocked"))

        vm.앱_시간을_정한다(줄(vm, "game"), 분: 0)
        #expect(vm.목록을_만들_수_있나())
        await vm.즐겨찾기를_저장한다(이름: "  공부  ")
        #expect(server.지금_상태.저장.last!.favorites == [FavoriteDoc(name: "공부", packages: ["game"])])
        #expect(vm.즐겨찾기.filter { !$0.builtin }.map(\.title) == ["공부 (1)"])
        #expect(vm.즐겨찾기.last?.active == true)

        vm.앱_시간을_정한다(줄(vm, "game"), 분: nil)
        vm.앱_시간을_정한다(줄(vm, "clock"), 분: 0)
        #expect(vm.즐겨찾기.last?.active == false)
        await vm.즐겨찾기를_건다(vm.draft.favorites[0])
        let 건_뒤 = server.지금_상태.저장.last!
        #expect(건_뒤.apps.filter { $0.minutes == 0 } == [AppLimitDoc(packageName: "game", label: "게임", minutes: 0)])
        #expect(건_뒤.apps.contains { $0.packageName == "sms" && $0.minutes == 15 })

        vm.앱_시간을_정한다(줄(vm, "clock"), 분: 0)
        await vm.즐겨찾기를_바꾼다(vm.draft.favorites[0])
        #expect(vm.draft.favorites.count == 1)
        #expect(Set(vm.draft.favorites[0].packages) == ["game", "clock"])
        await vm.즐겨찾기를_지운다(vm.draft.favorites[0])
        #expect(server.지금_상태.저장.last!.favorites.isEmpty)
    }

    @Test("'기본만 허용'은 늘 맨 앞에 있고, 기본 앱과 카카오톡·플레이 스토어 등만 남기고 막아 저장한다")
    func 기본만_허용() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = Self.오늘_사용()
        초기.사용.apps = [
            AppUsageDoc(packageName: "game", label: "게임", minutes: 5),
            AppUsageDoc(packageName: "com.kakao.talk", label: "카카오톡", minutes: 4),
            AppUsageDoc(packageName: "com.android.vending", label: "Play 스토어", minutes: 3),
            AppUsageDoc(packageName: "sms", label: "문자", minutes: 2, basic: true),
            AppUsageDoc(packageName: "com.android.settings", label: "설정", minutes: 1),
        ]
        초기.한도.apps = [AppLimitDoc(packageName: "com.kakao.talk", label: "카카오톡", minutes: 0)]
        let 이름 = String(localized: "limits_favorite_default")
        초기.한도.favorites = [FavoriteDoc(name: 이름, packages: ["sms"])]
        let server = 가짜_제한_서버(초기)
        let vm = 만든다(server)
        await vm.읽는다()
        #expect(vm.즐겨찾기.map(\.builtin) == [true, false])
        #expect(Set(vm.즐겨찾기.map(\.id)).count == 2, "부모가 같은 이름으로 만든 목록과 섞이지 않는다")
        let 기본 = vm.즐겨찾기[0]
        #expect(기본.title == 이름)
        #expect(!기본.active)
        await vm.즐겨찾기를_건다(기본.doc)
        let 막음 = server.지금_상태.저장.last!.apps.filter { $0.minutes == 0 }.map(\.packageName)
        #expect(막음.sorted() == ["com.android.settings", "game"])
        #expect(vm.즐겨찾기[0].active)
        #expect(!LimitsViewModel.새_목록_제목.hasPrefix("+"))
    }

    @Test("남길 것밖에 없으면 '기본만 허용'을 보이지 않는다")
    func 기본만_허용_없음() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = Self.오늘_사용()
        초기.사용.apps = [AppUsageDoc(packageName: "sms", label: "문자", minutes: 2, basic: true)]
        let vm = 만든다(가짜_제한_서버(초기))
        await vm.읽는다()
        #expect(vm.즐겨찾기.isEmpty)
    }

    @Test("읽기 전용 확인에서는 모두 막기도 즐겨찾기도 아무것도 쓰지 않는다")
    func 한_번에_읽기_전용() async {
        let server = 가짜_제한_서버(Self.앱이_여럿())
        let vm = 만든다(server, 읽기_전용: true)
        await vm.읽는다()
        await vm.모두_막는다()
        #expect(vm.draft.apps.isEmpty)
        #expect(server.지금_상태.저장.isEmpty && server.지금_상태.명령.isEmpty)
    }

    @Test("아이콘은 버전이 있을 때 받고, 같은 버전은 다시 받지 않는다")
    func 아이콘() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = Self.오늘_사용()
        초기.사용.iconsVersion = "1-a"
        초기.아이콘 = AppIconsDoc(version: "1-a", icons: ["b": Data([7])])
        let server = 가짜_제한_서버(초기)
        let vm = 만든다(server)
        await vm.읽는다()
        await vm.아이콘_작업?.value
        #expect(vm.아이콘 == ["b": Data([7])])
        await vm.사용_시간을_묻는다()
        await vm.아이콘_작업?.value
        #expect(server.지금_상태.아이콘_읽기 == ["1-a"])
    }

    @Test("아이 폰이 올리는 WEBP 아이콘을 아이폰이 그릴 수 있다")
    func 웹피() {
        let data = Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA")!
        #expect(UIImage(data: data) != nil)
    }
}

// MARK: - 전체 잠금 카드의 판단

@MainActor
struct LockCardViewModelTests {

    private final class 상자: Sendable {
        let 콜백 = TestCallbackBox<(LimitsDoc) -> Void>()
        let 시각 = OSAllocatedUnfairLock(initialState: 지금)
        let 리스너 = TestListenerRegistration()
    }

    private static func 아이_폰(canLock: Bool = true, blocker: Bool = true, guard 삭제_막기: Bool = true) -> UsageDoc {
        var usage = UsageDoc()
        usage.canLock = canLock
        usage.blocker = blocker
        usage.uninstallGuard = 삭제_막기
        return usage
    }

    private func 만든다(
        _ server: 가짜_제한_서버, _ box: 상자,
        memberPlatform: String = "", 읽기_전용: Bool = false
    ) -> LockCardViewModel {
        LockCardViewModel(
            familyId: "f", childUid: "c",
            platforms: ChildPlatformStore(defaults: TestDefaults.isolated("Lock")),
            읽기_전용: 읽기_전용,
            limitsObserve: { _, _, onChange, _ in
                box.콜백.set(onChange)
                return box.리스너
            },
            memberFetch: { _, _ in
                var member = MemberDoc(role: .child, displayName: "", updatedAt: 0, joinedAt: 0)
                member.platform = memberPlatform
                return member
            },
            usageFetch: { _, _ in server.지금_상태.사용 },
            lockSave: { _, _, locked in server.잠금.withLockUnchecked { $0.잠금.append(locked) } },
            commandSend: { _, _, type, _ in
                server.잠금.withLockUnchecked { $0.명령.append(type) }
                return type
            },
            commandObserve: { _, _, id, onChange, _ in
                if let reply = server.지금_상태.대답[id] {
                    onChange(CommandDoc(id: id, ["type": id, "state": reply.state, "error": reply.error]))
                }
                return TestListenerRegistration()
            },
            deviceNow: { box.시각.withLock { $0 } },
            sleep: { millis in
                try? await Task.sleep(nanoseconds: millis == 15_000 ? 2_000_000_000 : 30_000_000)
            }
        )
    }

    private func 기다린다(_ 조건: () -> Bool) async {
        for _ in 0..<200 where !조건() {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func 보인다(_ vm: LockCardViewModel, _ box: 상자, _ doc: LimitsDoc) async {
        vm.시작한다()
        box.콜백.value?(doc)
        await 기다린다 { vm.doc == doc }
    }

    @Test("설정을 읽기 전에는 못 누르고, 잠그면 locked 를 쓰고 아이 폰에 물어 결과를 말한다")
    func 잠근다() async {
        var 초기 = 가짜_제한_서버.상태()
        초기.사용 = Self.아이_폰()
        let server = 가짜_제한_서버(초기)
        let box = 상자()
        let vm = 만든다(server, box)
        #expect(!vm.누를_수_있나)
        await 보인다(vm, box, LimitsDoc())
        #expect(vm.누를_수_있나)
        #expect(vm.버튼_글 == String(localized: "lock_button"))
        #expect(vm.설명 == String(localized: "lock_off_desc"))
        await vm.누른다()
        #expect(server.지금_상태.잠금 == [true])
        #expect(server.지금_상태.명령 == ["query_usage"])
        #expect(vm.상태_문구 == String(localized: "lock_done"))
        #expect(!vm.바쁨)
    }

    @Test("잠겨 있으면 누를 때 푼다")
    func 푼다() async {
        let server = 가짜_제한_서버()
        let box = 상자()
        let vm = 만든다(server, box)
        var doc = LimitsDoc()
        doc.locked = true
        await 보인다(vm, box, doc)
        #expect(vm.잠겨_있나)
        #expect(vm.제목 == String(localized: "lock_title_on"))
        await vm.누른다()
        #expect(server.지금_상태.잠금 == [false])
        #expect(vm.상태_문구 == String(localized: "lock_released"))
    }

    @Test("풀어주기 중에는 잠긴 것이 아니고, 끝나는 순간 다시 잠긴 모양이 된다")
    func 풀어주기_만료() async {
        let box = 상자()
        let vm = 만든다(가짜_제한_서버(), box)
        var doc = LimitsDoc()
        doc.locked = true
        doc.unlockUntil = 지금 + 60_000
        await 보인다(vm, box, doc)
        #expect(!vm.잠겨_있나)
        #expect(vm.설명 == String(format: String(localized: "limits_unlocked_until"), LimitsViewModel.시각(doc.unlockUntil)))
        box.시각.withLock { $0 = 지금 + 61_000 }
        await 기다린다 { vm.잠겨_있나 }
        #expect(vm.잠겨_있나)
    }

    @Test("결과 문구 — 옛 앱, 대답 없음, 접근성 꺼짐, 삭제 막기 꺼짐")
    func 결과() {
        typealias O = ChildApply.Outcome
        let 문구 = { (o: O) in LockCardViewModel.결과_문구(잠금: true, o) }
        #expect(문구(O(answer: .outdated)) == String(localized: "limits_child_outdated"))
        #expect(문구(O(answer: .none)) == String(localized: "limits_saved_waiting"))
        #expect(문구(O(answer: .done, usage: nil)) == String(localized: "limits_child_outdated"))
        #expect(문구(O(answer: .done, usage: Self.아이_폰(canLock: false))) == String(localized: "limits_child_outdated"))
        #expect(문구(O(answer: .done, usage: Self.아이_폰(blocker: false))) == String(localized: "lock_needs_blocker"))
        #expect(문구(O(answer: .done, usage: Self.아이_폰(guard: false)))
                == String(localized: "lock_done") + "\n" + String(localized: "limits_guard_missing"))
    }

    @Test("아이폰 아이와 읽기 전용 확인에서는 쓰지 않는다")
    func 못_쓰는_경우() async {
        for (platform, 읽기_전용) in [("ios", false), ("", true)] {
            let server = 가짜_제한_서버()
            let box = 상자()
            let vm = 만든다(server, box, memberPlatform: platform, 읽기_전용: 읽기_전용)
            await 보인다(vm, box, LimitsDoc())
            if platform == "ios" {
                await 기다린다 { vm.아이폰_아이 }
                #expect(!vm.누를_수_있나)
                #expect(vm.설명 == String(localized: "limits_ios"))
            }
            await vm.누른다()
            #expect(server.지금_상태.잠금.isEmpty && server.지금_상태.명령.isEmpty)
        }
    }

    @Test("정리하면 설정 리스너를 뗀다")
    func 정리() async {
        let box = 상자()
        let vm = 만든다(가짜_제한_서버(), box)
        vm.시작한다()
        vm.정리한다()
        #expect(box.리스너.removed)
    }
}

// MARK: - 지도를 열면 위치 묻기

@MainActor
struct MapAutoLocateTests {

    init() async { await EmulatorHarness.start() }

    private final class 기록: Sendable {
        let 명령 = OSAllocatedUnfairLock(initialState: [String]())
        let 시각 = OSAllocatedUnfairLock(initialState: Int64(1_000_000))
    }

    private func 만든다(_ log: 기록, platform: ChildPlatform, 읽기_전용: Bool = false) -> MapViewModel {
        let platforms = ChildPlatformStore(defaults: TestDefaults.isolated("AutoLocate"))
        platforms.remember(childUid: "c", platform: platform)
        return MapViewModel(
            familyId: "f", childUid: "c", platforms: platforms,
            commandSend: { _, _, type, _ in
                log.명령.withLock { $0.append(type) }
                return "id"
            },
            commandObserve: { _, _, _, onChange, _ in
                onChange(CommandDoc(id: "id", ["type": "locate_now", "state": "done"]))
                return TestListenerRegistration()
            },
            dayLoad: { _, _, _ in (nil, nil) },
            읽기_전용: 읽기_전용,
            monotonicNow: { log.시각.withLock { $0 } }
        )
    }

    private func 대답을_기다린다(_ vm: MapViewModel) async {
        for _ in 0..<200 where vm.commandProgress.isInFlight {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @Test("지도를 보면 한 번 묻고, 60초 안에는 다시 묻지 않는다")
    func 육십초에_한_번() async {
        let log = 기록()
        let vm = 만든다(log, platform: .android)
        await vm.지도를_보게_되었다()
        await 대답을_기다린다(vm)
        log.시각.withLock { $0 += 59_000 }
        await vm.지도를_보게_되었다()
        #expect(log.명령.withLock { $0 } == ["locate_now"])
        log.시각.withLock { $0 += 1_000 }
        await vm.지도를_보게_되었다()
        await 대답을_기다린다(vm)
        #expect(log.명령.withLock { $0 } == ["locate_now", "locate_now"])
        vm.정리한다()
    }

    @Test("아이폰 아이, 읽기 전용 확인, 정리한 뒤에는 묻지 않는다")
    func 묻지_않는다() async {
        let log = 기록()
        await 만든다(log, platform: .iOS).지도를_보게_되었다()
        await 만든다(log, platform: .android, 읽기_전용: true).지도를_보게_되었다()
        let 닫힌 = 만든다(log, platform: .android)
        닫힌.정리한다()
        await 닫힌.지도를_보게_되었다()
        #expect(log.명령.withLock { $0 }.isEmpty)
    }
}

// MARK: - 지도: 하루 기록보다 아이 위치 먼저

@MainActor
struct MapPositionFirstTests {

    init() async { await EmulatorHarness.start() }

    nonisolated private static func 상태(_ lat: Double) -> ChildStatusDoc {
        ChildStatusDoc(["lat": lat, "lng": 127.0, "battery": 50, "lastSeenAt": Int64(1)])!
    }

    @Test("폰에 남은 위치를 먼저 찍고 '불러오는 중'을 적은 뒤, 서버 위치가 오면 바꾸고 카메라를 다시 맞춘다")
    func 순서() async {
        let 캐시_뒤 = TestSignal()
        let 서버_뒤 = TestSignal()
        let 문1 = TestGate()
        let 문2 = TestGate()
        let vm = MapViewModel(
            familyId: "f", childUid: "c",
            platforms: ChildPlatformStore(defaults: TestDefaults.isolated("MapFirst")),
            dayLoad: { _, _, _ in
                await DayLoadStatus.arrived?(Self.상태(37.1), true)
                await 캐시_뒤.fire()
                await 문1.wait()
                await DayLoadStatus.arrived?(Self.상태(37.2), false)
                await 서버_뒤.fire()
                await 문2.wait()
                return (Self.상태(37.2), nil)
            }
        )
        let 작업 = Task { await vm.이전_날로() }

        await 캐시_뒤.wait()
        #expect(vm.상태?.lat == 37.1)
        #expect(vm.상태_줄_덮어쓰기_문구 == String(localized: "list_loading"))

        await 문1.open()
        await 서버_뒤.wait()
        #expect(vm.상태?.lat == 37.2, "하루 기록을 기다리지 않는다")
        #expect(vm.상태_줄_덮어쓰기_문구 == nil)
        #expect(vm.카메라를_다시_맞춰야_한다)
        #expect(vm.하루기록 == nil)

        await 문2.open()
        await 작업.value
        #expect(vm.상태?.lat == 37.2)
    }

    @Test("서버를 못 읽으면 '불러오는 중'을 거두고 오류를 보여준다")
    func 실패() async {
        struct 통신_실패: Error {}
        let vm = MapViewModel(
            familyId: "f", childUid: "c",
            platforms: ChildPlatformStore(defaults: TestDefaults.isolated("MapFirst")),
            dayLoad: { _, _, _ in
                await DayLoadStatus.arrived?(Self.상태(37.1), true)
                throw 통신_실패()
            }
        )
        await vm.이전_날로()
        #expect(!vm.불러오는_중)
        #expect(vm.상태?.lat == 37.1, "마지막으로 본 위치는 남긴다")
        #expect(vm.오류 != nil)
    }
}

// MARK: - 보호자 쪽 정리를 띄우는 자리

@MainActor
struct GuardianCleanupTriggerTests {

    @Test("아이 목록이 처음 들어왔을 때 한 번만 정리를 띄운다")
    func 한_번만() async {
        let 불린 = OSAllocatedUnfairLock(initialState: [[String]]())
        let 신호 = TestSignal()
        let box = TestCallbackBox<([FamilyMember]) -> Void>()
        let store = RoleStore(defaults: TestDefaults.isolated("Cleanup"))
        let model = ChildSelectorModel(
            familyId: "f", roleStore: store, 읽기_전용: false,
            membersObserve: { _, onChange, _ in
                box.set(onChange)
                return TestListenerRegistration()
            },
            cleanHistory: { _, uids in
                불린.withLock { $0.append(uids) }
                await 신호.fire()
            }
        )
        model.시작한다()
        let child = FamilyMember(uid: "a", role: "child", displayName: "", joinedAt: 1)
        box.value?([])
        box.value?([child])
        await 신호.wait()
        box.value?([child, FamilyMember(uid: "b", role: "child", displayName: "", joinedAt: 2)])
        for _ in 0..<5 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(불린.withLock { $0 } == [["a"]])
        model.정리한다()
    }
}
