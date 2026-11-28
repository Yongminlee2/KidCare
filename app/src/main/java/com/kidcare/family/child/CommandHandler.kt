package com.kidcare.family.child

import android.content.Context
import android.util.Log
import com.kidcare.family.core.CommandRepository
import com.kidcare.family.core.ScheduleRepository
import com.kidcare.family.core.model.CommandDoc
import com.kidcare.family.core.model.CommandType
import com.kidcare.family.core.toRule
import com.kidcare.family.core.HolidayCalendar
import com.kidcare.family.logic.ScheduleResolver
import kotlinx.coroutines.CancellationException
import java.time.ZoneId

/**
 * 받은 명령 하나를 실행하고 결과를 되돌려 적는다.
 *
 * 같은 명령을 두 번 실행하지 않도록 최근 처리한 ID 를 기억한다. Firestore 스냅샷은
 * 캐시분과 서버분이 잇달아 오거나 재연결 시 다시 흘러올 수 있어서, 이게 없으면
 * 폰찾기 벨이 두 번 울린다(계약은 [CommandRepository.observePending] 참고).
 *
 * [context] 는 [RingerController]·[RingerStateStore] 같은 안드로이드 API 를 쓰는
 * 컨트롤러를 만드는 데 쓴다(Task 4). Task 5~6 이 같은 이유로 컨트롤러를 더 붙일 수 있다.
 *
 * [onLocateNow] 는 "지금 위치와 오늘 경로를 올려라"를 실제로 수행하는 곳
 * ([TrackingService.uploadNow])이다. 이 클래스가 직접 하지 않는 이유: 올릴 재료
 * (오늘 점 버퍼, 마지막 fix)가 전부 그 서비스 안에 있다. 여기서 서비스를 붙들면
 * 죽은 서비스 참조를 들고 있게 되고, 반대로 재료를 여기로 옮기면 위치 수집과
 * 명령 실행이 한 클래스에 뒤섞인다.
 *
 * [placeWatcher] 를 새로 만들지 않고 **서비스가 쓰는 그 인스턴스를 받는** 이유도
 * 같다(5단계 Task 3). 읽어 둔 장소 목록이 그 인스턴스 안에 있어서, 여기서 따로 하나
 * 만들어 refresh 하면 OS 지오펜스만 새것이 되고 위치 점마다 도는 판정은 옛 목록을
 * 계속 쓴다 — 부모가 지운 장소의 도착 알림이 그대로 올라온다.
 */
class CommandHandler(
    private val context: Context,
    private val onLocateNow: suspend (familyId: String, childUid: String) -> Unit,
    private val onStartLiveTracking: suspend (
        familyId: String,
        childUid: String,
        durationSeconds: Long,
        sessionId: String,
    ) -> Unit,
    private val onStopLiveTracking: suspend (
        familyId: String,
        childUid: String,
        sessionId: String?,
    ) -> Unit,
    private val placeWatcher: PlaceWatcher,
) {

    private val handled = object : LinkedHashSet<String>() {
        override fun add(element: String): Boolean {
            val added = super.add(element)
            while (size > MAX_REMEMBERED) remove(first())
            return added
        }
    }

    // SET_RINGER 가 쓰는 두 협력자. 명령마다 새로 만들지 않고 필드로 두는 이유는
    // RingerStateStore 가 SharedPreferences 를 감싸므로 매번 열고 닫을 필요가 없어서다.
    private val ringer = RingerController(context)
    private val state = RingerStateStore(context)

    // SYNC_RULES 가 쓴다(Task 8). ScheduleApplier 는 상태가 없으므로(협력자 두 개를
    // 그때그때 새로 만들 뿐) 매번 새로 만들어도 비용이 크지 않다 — 그래도 다른
    // 협력자들과 통일해 필드로 둔다.
    private val scheduleApplier = ScheduleApplier(context)

    private val limitSync = LimitSync(context)

    /**
     * 보호자가 위치를 받아 갈 때마다 아이에게 알린다(위치정보법 제19조 제3항).
     *
     * **지금은 꺼 둔다(2026-10-09).** 가족끼리만 쓰기로 해서 외부 배포가 없다. 상용 배포를
     * 다시 검토할 때 아래 두 `shareNotice.show(...)` 주석을 풀면 된다 —
     * docs/legal/location-law-check.md "가족끼리만 쓰기로 함" 참고.
     */
    @Suppress("unused")
    private val shareNotice = LocationShareNotice(context)

    suspend fun handle(familyId: String, childUid: String, command: CommandDoc) {
        if (!handled.add(command.id)) {
            Log.d(TAG, "이미 처리한 명령이라 건너뛴다: ${command.id}")
            return
        }

        // markDelivered 가 실제로(예외 없이) 성공해야만 아래에서 명령을 실행한다.
        //
        // 계획서 초안은 이 호출을 runCatching 으로 감싸 실패를 삼키고 그냥
        // 실행으로 넘어갔는데, Task 1 이 굳힌 전이 규칙(pending->delivered|failed,
        // delivered->done|failed, 종료 상태 이후 불가) 아래에서는 그게 사고로
        // 이어진다: 문서가 여전히 pending 인 채로 명령이 실행되고, 뒤이은
        // markDone 이 규칙상 pending->done 을 거부해 PERMISSION_DENIED 로 튕긴다.
        // 그 예외를 "명령 자체가 실패했다"로 잘못 해석해 markFailed 를 부르면
        // (pending->failed 는 허용되므로 이건 성공한다) 실제로는 실행된 명령이
        // "실패"로 보고된다 — 부모 화면에 거짓 실패가 뜬다. 게다가 문서가
        // pending 그대로 남은 채 프로세스가 재시작하면 observePending 이 이
        // 명령을 다시 통째로 넘겨줘 같은 명령(폰찾기 벨 등)이 두 번 실행될 수 있다.
        //
        // 그래서 delivered 표시가 실패하면 아무것도 실행하지 않고 여기서 멈춘다.
        // 문서는 pending 그대로 남고, CommandTransport.observePending 은 다음
        // 스냅샷(재연결 포함)에 같은 명령을 다시 통째로 넘겨준다 — 그때 다시
        // 시도된다. 여기서 자체 재시도 루프(대기 후 재호출)를 돌리지 않기로 했다:
        // 재전달 자체가 이미 관찰 계층의 계약이라(재연결마다 pending 문서 전체를
        // 다시 훑어 콜백) 같은 일을 이 함수 안에서 또 하면 중복일 뿐이고, 오프라인이
        // 길어질 때 이 코루틴을 얼마나 오래 붙들고 있을지 정할 근거도 마땅치 않다.
        // 실패 시 handled 에서 이 ID 를 지우는 이유: 위에서 이미 add 를 해 뒀으므로,
        // 지우지 않으면 다음 재전달이 "이미 처리한 명령"으로 걸러져 영영 재시도되지
        // 못한다.
        try {
            CommandRepository.markDelivered(familyId, childUid, command.id)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "delivered 표시 실패 — 명령을 실행하지 않고 다음 재전달을 기다린다: ${command.id}", e)
            handled.remove(command.id)
            return
        }

        try {
            when (command.type) {
                CommandType.SET_RINGER -> {
                    val mode = command.payload["mode"].orEmpty()
                    // 즉시 변경은 다음 예약 경계까지만 유효하다(설계서 §4.3). "until"은
                    // 부모 폰이 보낸 값이 아니라 지금부터 자녀 폰이 직접 계산한다 — 두
                    // 폰의 시계·시간대가 다를 수 있고, 이 값을 실제로 강제하는(=이 즉시
                    // 변경을 끝내는) 쪽은 자녀 폰이므로 그 경계도 자녀 폰이 정해야 한다.
                    //
                    // 경계 계산을 소리 모드 변경 **앞**으로 옮긴 이유(Task 10 리뷰):
                    // 이 계산은 Firestore 를 한 번 다녀오는 suspend 함수다. 예전에는
                    //     state.overrideMode = mode          // 즉시
                    //     state.overrideUntil = 계산결과      // 왕복 뒤
                    // 순서라, 그 왕복이 도는 동안 저장소에 "새 모드 + 지나간 옛 해제
                    // 시각"이 남아 있었다. 그 사이에 예약 경계 알람이 자기 IO 코루틴에서
                    // 깨어나면(ScheduleAlarmReceiver → ScheduleApplier.applyNow →
                    // RingerController.desiredMode) 그 조합을 "만료된 즉시 변경"으로 읽어
                    // 방금 만든 변경을 지우고 예약 모드를 다시 씌운다 — markDone 이
                    // 부모에게 이미 "완료"라고 말한 뒤에.
                    //
                    // 이제 왕복이 먼저 끝나고, 모드와 해제 시각이 setOverride 한 번으로
                    // 함께 보이게 된다(RingerStateStore.setOverride 주석). 두 값이 따로
                    // 보이는 순간 자체가 없어진 것이라, 그 사이에 경계 알람이 아무리
                    // 여러 번 깨어나도 옛 상태 아니면 새 상태 둘 중 하나만 본다.
                    val until = nextRuleBoundaryMillis(familyId, childUid)
                    if (!ringer.apply(mode)) {
                        // 권한이 없거나(무음·진동은 방해 금지 접근이 필요) 모드 값이
                        // 이상하면 조용히 무시하지 않고 실패로 남긴다 — 부모가 눌렀는데
                        // 왜 안 바뀌는지 알 길이 없어지는 상황(Task 4 설계 의도)을 막는다.
                        // 여기서 돌아가면 저장소는 손도 대지 않은 상태 그대로다.
                        CommandRepository.markFailed(familyId, childUid, command.id, "ringer_denied")
                        return
                    }
                    state.setOverride(mode, until)
                    // 모드 적용 자체는 이미 성공했다. 상태 동기화가 실패해도 명령을
                    // 실패로 뒤집지는 않고, 다음 위치 확인/안전 업로드가 다시 맞춘다.
                    try {
                        StatusReporter().reportRingerMode(familyId, childUid, mode, ringer.dndState())
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        Log.w(TAG, "소리 모드 상태 동기화 실패 — 다음 상태 업로드에서 복구", e)
                    }
                }
                // 보호자 화면에 저장돼 있던 값이 아니라, 이 순간 Android 시스템에
                // 실제로 적용된 벨소리 모드를 읽어 올린다. 조회만 하므로 소리나 진동은
                // 발생하지 않는다. 상태 쓰기까지 성공한 뒤에만 아래 markDone 으로
                // 내려가야 보호자 폰이 갱신된 값을 읽고 "현재 상태"라고 말할 수 있다.
                CommandType.QUERY_RINGER -> {
                    val currentMode = ringer.currentMode()
                    StatusReporter().reportRingerMode(familyId, childUid, currentMode, ringer.dndState())
                    Log.i(TAG, "실제 소리 모드 조회 완료: $currentMode")
                }
                CommandType.FIND_PHONE -> FindPhoneController.start(context)
                CommandType.STOP_FIND -> FindPhoneController.stop(context)
                // 규칙이 바뀌었으니 다시 읽어 알람을 새로 건다(Task 8). refresh() 안에서
                // 이미 네트워크 실패를 잡아 재시도 알람으로 물러나므로, 여기서 실패해도
                // (아래 catch 로 내려가) 예약이 완전히 멈추지는 않는다.
                //
                // 같은 명령이 장소도 다시 읽는다(5단계 Task 3). 부모 화면은 예약과 장소
                // 양쪽에서 이 하나의 신호를 보내고, 자녀 폰은 둘 다 다시 읽는다 —
                // 명령 종류를 나누면 부모 쪽에서 어느 쪽을 보낼지 고르는 갈래가 하나
                // 늘고, 그 갈래를 잘못 고르면 조용히 옛 상태로 돈다. 장소 쪽 실패는
                // 예약까지 같이 죽이지 않도록 순서를 예약 뒤로 둔다.
                CommandType.SYNC_RULES -> {
                    scheduleApplier.refresh(familyId, childUid)
                    placeWatcher.refresh(familyId, childUid)
                    limitSync.refresh(familyId, childUid)
                }
                // 설정을 먼저 다시 읽는다 — 부모는 이 명령의 완료를 "방금 바꾼 것이 걸렸다"로
                // 읽는다(guardian/ChildApply).
                CommandType.QUERY_USAGE -> {
                    limitSync.refresh(familyId, childUid)
                    limitSync.reportUsage(familyId, childUid)
                }
                // "지금 위치와 오늘 경로를 올려라". 무료 한도 때문에 자녀 폰은 더 이상
                // 주기적으로 아무것도 올리지 않으므로(docs/known-issues.md 12번), 부모의
                // 이 물음이 상태·경로 문서가 쓰이는 주된 순간이다. 아직 위치를 못 잡았으면
                // 아래 catch 가 그 사유(locate_no_fix)를 명령 문서에 적어 부모에게 알린다 —
                // 조용히 done 으로 끝내면 부모는 지도의 옛 위치를 방금 확인한 것으로 읽는다.
                CommandType.LOCATE_NOW -> {
                    onLocateNow(familyId, childUid)
                    // 가족 전용이라 꺼 둠(위 shareNotice 주석).
                    // shareNotice.show(familyId, command.requestedBy, LocationShareNotice.Kind.LOCATE)
                }
                CommandType.START_LIVE_TRACKING -> {
                    val durationSeconds = command.payload[CommandType.PAYLOAD_DURATION_SECONDS]
                        ?.toLongOrNull()
                        ?.coerceIn(MIN_LIVE_DURATION_SECONDS, MAX_LIVE_DURATION_SECONDS)
                        ?: DEFAULT_LIVE_DURATION_SECONDS
                    val sessionId = command.payload[CommandType.PAYLOAD_SESSION_ID]
                        ?.trim()
                        ?.take(MAX_SESSION_ID_LENGTH)
                        ?.takeIf { it.isNotEmpty() }
                        ?: command.id
                    onStartLiveTracking(familyId, childUid, durationSeconds, sessionId)
                    // 가족 전용이라 꺼 둠(위 shareNotice 주석).
                    // shareNotice.show(familyId, command.requestedBy, LocationShareNotice.Kind.LIVE)
                }
                CommandType.STOP_LIVE_TRACKING -> {
                    val sessionId = command.payload[CommandType.PAYLOAD_SESSION_ID]
                        ?.trim()
                        ?.take(MAX_SESSION_ID_LENGTH)
                        ?.takeIf { it.isNotEmpty() }
                    onStopLiveTracking(familyId, childUid, sessionId)
                }
                // 부모의 한마디를 띄운다(5단계 Task 5). **여기서 done 을 적지 않고
                // return 하는 것이 이 명령의 전부다** — done 은 아이가 '확인했어요'를
                // 눌렀다는 뜻이고 그걸 적는 쪽은 MessageActivity 다. 아래 markDone 까지
                // 흘러가면 아이가 화면을 보기도 전에 부모 화면이 '읽음'이 된다.
                //
                // 그래서 이 명령만 delivered 에서 오래 머무를 수 있다. 그건 고장이 아니라
                // "전해졌지만 아직 안 읽음"이고, 부모 화면이 그렇게 말한다
                // (CommandType.MESSAGE 주석 참고).
                CommandType.MESSAGE -> {
                    val text = command.payload[CommandType.PAYLOAD_TEXT].orEmpty().trim()
                    if (text.isEmpty()) {
                        // 보내는 쪽이 빈 문장을 막지만(ControlFragment), 빈 화면을 띄우고
                        // 아이에게 확인을 누르라고 하느니 실패로 끝내는 편이 정직하다.
                        CommandRepository.markFailed(familyId, childUid, command.id, "message_empty")
                        return
                    }
                    if (!MessageActivity.show(context, familyId, childUid, command.id, text)) {
                        CommandRepository.markFailed(
                            familyId, childUid, command.id, CommandType.ERROR_NOTIFICATION_OFF,
                        )
                    }
                    return
                }
                // 부모가 맞춘 알람시계(5단계 Task 6). **부모 폰이 보낸 절대 시각을 쓰지
                // 않는다** — 오는 것은 하루 안의 분 하나뿐이고, "오늘 그 시각, 이미 지났으면
                // 내일"은 이 폰이 푼다(RemoteAlarmController.resolveTrigger). 두 폰의 시계·
                // 시간대가 다를 수 있고 그 시각을 실제로 지키는 쪽은 이 폰이다.
                //
                // 여기서 done 까지 흘러가는 것이 맞다(MESSAGE 와 다른 점). 여기서 done 은
                // "알람을 걸었다"는 뜻이지 "아이가 일어났다"가 아니고, 부모 화면도 그렇게
                // 말한다(control_alarm_state_confirmed).
                CommandType.SET_ALARM -> {
                    val minuteOfDay = command.payload[CommandType.PAYLOAD_AT_MINUTE_OF_DAY]
                        ?.trim()?.toIntOrNull()
                    if (minuteOfDay == null ||
                        minuteOfDay !in 0..RemoteAlarmController.MAX_MINUTE_OF_DAY
                    ) {
                        // 부모 화면(MaterialTimePicker)으로는 만들 수 없는 값이다. 그래도
                        // 검사하는 이유는 이 앱의 위협 모델에 아이 본인이 들어 있어서다 —
                        // 아이는 Firestore 를 직접 두드릴 수 있다(firestore.rules 주석).
                        CommandRepository.markFailed(
                            familyId, childUid, command.id, CommandType.ERROR_ALARM_BAD_TIME,
                        )
                        return
                    }
                    val label = command.payload[CommandType.PAYLOAD_LABEL].orEmpty().trim()
                    if (!RemoteAlarmController.set(context, minuteOfDay, label)) {
                        // 정확한 알람을 못 건다. 부정확한 알람으로 조용히 물러나면 부모는
                        // 아이가 그 시각에 깨워진다고 믿는다 — 그 거짓말이 이 기능에서
                        // 제일 나쁜 실패다(CommandType.ERROR_ALARM_EXACT_DENIED 주석).
                        CommandRepository.markFailed(
                            familyId, childUid, command.id, CommandType.ERROR_ALARM_EXACT_DENIED,
                        )
                        return
                    }
                }
                // 걸린 알람이 없어도 실패로 적지 않는다 — 부모가 원한 상태(알람 없음)는
                // 이미 이뤄져 있다(STOP_FIND 와 같은 규율).
                CommandType.CANCEL_ALARM -> RemoteAlarmController.cancel(context)
                else -> {
                    // 모르는 종류를 조용히 무시하면 보호자 화면에 "전달 중"으로
                    // 영원히 멈춰 보인다. delivered 는 이미 성공했으니
                    // delivered->failed 로 명확히 끝낸다.
                    Log.w(TAG, "모르는 명령 종류: ${command.type}")
                    CommandRepository.markFailed(
                        familyId, childUid, command.id, CommandType.ERROR_UNKNOWN_TYPE,
                    )
                    return
                }
            }
            CommandRepository.markDone(familyId, childUid, command.id)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            // 이 시점의 실패는 markDelivered 가 이미 성공한 뒤라 문서는 최소
            // delivered 상태다 — pending->failed 든 delivered->failed 든 규칙이
            // 허용하므로 markFailed 를 여기서 불러도 안전하다.
            Log.w(TAG, "명령 실행 실패: ${command.type}", e)
            try {
                CommandRepository.markFailed(familyId, childUid, command.id, e.message.orEmpty())
            } catch (e2: CancellationException) {
                throw e2
            } catch (e2: Exception) {
                // failed 표시마저 실패하면 문서는 delivered 로 멈춘 채 남는다.
                // observePending 은 pending 문서만 훑으므로 이 명령이 다시
                // 실행되는 일은 없다 — 다만 부모 화면에는 "전달 중"으로 멈춰
                // 보일 수 있다는 점은 알려 둔다.
                Log.w(TAG, "failed 표시 실패 — 문서가 delivered 로 멈춰 있을 수 있다: ${command.id}", e2)
            }
        }
    }

    /**
     * SET_RINGER 의 즉시 변경이 풀리는 시각(설계서 §4.3). 지금 규칙을 읽어 다음 경계를
     * 구한다 — 규칙이 하나도 없으면(활성·비활성 통틀어) [ScheduleResolver.resolveAt] 의
     * nextBoundaryMillis 가 null 이고, 그걸 0(해제 시각 없음, [RingerStateStore.overrideUntil]
     * 문서 참고)으로 바꿔 돌려준다.
     *
     * 규칙을 못 읽으면(오프라인 등)도 0 으로 물러난다: 즉시 변경이 무기한으로 남을 뿐이고,
     * 그 뒤 SYNC_RULES 나 재부팅·시각변경으로 [ScheduleApplier.refresh] 가 다시 돌면
     * (state.ruleMode 가 갱신되고) [RingerController.desiredMode] 가 다시 규칙을 반영한다 —
     * 명령 자체를 실패로 되돌리는 것보다, 즉시 변경만은 확실히 적용하고 경계 계산을
     * 나중으로 미루는 쪽이 부모의 의도("지금 당장 이 모드로")에 더 가깝다.
     */
    private suspend fun nextRuleBoundaryMillis(familyId: String, childUid: String): Long = try {
        val rules = ScheduleRepository.fetchSchedules(familyId, childUid).map { it.toRule() }
        val zone = ZoneId.systemDefault()
        // 예약과 같은 달력을 봐야 한다. 여기만 공휴일을 모르면 공휴일에 즉시 변경이
        // "다음 경계"라며 엉뚱한 시각에 풀린다.
        val holidays = if (state.holidayOff) {
            HolidayCalendar.around(java.time.LocalDate.now(zone))
        } else {
            emptySet()
        }
        ScheduleResolver.resolveAt(rules, System.currentTimeMillis(), zone, holidays)
            .nextBoundaryMillis ?: 0L
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Log.w(TAG, "예약 규칙을 못 읽어 즉시 변경 해제 시각을 못 정함 — 무기한으로 둔다", e)
        0L
    }

    private companion object {
        const val TAG = "CommandHandler"
        const val MAX_REMEMBERED = 100
        const val MIN_LIVE_DURATION_SECONDS = 30L
        const val DEFAULT_LIVE_DURATION_SECONDS = 10 * 60L
        const val MAX_LIVE_DURATION_SECONDS = 10 * 60L
        const val MAX_SESSION_ID_LENGTH = 100
    }
}
