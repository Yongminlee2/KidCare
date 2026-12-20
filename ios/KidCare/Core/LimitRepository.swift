import FirebaseFirestore
import Foundation

/// 사용 시간 제한(부모가 쓰고 아이가 읽는다)과 아이 폰의 사용 기록(아이가 쓰고 부모가 읽는다).
/// 정본은 안드로이드 `core/LimitRepository.kt`(2026-11-28).
///
/// **보안 규칙을 바꾸지 않으려고 자리를 골랐다.** 제한은 `children/{uid}/settings/limits` — settings 규칙이
/// 이미 "보호자만 쓰기"다. 사용 기록은 `children/{uid}/trails/app-usage` — trails 규칙이 "그 아이만 쓰기, 가족
/// 읽기"다. 하루 경로 문서들과 같은 자리라 이상해 보이지만 새 컬렉션을 만들면 사람이 콘솔에 규칙을 다시
/// 게시해야 한다. 문서 이름 `app-usage` 는 날짜 형식이 아니라 지도 화면이 읽지 않고, 30일 정리
/// (`HistoryCleaner`)의 "ID < 날짜" 조건에도 안 걸린다.
enum LimitRepository {

    /// 정해 둔 시간·앱·허용 앱·즐겨찾기 — [저장]이 쓰는 필드. 잠금(`locked`)과 풀어주기(`unlockUntil`)는 화면을 연 뒤에
    /// 바뀌었을 수 있어 여기 없다.
    static let savedFields = [
        "totalMinutes", "apps", "nightEnabled", "nightStartMinute", "nightEndMinute",
        "alwaysOn", "lockable", "favorites",
    ]

    private static var db: Firestore { Firestore.firestore() }

    private static func child(familyId: String, childUid: String) -> DocumentReference {
        db.collection("families").document(familyId).collection("children").document(childUid)
    }

    private static func limitsRef(familyId: String, childUid: String) -> DocumentReference {
        child(familyId: familyId, childUid: childUid).collection("settings").document("limits")
    }

    private static func usageRef(familyId: String, childUid: String) -> DocumentReference {
        child(familyId: familyId, childUid: childUid).collection("trails").document("app-usage")
    }

    /// 정해둔 적이 없으면 기본값(아무 제한 없음). **서버에 못 닿아 모를 때는 던진다** — 그때 기본값을 돌려주면
    /// 화면이 "제한 없음"을 보여주고, 부모가 그대로 저장하면 아이 폰의 제한이 풀린다.
    static func fetchLimits(familyId: String, childUid: String) async throws -> LimitsDoc {
        try limits(from: try await limitsRef(familyId: familyId, childUid: childUid).getDocument())
    }

    /// 폰에 남아 있는 값. 서버 값을 기다리는 동안 화면을 먼저 채운다. 남은 것이 없으면 던진다.
    static func cachedLimits(familyId: String, childUid: String) async throws -> LimitsDoc {
        try limits(from: try await limitsRef(familyId: familyId, childUid: childUid).getDocument(source: .cache))
    }

    private static func limits(from snapshot: DocumentSnapshot) throws -> LimitsDoc {
        if !snapshot.exists, snapshot.metadata.isFromCache { throw LimitRepositoryError.offline }
        guard let data = snapshot.data() else { return LimitsDoc() }
        return LimitsDoc(data)
    }

    /// 설정이 바뀔 때마다 [onChange]. 서버에 못 닿아 "문서가 없는지 모르는" 상태는 건너뛴다 — 이유는
    /// [fetchLimits] 와 같다.
    static func observeLimits(
        familyId: String,
        childUid: String,
        onChange: @escaping (LimitsDoc) -> Void,
        onError: @escaping (Error) -> Void
    ) -> ListenerRegistration {
        limitsRef(familyId: familyId, childUid: childUid).addSnapshotListener { snapshot, error in
            if let error {
                onError(error)
                return
            }
            guard let snapshot, let doc = try? limits(from: snapshot) else { return }
            onChange(doc)
        }
    }

    /// 정해 둔 시간·앱만 저장한다. 오프라인이면 서버 확인이 올 때까지 안 돌아온다 — 부르는 쪽이
    /// `firstToFinish` 로 15초를 건다.
    static func saveLimits(familyId: String, childUid: String, doc: LimitsDoc) async throws {
        try await limitsRef(familyId: familyId, childUid: childUid)
            .setData(doc.firestoreData, mergeFields: savedFields)
    }

    /// 전체 잠금·풀기. 남아 있던 "30분 풀어주기"는 함께 끝낸다.
    static func setLocked(familyId: String, childUid: String, locked: Bool) async throws {
        try await limitsRef(familyId: familyId, childUid: childUid)
            .setData(["locked": locked, "unlockUntil": 0], merge: true)
    }

    /// "30분 풀어주기" — 다른 설정은 건드리지 않게 그 필드만 병합한다.
    static func setUnlockUntil(familyId: String, childUid: String, until: Int64) async throws {
        try await limitsRef(familyId: familyId, childUid: childUid).setData(["unlockUntil": until], merge: true)
    }

    /// 앱 아이콘. 폰에 받아 둔 것이 [version] 이면 서버를 다시 읽지 않는다(수백 KB 다).
    static func fetchIcons(familyId: String, childUid: String, version: String) async throws -> AppIconsDoc? {
        let ref = child(familyId: familyId, childUid: childUid).collection("trails").document("app-icons")
        if let data = (try? await ref.getDocument(source: .cache))?.data() {
            let cached = AppIconsDoc(data)
            if cached.version == version { return cached }
        }
        guard let data = try await ref.getDocument().data() else { return nil }
        return AppIconsDoc(data)
    }

    static func fetchUsage(familyId: String, childUid: String) async throws -> UsageDoc? {
        let snapshot = try await usageRef(familyId: familyId, childUid: childUid).getDocument()
        guard let data = snapshot.data() else { return nil }
        return UsageDoc(data)
    }

    /// 지난 날의 사용 기록(`trails/usage-2026-12-19`, 하루에 문서 하나). 그 날 올라온 것이 없으면 `nil`.
    static func fetchUsageDay(familyId: String, childUid: String, dayKey: String) async throws -> UsageDoc? {
        let ref = child(familyId: familyId, childUid: childUid).collection("trails").document("usage-\(dayKey)")
        guard let data = try await ref.getDocument().data() else { return nil }
        return UsageDoc(data)
    }

    static func cachedUsage(familyId: String, childUid: String) async throws -> UsageDoc? {
        let snapshot = try await usageRef(familyId: familyId, childUid: childUid).getDocument(source: .cache)
        guard let data = snapshot.data() else { return nil }
        return UsageDoc(data)
    }
}

enum LimitRepositoryError: Error {
    /// 서버에 못 닿아 설정이 있는지조차 모른다.
    case offline
}
