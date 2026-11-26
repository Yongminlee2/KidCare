package com.kidcare.family.core

import android.util.Log
import com.google.firebase.firestore.FieldValue
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.FirebaseFirestoreException
import com.google.firebase.firestore.ListenerRegistration
import com.google.firebase.firestore.Source
import com.kidcare.family.core.model.ChildStatusDoc
import com.kidcare.family.core.model.FamilyDoc
import com.kidcare.family.core.model.InviteCodeDoc
import com.kidcare.family.core.model.MemberDoc
import com.kidcare.family.logic.InviteCode
import com.kidcare.family.logic.ChildSelector
import com.kidcare.family.logic.SelectableChild
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withTimeout

/**
 * 가족 문서 하나가 이 앱의 모든 데이터의 뿌리다.
 *
 *   families/{familyId}
 *     ├ inviteCode, inviteExpiresAt, ownerUid
 *     └ members/{uid}  role = guardian | child
 *   inviteCodes/{code}   문서 ID 가 코드 자체 — families 를 코드로 찾는 용도
 *
 * 초대 코드는 10분 뒤 만료된다. 아이가 연결되는 즉시 무효화한다.
 *
 * inviteCodes 는 별도 컬렉션이다. families 를 inviteCode 필드로 whereEqualTo
 * query 하게 열어두면, Firestore 규칙은 get 과 list 를 구분하지 못해 결국 회원이
 * 아닌 사람도 families 컬렉션 전체를 list 해서 모든 초대 코드를 긁어갈 수 있었다
 * (Task 6 보안 리뷰 Critical 1). inviteCodes 는 문서 ID 로 정확히 아는 코드만
 * get 하고 list 는 규칙에서 아예 막으므로, "코드를 아는 것"이 곧 접근 권한이 된다.
 */
object FamilyRepository {

    private val db: FirebaseFirestore get() = FirebaseFirestore.getInstance()

    private const val INVITE_TTL_MILLIS = 10 * 60 * 1000L
    private const val TAG = "FamilyRepository"
    const val CURRENT_SCHEMA_VERSION = 2

    /**
     * 서버 시각 보정을 포기하기까지. 값은 예약 화면의 쓰기 제한시간
     * ([com.kidcare.family.guardian.ScheduleFragment] 의 `WRITE_TIMEOUT_MILLIS`)과 같다 —
     * 둘 다 "오프라인이면 서버 확인이 영영 안 온다"는 같은 사실을 막는 장치라 서로 다른
     * 숫자를 쓸 이유가 없다. 근거 없는 숫자라는 점도 그대로다(docs/known-issues.md).
     */
    private const val MEASURE_TIMEOUT_MILLIS = 15_000L

    /**
     * 기기 시계와 서버 시계의 차이(밀리초). 서버가 앞서면 양수다.
     *
     * inviteExpiresAt 은 기기 시계로 쓰는데 보안 규칙은 request.time(서버 시각)으로
     * 검사한다. 부모 폰 시계가 15분 느리면 만들자마자 죽은 코드가 되고, 재발급해도
     * 같은 시계를 쓰므로 영원히 죽은 코드만 나온다 — 화면에는 "만료됨"만 뜨고
     * 원인은 아무 데도 안 남는다. 앱 실행(프로세스)당 한 번만 재고 캐시한다.
     */
    @Volatile private var serverOffsetMillis: Long? = null

    /**
     * 서버 기준 "지금"(UTC 밀리초) = 기기 시계 + [serverOffsetMillis].
     *
     * 페어링 말고 화면에서도 필요해서 공개해 뒀다: 보호자의 관리 화면이 "마지막 신호
     * 12분 전"을 만들 때 [System.currentTimeMillis] 로 빼면, 부모 폰 시계가 뒤처져
     * 있는 만큼 그대로 어긋나 "마지막 신호 -3분 전" 같은 문구가 나온다
     * ([com.kidcare.family.guardian.ControlFragment] 참고).
     *
     * 첫 호출은 서버를 한 번 다녀오므로(measureServerOffset) 코루틴 안에서 부른다.
     * 그 뒤로는 프로세스가 살아 있는 동안 캐시된 오프셋만 더해 곧바로 돌려준다.
     */
    suspend fun serverNow(familyId: String?, uid: String?): Long {
        serverOffsetMillis?.let { return System.currentTimeMillis() + it }
        val offset = try {
            withTimeout(MEASURE_TIMEOUT_MILLIS) { measureServerOffset(familyId, uid) }
        } catch (e: TimeoutCancellationException) {
            // 오프라인이면 아래 measureServerOffset 의 update() 가 **영영 안 끝난다** —
            // Firestore 쓰기 Task 는 로컬 큐에 들어간 순간이 아니라 서버가 확인해 준
            // 순간에 완료되고 제한시간이 없다([com.kidcare.family.KidCareApp] 주석).
            // 이 함수는 화면이 기다리는 자리라(지도 상단 카드의 "N분 전") 여기서 멈추면
            // 그 화면이 통째로 얼어붙는다: 상태 카드도, 그 뒤에 그려야 할 타임라인도
            // 영영 안 그려진다.
            //
            // **여기서 잰 값은 캐시하지 않는다.** 0(기기 시계 그대로)을 굳혀 버리면
            // 그 뒤의 초대 코드 만료가 전부 기기 시계로 계산돼 known-issues 2번
            // ("만들자마자 죽은 코드")이 그대로 되살아난다. 다음 호출이 다시 잰다 —
            // 통신이 돌아온 뒤 한 번만 성공하면 그때부터 정확해진다.
            Log.w(TAG, "서버 시각 보정이 ${MEASURE_TIMEOUT_MILLIS / 1000}초 안에 안 끝났다 — 이번만 기기 시계를 쓴다", e)
            return System.currentTimeMillis()
        } catch (e: CancellationException) {
            // 부른 쪽(화면·서비스)이 취소된 정상 종료다. 위 시간 초과와 달리 여기서
            // 값을 돌려주면 안 된다 — 반드시 취소를 완성시킨다.
            throw e
        } catch (e: Exception) {
            // 실패도 **캐시하지 않는다.** 예전에는 "다시 물어봐도 답이 같다"며 0 을
            // 굳혔는데, 대표적인 실패인 "아직 멤버가 아니다"는 곧 풀린다 — 보호자
            // 초대로 합류하는 순간 이 함수가 한 번 실패하고, 그 0 이 프로세스 내내 남아
            // 그 뒤 이 폰이 만드는 초대 코드가 전부 기기 시계로 계산됐다(시계가 느린 폰이면
            // known-issues 2번 "만들자마자 죽은 코드"). 아이폰도 실패를 캐시하지 않는다.
            Log.w(TAG, "서버 시각 보정 실패 — 이번만 기기 시계를 쓴다", e)
            return System.currentTimeMillis()
        } ?: return System.currentTimeMillis()
        serverOffsetMillis = offset
        return System.currentTimeMillis() + offset
    }

    /**
     * members/{uid} 문서는 본인이 updatedAt 필드만 바꾸는 update 를 규칙이 허용한다
     * (아래 members/{uid} update 규칙 참고: role 불변 + displayName·fcmToken·appVersion·
     * updatedAt 만 허용). FieldValue.serverTimestamp() 로 그 필드를 쓰고 즉시 서버에서
     * 다시 읽으면(Source.SERVER — 캐시로 읽으면 아직 추정치일 수 있다) 서버가 실제로
     * 기록한 시각을 알 수 있다.
     *
     * [uid] 가 아직 이 가족의 멤버가 아니면(예: 아이가 페어링을 끝내기 전) update 자체가
     * "자기 문서" 조건에 걸려 실패한다 — 그 문서가 없기 때문이다. 규칙을 고치지 않고는
     * 이 경우를 측정할 방법이 없으므로, 위 serverNow() 가 이 실패를 잡아 그 호출만 기기
     * 시계로 물러난다. null 은 "잴 재료가 없다"는 뜻이고 역시 캐시하지 않는다.
     */
    private suspend fun measureServerOffset(familyId: String?, uid: String?): Long? {
        if (familyId == null || uid == null) return null
        val ref = db.collection("families").document(familyId).collection("members").document(uid)
        val before = System.currentTimeMillis()
        ref.update("updatedAt", FieldValue.serverTimestamp()).await()
        val after = System.currentTimeMillis()
        // MemberDoc.updatedAt 은 Long 으로 선언돼 있지만 방금 쓴 값은 Firestore
        // Timestamp 다 — toObject(MemberDoc::class.java) 로 읽으면 타입이 안 맞아
        // 깨진다. 여기서는 raw snapshot 에서 getTimestamp 로만 읽는다.
        val serverMillis = ref.get(Source.SERVER).await()
            .getTimestamp("updatedAt")?.toDate()?.time ?: return null
        // 왕복 시간의 절반을 오차로 보고 중간값을 쓴다 — 네트워크 지연이 클수록
        // before 만 쓰면 오프셋을 과대평가한다.
        return serverMillis - (before + after) / 2
    }

    /** 가족 문서를 만들고 보호자를 첫 멤버로 넣는다. familyId 를 돌려준다. */
    suspend fun createFamily(guardianUid: String): String {
        val bootTime = System.currentTimeMillis()
        val familyRef = db.collection("families").document()

        // 순서가 중요하다: members/{uid} 를 만들 때 규칙이 families/{id}.ownerUid 를
        // 대조하므로 family 문서가 먼저 있어야 한다. 초대 코드·만료 시각은 아직
        // 정하지 않는다 — serverNow() 로 보정하려면 "자기 멤버 문서"가 있어야 하는데
        // (measureServerOffset 참고) 이 시점엔 그 문서가 없어 잴 수가 없다.
        //
        // 이름은 **비워서** 저장한다. 예전에는 "우리 가족"·"보호자"를 한국어 그대로 넣어,
        // 영어 폰이 만든 가족도 서버에는 한국어로 남았다. 저장된 값은 번역되지 않으므로
        // 기본 이름은 읽는 화면이 그 폰의 언어로 입힌다(아이 이름의 child_default_name 과 같다).
        familyRef.set(
            FamilyDoc(
                name = "",
                createdAt = bootTime,
                inviteCode = "",
                inviteExpiresAt = 0L,
                ownerUid = guardianUid,
                schemaVersion = CURRENT_SCHEMA_VERSION,
            )
        ).await()
        familyRef.collection("members").document(guardianUid).set(
            MemberDoc(
                role = "guardian",
                displayName = "",
                updatedAt = bootTime,
                joinedAt = bootTime,
            )
        ).await()
        return familyRef.id
    }

    /**
     * 코드가 만료됐으면 새로 발급하고, 아니면 현재 코드를 준다.
     *
     * [forceNew] 를 true 로 주면 만료 전이어도 무조건 새로 발급한다("새 번호 받기"
     * 버튼용). 기본값 false 는 옛 동작 그대로라 기존 호출부에 영향이 없다.
     */
    suspend fun createInvite(
        familyId: String,
        role: String,
        previousCode: String? = null,
    ): InviteCodeInfo {
        require(role == "guardian" || role == "child") { "지원하지 않는 초대 역할: $role" }
        val creatorUid = AuthGateway.currentUid() ?: AuthGateway.signIn()
        val now = serverNow(familyId, creatorUid)
        val expiresAt = now + INVITE_TTL_MILLIS

        // 6자리 충돌은 드물지만 다른 가족의 살아있는 코드를 덮어쓰면 안 된다. 정확한
        // 문서 ID 한 건만 확인하므로 목록 조회 권한도, 복합 색인도 필요 없다.
        var code = ""
        for (attempt in 0 until 8) {
            val candidate = InviteCode.generate()
            if (!db.collection("inviteCodes").document(candidate).get().await().exists()) {
                code = candidate
                break
            }
        }
        check(code.isNotEmpty()) { "겹치지 않는 초대 코드를 만들지 못했다" }

        db.collection("inviteCodes").document(code).set(
            InviteCodeDoc(
                familyId = familyId,
                expiresAt = expiresAt,
                role = role,
                createdByUid = creatorUid,
            )
        ).await()
        if (!previousCode.isNullOrBlank() && previousCode != code) {
            runCatching { db.collection("inviteCodes").document(previousCode).delete().await() }
                .onFailure { Log.w(TAG, "이전 초대 코드 정리 실패: $previousCode", it) }
        }
        return InviteCodeInfo(code, expiresAt, role)
    }

    /** 1:1 호출부 호환용. 새 코드는 역할을 명시하는 [createInvite]를 쓴다. */
    suspend fun inviteCodeOf(familyId: String, forceNew: Boolean = false): InviteCodeInfo =
        createInvite(familyId, "child")

    /**
     * 자녀가 members 에 들어오는 순간을 감시한다. 붙인 리스너는 화면이 사라질 때 remove 해야 한다.
     *
     * [onError] 없이 에러를 그냥 삼키면(예전 코드) PERMISSION_DENIED 나 리스너가 끊기는
     * 사고가 나도 화면은 계속 스피너만 돌리고 아무 데도 로그가 안 남는다 — 이 앱에서
     * 가장 흔한 실패 유형인데 원인을 알 방법이 없었다. 그래서 로그(logcat)와 화면 표시를
     * 호출부가 고를 수 있게 콜백으로 넘긴다.
     */
    fun observeChildJoined(
        familyId: String,
        preferredChildUid: String? = null,
        onJoined: (childUid: String) -> Unit,
        onError: (Exception) -> Unit,
    ): ListenerRegistration =
        db.collection("families").document(familyId).collection("members")
            .whereEqualTo("role", "child")
            .addSnapshotListener { snapshot, error ->
                if (error != null) {
                    Log.w(TAG, "observeChildJoined 리스너 실패: familyId=$familyId", error)
                    onError(error)
                    return@addSnapshotListener
                }
                val children = snapshot?.documents?.map { doc ->
                    SelectableChild(
                        uid = doc.id,
                        displayName = doc.getString("displayName").orEmpty(),
                        joinedAt = doc.getLong("joinedAt") ?: 0L,
                    )
                }.orEmpty()
                val childUid = ChildSelector.select(children, preferredChildUid)?.uid
                    ?: return@addSnapshotListener
                onJoined(childUid)
            }

    /** 보호자·자녀 전체 멤버를 감시한다. N:N 선택기와 새 멤버 초대 완료 판정이 쓴다. */
    fun observeMembers(
        familyId: String,
        onChange: (List<FamilyMember>) -> Unit,
        onError: (Exception) -> Unit,
    ): ListenerRegistration =
        db.collection("families").document(familyId).collection("members")
            .addSnapshotListener { snapshot, error ->
                if (error != null) {
                    Log.w(TAG, "observeMembers 실패: familyId=$familyId", error)
                    onError(error)
                    return@addSnapshotListener
                }
                val members = snapshot?.documents?.map { doc ->
                    FamilyMember(
                        uid = doc.id,
                        role = doc.getString("role").orEmpty(),
                        displayName = doc.getString("displayName").orEmpty(),
                        joinedAt = doc.getLong("joinedAt") ?: 0L,
                    )
                }.orEmpty()
                onChange(members)
            }

    suspend fun fetchMembers(familyId: String): List<FamilyMember> =
        db.collection("families").document(familyId).collection("members")
            .get().await().documents.map { doc ->
                FamilyMember(
                    uid = doc.id,
                    role = doc.getString("role").orEmpty(),
                    displayName = doc.getString("displayName").orEmpty(),
                    joinedAt = doc.getLong("joinedAt") ?: 0L,
                )
            }

    /**
     * 코드로 가족을 찾아 자녀로 들어간다.
     *
     * 코드 → familyId 조회는 inviteCodes/{code} 문서를 ID로 한 번에 읽는다(위 오브젝트
     * 문서 참고 — families 를 query 로 찾지 않는 이유). 이 시점의 아이는 아직 멤버가
     * 아니므로 families/{id} 문서 자체는 읽을 수 없다(규칙상 get 이 memberOf 로 막혀
     * 있다). 그래서 진짜 검증(코드가 그 가족의 현재 코드와 일치하는지, 만료 전인지)은
     * members/{uid} 를 create 하는 순간 Firestore 규칙이 서버에서
     * families/{id}.inviteCode / inviteExpiresAt 를 직접 대조해 수행한다 — 규칙 안의
     * get() 은 호출자의 read 권한과 무관하게 항상 평가되므로 가능하다. 클라이언트는
     * 그 결과를 성공 아니면 PERMISSION_DENIED 로만 받는다.
     *
     * 두 번째 아이가 거의 동시에 같은 코드로 joinFamily 를 부르는 경합은 더 이상
     * ALREADY_FULL 로 사전 차단하지 않는다(그러려면 아직 멤버가 아닌 아이가 members
     * 를 read 해야 하는데, 그건 이 보안 수정으로 막혔다). 대신 첫 아이가 join 에
     * 성공하는 즉시 families.inviteExpiresAt 을 0 으로 만들어 코드를 죽이므로,
     * 뒤늦게 도착한 두 번째 아이는 members create 규칙의 만료 검사에서 그대로
     * PERMISSION_DENIED 를 받는다. 다만 같은 오류가 운영 규칙을 게시하지 않았을
     * 때도 나므로, 아래에서 코드를 서버로 다시 읽어 실제 만료와 서버 설정 오류를
     * 구분한다.
     *
     * 무효화(두 번째 쓰기)가 절반만 성공해도 위험하지 않다: family.inviteExpiresAt
     * 을 0 으로 만드는 쓰기가 실제 보안 경계이고 그것부터 먼저 하므로, 그 쓰기가
     * 끝난 순간 이미 이 코드로는 아무도 새로 join 할 수 없다. 뒤이은 inviteCodes
     * 문서 삭제는 조회 편의를 위한 뒷정리일 뿐이라 실패해도 고아 문서 하나가
     * 남는 것 외에는 아무 영향이 없다.
     */
    suspend fun joinFamily(
        code: String,
        uid: String,
        expectedRole: String,
        displayName: String,
    ): JoinResult {
        val normalized = InviteCode.normalize(code)

        val codeRef = db.collection("inviteCodes").document(normalized)
        val codeDoc = codeRef.get().await()
        if (!codeDoc.exists()) {
            // 존재하지 않는 게 아니라 서버에 물어볼 수가 없었던 경우일 수 있다:
            // 오프라인이면 이 get() 은 캐시로 대답하는데, 이 코드는 캐시에 있을 리
            // 없으므로(아이가 이 코드를 처음 조회하는 것) exists()==false 가 그대로
            // 나온다 — 그러면 "코드가 틀렸다"가 아니라 "인터넷이 안 된다"고 안내해야
            // 한다. 안 그러면 아이는 멀쩡한 코드를 계속 다시 입력하게 된다.
            if (codeDoc.metadata.isFromCache) throw PairingException(PairingException.Reason.OFFLINE)
            throw PairingException(PairingException.Reason.NOT_FOUND)
        }

        val familyId = codeDoc.getString("familyId")
            ?: throw PairingException(PairingException.Reason.NOT_FOUND)
        val expiresAt = codeDoc.getLong("expiresAt") ?: 0L
        val inviteRole = codeDoc.getString("role") ?: "child"
        if (inviteRole != expectedRole) {
            throw PairingException(PairingException.Reason.WRONG_ROLE)
        }
        // 이 아이는 아직 이 가족의 멤버가 아니라 measureServerOffset 이 쓸 자기 멤버
        // 문서가 없다 — serverNow() 는 그 실패를 잡아 오프셋 0(기기 시계 그대로)으로
        // 물러난다. expiresAt 자체는(위 Step 이 고쳐진 뒤로는) 이미 서버 시각 기준으로
        // 정확히 쓰인 값이므로, 이 비교가 다소 부정확해도 진짜 보안 경계는 members
        // create 규칙의 request.time 대조다 — 여기는 헛걸음(오프라인 왕복)을 줄이는
        // 사전 안내일 뿐이다.
        val now = serverNow(familyId, uid)
        if (expiresAt <= now) throw PairingException(PairingException.Reason.EXPIRED)

        val familyRef = db.collection("families").document(familyId)

        try {
            familyRef.collection("members").document(uid).set(
                MemberDoc(
                    role = inviteRole,
                    // 비었으면 빈 채로 둔다 — 읽는 화면이 child_default_name 으로 채운다
                    // (createFamily 의 이름 주석과 같은 이유).
                    displayName = displayName.trim().take(20),
                    updatedAt = now,
                    joinCode = normalized,
                    joinedAt = now,
                )
            ).await()
        } catch (e: FirebaseFirestoreException) {
            if (e.code == FirebaseFirestoreException.Code.PERMISSION_DENIED) {
                // PERMISSION_DENIED 하나만으로는 "다른 아이가 코드를 먼저 썼다"와
                // "운영 Firestore 규칙이 아직 구버전이다"를 구분할 수 없다. 코드를
                // 서버에서 다시 읽었는데 같은 가족·역할로 여전히 살아 있다면 만료가
                // 아니라 서버 설정 오류다. 원래 예외를 다시 던져 errorMessage()가
                // 정확한 안내를 보여주게 한다.
                val latestCode = runCatching { codeRef.get(Source.SERVER).await() }.getOrNull()
                val stillValid = latestCode?.exists() == true
                    && latestCode.getString("familyId") == familyId
                    && (latestCode.getString("role") ?: "child") == expectedRole
                    && (latestCode.getLong("expiresAt") ?: 0L) > now
                if (stillValid) {
                    Log.w(TAG, "유효한 초대 코드의 멤버 등록이 거부됨 — 운영 규칙 게시 상태 확인 필요", e)
                    throw e
                }
                throw PairingException(PairingException.Reason.EXPIRED)
            }
            throw e
        }

        // role 필드가 없던 옛 1:1 코드는 family 문서의 만료값도 보안 경계였다.
        // 새 코드는 inviteCodes 문서 하나가 경계라 가족 문서를 건드리지 않는다.
        if (codeDoc.getString("role") == null) {
            familyRef.update("inviteExpiresAt", 0L).await()
        }
        codeRef.delete().await()

        return JoinResult(familyId, inviteRole)
    }

    /** 옛 1:1 호출부 호환용. 자녀 초대로 간주한다. */
    suspend fun joinFamily(code: String, childUid: String): String =
        joinFamily(code, childUid, "child", "").familyId

    /**
     * 이 기기가 **아직 이 가족의 멤버인가.** 서버가 확답을 안 준 동안은 null 이다.
     *
     * 자녀 홈 화면이 "위치를 공유하고 있어요"를 말해도 되는지 묻는 자리다. 부모가
     * 가족을 정리했거나 멤버 문서가 사라지면 자녀 폰의 쓰기는 전부 조용히 거부되는데,
     * 화면은 그 사실을 알 길이 없어 며칠이고 공유 중이라고 말했다(6단계 Task 3).
     *
     * **삼중 상태(true/false/null)여야 하는 이유가 둘이다.**
     *
     * 1. **오프라인.** 이 `get()` 은 캐시로 대답하고, 캐시에 없는 문서는 예외 없이
     *    "없는 문서"로 온다(docs/known-issues.md 19번). 그대로 믿으면 비행기 모드에서
     *    "연결이 풀렸어요"를 띄운다 — 그건 이 앱이 제일 두려워하는 거짓말이다.
     *    캐시본이면서 문서가 없으면 **모른다**(null)로 답한다.
     * 2. **문서가 지워지면 "없는 문서"가 아니라 읽기 자체가 막힌다.** 이 문서의 read
     *    규칙은 `memberOf(familyId)` 하나뿐이고, 그 함수가 검사하는 것이 바로
     *    `members/{내 uid}` 의 존재다(firestore.rules). 즉 **이 읽기의
     *    PERMISSION_DENIED 는 "내가 이 가족에 없다"와 같은 말**이라 false 로 옮긴다.
     *
     * 대가 하나: 규칙을 아직 안 게시했거나 잘못 게시한 경우도 같은 PERMISSION_DENIED 라
     * 구분할 수 없다. 클라이언트가 그 둘을 가려낼 방법은 없고, 화면이 안내하는 다음
     * 행동("새 번호를 받아 다시 연결")을 따라가도 페어링 화면이 그 상황을 다시
     * `error_server_setup` 으로 정확히 안내하므로 아이가 갇히지는 않는다.
     */
    suspend fun isStillMember(familyId: String, uid: String): Boolean? = try {
        val snapshot = db.collection("families").document(familyId)
            .collection("members").document(uid).get().await()
        if (snapshot.metadata.isFromCache && !snapshot.exists()) null else snapshot.exists()
    } catch (e: CancellationException) {
        throw e
    } catch (e: FirebaseFirestoreException) {
        if (e.code == FirebaseFirestoreException.Code.PERMISSION_DENIED) false else null
    } catch (e: Exception) {
        Log.w(TAG, "가족 멤버 확인 실패 — 화면은 아무 말도 하지 않는다: familyId=$familyId", e)
        null
    }

    /** 가족의 자녀 uid 를 찾는다. 아직 자녀가 안 붙었으면 null. */
    suspend fun findChildUid(familyId: String, preferredChildUid: String? = null): String? {
        val children = fetchMembers(familyId)
            .filter { it.role == "child" }
            .map { SelectableChild(it.uid, it.displayName, it.joinedAt) }
        return ChildSelector.select(children, preferredChildUid)?.uid
    }

    suspend fun familySchemaVersion(familyId: String): Int =
        db.collection("families").document(familyId).get().await()
            .getLong("schemaVersion")?.toInt() ?: 0

    /**
     * 기존 1:1 가족의 공용 schedules/places/settings를 당시 자녀 한 명 아래로 옮긴다.
     * 새 경로는 자체 서버에서도 `/families/{family}/children/{child}/...`로 그대로
     * 표현할 수 있다. 배치는 20개 장소 제한과 소수의 예약만 다뤄 500개 한도보다 작다.
     */
    suspend fun migrateLegacyFamilyData(familyId: String, primaryChildUid: String) {
        val familyRef = db.collection("families").document(familyId)
        val family = familyRef.get().await()
        if ((family.getLong("schemaVersion") ?: 0L) >= CURRENT_SCHEMA_VERSION) return

        val legacySchedules = familyRef.collection("schedules").get().await().documents
        val legacyPlaces = familyRef.collection("places").get().await().documents
        val legacyRinger = familyRef.collection("settings").document("ringer").get().await()
        val childRef = familyRef.collection("children").document(primaryChildUid)
        val batch = db.batch()
        legacySchedules.forEach { doc ->
            batch.set(childRef.collection("schedules").document(doc.id), doc.data.orEmpty())
        }
        legacyPlaces.forEach { doc ->
            batch.set(childRef.collection("places").document(doc.id), doc.data.orEmpty())
        }
        if (legacyRinger.exists()) {
            batch.set(childRef.collection("settings").document("ringer"), legacyRinger.data.orEmpty())
        }
        batch.update(
            familyRef,
            mapOf(
                "schemaVersion" to CURRENT_SCHEMA_VERSION,
                "primaryChildUid" to primaryChildUid,
            )
        )
        batch.commit().await()
    }

    /**
     * 자녀의 마지막 상태(children/{childUid} 문서 자체 — StatusReporter 주석 참고,
     * 설계서의 별도 status 하위 문서가 아니다)를 **한 번** 읽는다. 문서가 아직
     * 없으면(자녀 폰이 한 번도 안 올렸으면) null 이다.
     *
     * 옛 `observeChildStatus`(실시간 구독)를 이걸로 갈아치웠다. 구독을 없앤 이유는
     * 두 가지다.
     *
     * 1. **구독할 대상이 더 이상 안 바뀐다.** 자녀 폰이 위치를 올릴 때마다 이 문서를
     *    덮어쓰던 주기적 쓰기가 사라졌다(무료 한도, docs/known-issues.md 12번).
     *    이제 이 문서는 부모가 '지금 위치 확인'을 눌렀을 때와 하루 한 번만 바뀌므로,
     *    화면이 떠 있는 내내 리스너를 붙들고 있을 이유가 없다.
     * 2. **읽기가 언제 얼마나 일어나는지 코드에 보여야 한다.** 구독은 문서가 바뀔
     *    때마다 조용히 읽기를 만든다 — 한도를 지켜야 하는 앱에서 그건 계산할 수
     *    없는 비용이다.
     *
     * 자녀가 대답하는 순간을 화면이 알아야 하는 곳은 명령 문서 하나뿐이고, 그건
     * [CommandRepository.observeOne] 로 **명령이 끝날 때까지만** 짧게 붙인다.
     */
    suspend fun fetchChildStatus(
        familyId: String,
        childUid: String,
        source: Source = Source.DEFAULT,
    ): ChildStatusDoc? =
        db.collection("families").document(familyId)
            .collection("children").document(childUid)
            .get(source).await().toObject(ChildStatusDoc::class.java)

    /** 선택한 아이의 상태 문서를 실시간으로 구독한다. 호출자는 화면 종료 시 리스너를 제거해야 한다. */
    fun observeChildStatus(
        familyId: String,
        childUid: String,
        onChange: (ChildStatusDoc?) -> Unit,
        onError: (Exception) -> Unit,
    ): ListenerRegistration =
        db.collection("families").document(familyId)
            .collection("children").document(childUid)
            .addSnapshotListener { snapshot, error ->
                if (error != null) {
                    onError(error)
                    return@addSnapshotListener
                }
                onChange(snapshot?.toObject(ChildStatusDoc::class.java))
            }
}

/** 초대 코드와 대상 역할. 한 가족이 자녀용·보호자용 코드를 동시에 가질 수 있다. */
data class InviteCodeInfo(val code: String, val expiresAt: Long, val role: String = "child")

data class JoinResult(val familyId: String, val role: String)

/** Firestore 멤버 문서의 화면용 최소 표현. 자체 서버 구현도 이 계약만 맞추면 된다. */
data class FamilyMember(
    val uid: String,
    val role: String,
    val displayName: String,
    val joinedAt: Long,
)

class PairingException(val reason: Reason) : Exception(reason.name) {
    // ALREADY_FULL 은 지금은 joinFamily 가 던지지 않지만, Task 4/6 UI 문구가 이미
    // 이 값을 참조하고 나중에 다자녀 지원이 들어오면 다시 쓸 것이므로 남겨둔다.
    enum class Reason { NOT_FOUND, EXPIRED, ALREADY_FULL, OFFLINE, WRONG_ROLE }
}
