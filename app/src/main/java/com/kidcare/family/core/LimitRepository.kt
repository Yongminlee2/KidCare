package com.kidcare.family.core

import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.ListenerRegistration
import com.google.firebase.firestore.SetOptions
import com.google.firebase.firestore.Source
import com.kidcare.family.core.model.AppIconsDoc
import com.kidcare.family.core.model.LimitsDoc
import com.kidcare.family.core.model.UsageDoc
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.tasks.await

/**
 * 사용 시간 제한(부모가 쓰고 아이가 읽는다)과 아이 폰의 사용 기록(아이가 쓰고 부모가 읽는다).
 *
 * **보안 규칙을 바꾸지 않으려고 자리를 골랐다.** 제한은 `children/{uid}/settings/limits` —
 * settings 규칙이 이미 "보호자만 쓰기, 그 아이와 보호자 읽기"다. 사용 기록은
 * `children/{uid}/trails/app-usage` — trails 규칙이 "그 아이만 쓰기, 가족 읽기"다. 하루
 * 경로 문서들과 같은 자리라 이상해 보이지만, 새 컬렉션을 만들면 사람이 콘솔에 규칙을 다시
 * 게시해야 하고 잊으면 기능이 조용히 죽는다(docs/setup.md). 문서 이름 `app-usage` 는 날짜
 * 형식이 아니라 지도 화면이 읽지 않고, 30일 정리([HistoryCleaner])의 "ID < 날짜" 조건에도
 * 안 걸린다('a' 가 숫자보다 크다).
 *
 * 지난 날의 사용 기록은 같은 자리에 `usage-2026-12-19` 처럼 하루에 문서 하나다. 30일 정리는
 * [HistoryCleaner] 가 이 이름을 따로 찾아 한다.
 */
object LimitRepository {

    private const val USAGE_DOC = "app-usage"
    const val USAGE_DAY_PREFIX = "usage-"
    private const val ICONS_DOC = "app-icons"

    private val db: FirebaseFirestore get() = FirebaseFirestore.getInstance()

    private fun child(familyId: String, childUid: String) =
        db.collection("families").document(familyId).collection("children").document(childUid)

    private fun limitsRef(familyId: String, childUid: String) =
        child(familyId, childUid).collection("settings").document("limits")

    private fun usageRef(familyId: String, childUid: String) =
        child(familyId, childUid).collection("trails").document(USAGE_DOC)

    /**
     * 정해둔 적이 없으면 기본값(아무 제한 없음). **서버에 못 닿아 모를 때는 던진다** — 그때
     * 기본값을 돌려주면 아이 폰이 저장해 둔 제한을 "없음"으로 덮어써 오프라인에서 제한이
     * 풀린다([TrailRepository.fetch] 와 같은 판단).
     */
    suspend fun fetchLimits(
        familyId: String,
        childUid: String,
        source: Source = Source.DEFAULT,
    ): LimitsDoc {
        val snapshot = limitsRef(familyId, childUid).get(source).await()
        if (!snapshot.exists() && snapshot.metadata.isFromCache) {
            throw IOException("오프라인이라 사용 시간 설정을 못 읽었다")
        }
        return snapshot.toObject(LimitsDoc::class.java) ?: LimitsDoc()
    }

    /**
     * 설정이 바뀔 때마다 [onChange]. 서버에 못 닿아 "문서가 없는지 모르는" 상태는 건너뛴다 —
     * 이유는 [fetchLimits] 와 같다.
     */
    fun observeLimits(
        familyId: String,
        childUid: String,
        onChange: (LimitsDoc) -> Unit,
        onError: (Exception) -> Unit,
    ): ListenerRegistration =
        limitsRef(familyId, childUid).addSnapshotListener { snapshot, error ->
            if (error != null) {
                onError(error)
            } else if (snapshot != null && (snapshot.exists() || !snapshot.metadata.isFromCache)) {
                onChange(snapshot.toObject(LimitsDoc::class.java) ?: LimitsDoc())
            }
        }

    /** 정해 둔 시간·앱만 저장한다. 잠금과 풀어주기는 화면을 연 뒤에 바뀌었을 수 있어 안 건드린다. */
    suspend fun saveLimits(familyId: String, childUid: String, doc: LimitsDoc) {
        val fields = listOf(
            "totalMinutes", "apps", "nightEnabled", "nightStartMinute", "nightEndMinute",
            "alwaysOn", "lockable", "favorites",
        )
        limitsRef(familyId, childUid).set(doc, SetOptions.mergeFields(fields)).await()
    }

    /** 전체 잠금·풀기. 남아 있던 "30분 풀어주기"는 함께 끝낸다. */
    suspend fun setLocked(familyId: String, childUid: String, locked: Boolean) {
        limitsRef(familyId, childUid)
            .set(mapOf("locked" to locked, "unlockUntil" to 0L), SetOptions.merge())
            .await()
    }

    /** "30분 풀어주기" — 다른 설정은 건드리지 않게 그 필드만 병합한다. */
    suspend fun setUnlockUntil(familyId: String, childUid: String, until: Long) {
        limitsRef(familyId, childUid).set(mapOf("unlockUntil" to until), SetOptions.merge()).await()
    }

    suspend fun fetchUsage(
        familyId: String,
        childUid: String,
        source: Source = Source.DEFAULT,
    ): UsageDoc? =
        usageRef(familyId, childUid).get(source).await().toObject(UsageDoc::class.java)

    private fun usageDayRef(familyId: String, childUid: String, dayKey: String) =
        child(familyId, childUid).collection("trails").document(USAGE_DAY_PREFIX + dayKey)

    /** 지난 날의 사용 기록. 그 날 올라온 것이 없으면 null. */
    suspend fun fetchUsageDay(familyId: String, childUid: String, dayKey: String): UsageDoc? =
        usageDayRef(familyId, childUid, dayKey).get().await().toObject(UsageDoc::class.java)

    suspend fun saveUsageDay(familyId: String, childUid: String, doc: UsageDoc) {
        usageDayRef(familyId, childUid, doc.dayKey).set(doc).await()
    }

    private fun iconsRef(familyId: String, childUid: String) =
        child(familyId, childUid).collection("trails").document(ICONS_DOC)

    suspend fun saveIcons(familyId: String, childUid: String, doc: AppIconsDoc) {
        iconsRef(familyId, childUid).set(doc).await()
    }

    /** 폰에 받아 둔 것이 [version] 이면 서버를 다시 읽지 않는다(수백 KB 다). */
    suspend fun fetchIcons(familyId: String, childUid: String, version: String): AppIconsDoc? {
        val cached = try {
            iconsRef(familyId, childUid).get(Source.CACHE).await().toObject(AppIconsDoc::class.java)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            null
        }
        if (cached?.version == version) return cached
        return iconsRef(familyId, childUid).get().await().toObject(AppIconsDoc::class.java)
    }

    suspend fun saveUsage(familyId: String, childUid: String, doc: UsageDoc) {
        usageRef(familyId, childUid).set(doc).await()
    }
}
