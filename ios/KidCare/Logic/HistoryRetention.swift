import Foundation

/// 오래된 기록을 지워도 되는지의 **순수 판정**. 정본은 안드로이드 `core/HistoryCleaner.kt`.
///
/// 무료 요금제 저장 한도가 1GB 인데 아이 하나가 하루 50~200KB 의 하루 기록을 남긴다. 지우는 쪽이 없으면
/// 100가족이면 몇 달 안에 차고, 그 순간 모든 가족의 앱이 멈춘다. 위치는 민감한 정보이기도 해서 필요 이상
/// 오래 두지 않는다(처리방침에 30일).
///
/// 이 파일은 **무엇을 얼마나 둘지**만 안다. 서버를 부르고, 하루 한 번만 돌고, 못 믿으면 멈추는 일은
/// `Core/HistoryCleaner` 의 몫이다 — 그쪽은 Firestore 를 알아야 하지만 이쪽은 숫자만 있으면 된다.
enum HistoryRetention {

    /// 하루 기록·사건을 두는 날수(`HistoryCleaner.KEEP_DAYS`).
    static let keepDays = 30

    /// 명령은 6개월 둔다(`KEEP_RECORD_DAYS`). 명령 하나가 곧 "어느 보호자가 언제 아이 위치를 받아 갔는가"의
    /// 기록이고, 위치정보법 제16조 제2항의 확인자료는 업계가 6개월 이상 보관한다. 좌표는 들어 있지 않아 작다.
    static let keepRecordDays = 183

    /// 가족 문서에서 사람이 콘솔에서 직접 켜는 영구 보관 표시. 앱은 이 필드를 **쓸 수 없다** — 가족 문서 update
    /// 규칙이 바꿀 수 있는 필드를 `hasOnly` 로 잠가 두었다. 그래서 사용자가 스스로 영구 보관을 켜서 저장
    /// 한도를 먹을 길이 없다.
    static let keepField = "keepHistory"

    /// 2026-10-09 00:00(서울) = 2026-10-08T15:00:00Z. **이보다 먼저 만든 가족은 영구 보관**한다
    /// (`KEEP_FAMILIES_CREATED_BEFORE`). 콘솔에서 표시를 달기 전에 이 버전이 아이 폰에 깔려도 그 순간 개발자
    /// 가족의 몇 달치 기록이 지워지지 않게 하는 안전판이다.
    static let keepFamiliesCreatedBefore: Int64 = 1_791_471_600_000

    static let dayMillis: Int64 = 24 * 60 * 60 * 1000

    /// 서버가 확인해 준 가족 문서 값으로 **지워도 되는지**. 안드로이드 `shouldDelete` 의 뒷절반이다
    /// (서버에 닿았는지는 부르는 쪽이 이미 가렸다).
    ///
    /// - `createdAt` 이 없거나 0 이면 언제 만든 가족인지 모르므로 지우지 않는다(0 < 기준).
    /// - `keepHistory == true` 면 지우지 않는다. 없거나 false 면 통과.
    ///
    /// 틀리는 두 방향의 대가가 비대칭이다(하루 늦게 지움 vs 영영 잃음) — 의심스러우면 지우지 않는다.
    static func mayDelete(createdAt: Int64?, keepHistory: Bool?) -> Bool {
        if (createdAt ?? 0) < keepFamiliesCreatedBefore { return false }
        if keepHistory == true { return false }
        return true
    }

    /// 이 날짜 **미만**의 하루 기록을 지운다. 같은 컬렉션의 `app-usage`(안드로이드가 사용 기록을 두는 문서)는
    /// 문서 ID 가 날짜보다 커서('a' > 숫자) 이 조건에 안 걸린다.
    static func trailCutoffDayKey(todayKey: String) -> String {
        DayPicker.shift(dayKey: todayKey, days: -keepDays)
    }

    /// 이 시각 **미만**의 사건을 지운다.
    static func eventCutoff(now: Int64) -> Int64 {
        now - Int64(keepDays) * dayMillis
    }

    /// 이 시각 **미만**의 명령을 지운다.
    static func commandCutoff(now: Int64) -> Int64 {
        now - Int64(keepRecordDays) * dayMillis
    }
}
