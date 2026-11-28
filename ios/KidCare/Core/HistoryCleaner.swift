import FirebaseFirestore
import Foundation
import os

/// 서버가 **확인해 준** 가족 문서의 두 값. 못 확인했으면 이 값 자체가 없다(`confirmedFamily` 가 nil).
struct HistoryFamilyFacts: Sendable, Equatable {
    var createdAt: Int64?
    var keepHistory: Bool?
}

/// 기록 정리가 서버에 하는 일 넷. 판단(`HistoryCleaner`)과 Firestore 를 나눈 까닭은 판단의 **순서와 조건**을
/// 서버 없이 시험하기 위해서다 — 틀리면 영구 보관해야 할 가족의 기록이 지워진다.
protocol HistoryBackend: Sendable {
    /// 가족 문서를 **서버에서** 읽는다. 못 닿거나 시간이 넘거나 문서가 없으면 nil.
    func confirmedFamily(familyId: String) async -> HistoryFamilyFacts?
    func deleteTrails(familyId: String, childUid: String, beforeDayKey: String) async
    func deleteEvents(familyId: String, before at: Int64) async
    func deleteCommands(familyId: String, childUid: String, before createdAt: Int64) async
}

/// 30일 지난 기록을 지운다. 정본은 안드로이드 `core/HistoryCleaner.kt`. **`keepHistory` 인 가족과 이 기능 이전
/// 가족은 건드리지 않는다**(`HistoryRetention`).
///
/// ## 누가 무엇을 지우나
///
/// 보안 규칙이 정한 대로 나눈다(규칙은 그대로다).
/// - 하루 기록(`trails`)은 아이만 쓸 수 있으므로 **아이 폰**이 지운다 — 업로드가 끝난 뒤(`TrackingCoordinator`).
/// - 명령(`commands`)과 사건(`events`)은 보호자만 지울 수 있으므로 **보호자 폰**이 지운다 — 아이 목록이
///   처음 들어왔을 때(`ChildSelectorModel`).
///
/// ## 의심스러우면 지우지 않는다
///
/// 서버에서 가족 문서를 확인하지 못하면 아무것도 지우지 않는다. 캐시로 읽으면 오프라인일 때 "표시 없음"으로
/// 보일 수 있고, 지우기는 대기열에 남았다가 연결되는 순간 나간다 — 영구 보관해야 할 가족의 기록이 그렇게
/// 사라진다. 하루 늦게 지우는 것과 영영 잃는 것은 대가가 다르다.
///
/// ## 하루에 한 번
///
/// 지우는 것도 쓰기라 돌 때마다 무료 한도를 먹는다. 오늘 이미 돌았으면 다시 안 돌고, **실패해도 오늘은 다시
/// 안 돈다** — 재시도가 쓰기를 문다(`claimToday` 가 판정 전에 하루를 먼저 쓴다).
enum HistoryCleaner {

    /// 한 번에 지우는 최대 개수. 오래 꺼져 있던 폰은 며칠에 걸쳐 따라잡는다(`BATCH_LIMIT`).
    static let batchLimit = 100
    static let timeoutMillis: Int64 = 15_000
    /// 오늘 이미 돌았는지 적어 두는 자리. `LeaveFamilyModel.이_앱의_키_머리` 에 이 머리가 있어 가족에서 빠질 때
    /// 같이 지워진다.
    static let lastDayKey = "history_cleanup_last_day"

    /// 이 프로세스가 테스트인가. `PlaceNamer.테스트_중` 과 같은 신호다 — 정리 기본값이 진짜 Firestore 인
    /// 채로 주입을 잊은 테스트가 하나 생겨도 서버에 닿지 않는다.
    static let 테스트_중: Bool =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil

    // MARK: - 부르는 자리

    /// 아이 폰: 30일 지난 하루 기록. 업로드가 끝난 뒤 부른다.
    ///
    /// 실기기 읽기 전용 확인(`-readOnlyCheck`)에서는 돌지 않는다 — 지우기는 진짜 가족에 쓰는 일이다.
    static func cleanChildTrails(familyId: String, childUid: String) async {
        guard !테스트_중, !ReadOnlyCheck.isOn else { return }
        await cleanChildTrails(
            familyId: familyId, childUid: childUid,
            backend: FirestoreHistoryBackend(), defaults: .standard, now: nowMillis(), zone: .current
        )
    }

    /// 보호자 폰: 30일 지난 사건과 6개월 지난 명령. 아이 목록이 처음 들어왔을 때 한 번 부른다.
    static func cleanGuardianSide(familyId: String, childUids: [String]) async {
        guard !테스트_중, !ReadOnlyCheck.isOn else { return }
        await cleanGuardianSide(
            familyId: familyId, childUids: childUids,
            backend: FirestoreHistoryBackend(), defaults: .standard, now: nowMillis()
        )
    }

    // MARK: - 판단(주입 가능)

    static func cleanChildTrails(
        familyId: String, childUid: String,
        backend: HistoryBackend, defaults: UserDefaults, now: Int64, zone: TimeZone
    ) async {
        let today = DayPicker.todayKey(zone: zone, nowMillis: now)
        guard claimToday(defaults: defaults, todayKey: today) else { return }
        guard await mayDelete(familyId: familyId, backend: backend) else { return }
        await backend.deleteTrails(
            familyId: familyId, childUid: childUid,
            beforeDayKey: HistoryRetention.trailCutoffDayKey(todayKey: today)
        )
    }

    static func cleanGuardianSide(
        familyId: String, childUids: [String],
        backend: HistoryBackend, defaults: UserDefaults, now: Int64,
        zone: TimeZone = .current
    ) async {
        let today = DayPicker.todayKey(zone: zone, nowMillis: now)
        guard claimToday(defaults: defaults, todayKey: today) else { return }
        guard await mayDelete(familyId: familyId, backend: backend) else { return }
        await backend.deleteEvents(familyId: familyId, before: HistoryRetention.eventCutoff(now: now))
        for uid in childUids {
            await backend.deleteCommands(familyId: familyId, childUid: uid, before: HistoryRetention.commandCutoff(now: now))
        }
    }

    /// 오늘 이미 돌았으면 false. **실패해도 오늘은 다시 안 돈다** — 일부러 판정보다 먼저 쓴다.
    static func claimToday(defaults: UserDefaults, todayKey: String) -> Bool {
        if defaults.string(forKey: lastDayKey) == todayKey { return false }
        defaults.set(todayKey, forKey: lastDayKey)
        return true
    }

    /// 서버가 "영구 보관 아님"을 **확인해 줄 때만** true. 못 확인하면 로그만 남기고 false.
    private static func mayDelete(familyId: String, backend: HistoryBackend) async -> Bool {
        guard let facts = await backend.confirmedFamily(familyId: familyId) else {
            logger.info("가족 문서를 서버에서 확인하지 못해 오늘은 지우지 않는다")
            return false
        }
        guard HistoryRetention.mayDelete(createdAt: facts.createdAt, keepHistory: facts.keepHistory) else {
            logger.info("영구 보관 가족(또는 기능 이전 가족)이라 지우지 않는다")
            return false
        }
        return true
    }

    private static func nowMillis() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private static let logger = Logger(subsystem: "com.kidcare.family", category: "HistoryCleaner")
}

/// 진짜 Firestore. 쿼리를 **클로저 안에서** 만든다 — `Query` 를 시간 제한 경주(`firstToFinish`)의 `@Sendable`
/// 경계 너머로 넘기지 않으려는 것이고, 문자열 인자만 넘기면 되니 경계를 건너는 값이 전부 Sendable 이다.
struct FirestoreHistoryBackend: HistoryBackend {

    func confirmedFamily(familyId: String) async -> HistoryFamilyFacts? {
        // **캐시로 읽지 않는다**(`.server`). 오프라인이면 "필드 없음"으로 보여 영구 보관 가족이 지워질 수 있다.
        let facts: HistoryFamilyFacts?? = try? await firstToFinish(
            timeoutMillis: HistoryCleaner.timeoutMillis,
            sleep: Self.sleep,
            operation: { () async throws -> HistoryFamilyFacts? in
                let snapshot = try await Firestore.firestore().collection("families").document(familyId)
                    .getDocument(source: .server)
                guard snapshot.exists, let data = snapshot.data() else { return nil }
                return HistoryFamilyFacts(
                    createdAt: (data["createdAt"] as? NSNumber)?.int64Value,
                    keepHistory: data[HistoryRetention.keepField] as? Bool
                )
            }
        )
        return facts ?? nil
    }

    func deleteTrails(familyId: String, childUid: String, beforeDayKey: String) async {
        await run("하루 기록") {
            let query = Firestore.firestore().collection("families").document(familyId)
                .collection("children").document(childUid).collection("trails")
                // 같은 컬렉션의 `app-usage` 는 문서 ID 가 날짜보다 커서 안 걸린다(HistoryRetention.trailCutoffDayKey).
                .whereField(FieldPath.documentID(), isLessThan: beforeDayKey)
            return try await Self.deleteBatch(query)
        }
    }

    func deleteEvents(familyId: String, before at: Int64) async {
        await run("사건") {
            let query = Firestore.firestore().collection("families").document(familyId)
                .collection("events").whereField("at", isLessThan: at)
            return try await Self.deleteBatch(query)
        }
    }

    func deleteCommands(familyId: String, childUid: String, before createdAt: Int64) async {
        await run("명령") {
            let query = Firestore.firestore().collection("families").document(familyId)
                .collection("children").document(childUid).collection("commands")
                .whereField("createdAt", isLessThan: createdAt)
            return try await Self.deleteBatch(query)
        }
    }

    /// 한 번에 [HistoryCleaner.batchLimit] 개까지. 조회는 **서버에서** 한다(`.server`) — 서버가 "영구 보관 아님"을
    /// 확인해 준 뒤라 지우기가 대기열에 남아 늦게 나가도 괜찮지만, 조회가 캐시면 지울 것을 잘못 고른다.
    private static func deleteBatch(_ query: Query) async throws -> Int {
        let snapshot = try await query.limit(to: HistoryCleaner.batchLimit).getDocuments(source: .server)
        guard !snapshot.documents.isEmpty else { return 0 }
        let batch = Firestore.firestore().batch()
        for document in snapshot.documents { batch.deleteDocument(document.reference) }
        try await batch.commit()
        return snapshot.documents.count
    }

    private func run(_ label: String, _ work: @escaping @Sendable () async throws -> Int) async {
        do {
            let count = try await firstToFinish(timeoutMillis: HistoryCleaner.timeoutMillis, sleep: Self.sleep, operation: work)
            if let count, count > 0 { Self.logger.info("\(label) \(count)건 정리") }
        } catch {
            Self.logger.warning("\(label) 정리 실패: \(error.localizedDescription)")
        }
    }

    private static let sleep: @Sendable (Int64) async -> Void = { millis in
        try? await Task.sleep(nanoseconds: UInt64(max(millis, 0)) * 1_000_000)
    }

    private static let logger = Logger(subsystem: "com.kidcare.family", category: "HistoryCleaner")
}
