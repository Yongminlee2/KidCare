package com.kidcare.family.guardian

import android.util.Log
import com.google.firebase.firestore.ListenerRegistration
import com.kidcare.family.core.CommandRepository
import com.kidcare.family.core.LimitRepository
import com.kidcare.family.core.model.CommandState
import com.kidcare.family.core.model.CommandType
import com.kidcare.family.core.model.UsageDoc
import kotlin.coroutines.resume
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull

/**
 * 부모가 바꾼 제한이 아이 폰에 걸렸는지 확인한다. [LockCard] 와 [LimitsActivity] 가 함께 쓴다.
 *
 * 아이 폰은 설정 문서를 지켜보고 있어(child/TrackingService) 명령 없이도 곧 반영하지만,
 * "저장했다"와 "걸렸다"는 다르다. `query_usage` 를 보내면 아이 폰이 설정을 다시 읽고 권한
 * 상태를 올린 뒤 완료라고 답하므로, 왕복 한 번으로 둘 다 확인된다.
 */
object ChildApply {

    /** 아이 폰의 대답. NONE 은 못 보냈거나, 대답이 없거나, 실패한 것. */
    enum class Answer { DONE, OUTDATED, NONE }

    class Result(val answer: Answer, val usage: UsageDoc? = null)

    /** 설정 쓰기와 명령 보내기를 기다리는 한도. 오프라인이면 쓰기는 대기열에 남는다. */
    const val SEND_TIMEOUT_MILLIS = 15_000L
    private const val ANSWER_TIMEOUT_MILLIS = 60_000L
    private const val TAG = "ChildApply"

    suspend fun refreshUsage(familyId: String, childUid: String): Result {
        val answer = sendAndWait(familyId, childUid, CommandType.QUERY_USAGE)
        if (answer != Answer.DONE) return Result(answer)
        return try {
            Result(Answer.DONE, LimitRepository.fetchUsage(familyId, childUid))
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "사용 기록 읽기 실패", e)
            Result(Answer.NONE)
        }
    }

    /** 명령을 보내고 아이 폰의 대답을 기다린다. */
    private suspend fun sendAndWait(familyId: String, childUid: String, type: String): Answer = try {
        val id = withTimeoutOrNull(SEND_TIMEOUT_MILLIS) {
            CommandRepository.send(familyId, childUid, type)
        }
        if (id == null) Answer.NONE else withTimeoutOrNull(ANSWER_TIMEOUT_MILLIS) {
            suspendCancellableCoroutine { continuation ->
                var registration: ListenerRegistration? = null
                fun finish(result: Answer) {
                    registration?.remove()
                    if (continuation.isActive) continuation.resume(result)
                }
                registration = CommandRepository.observeOne(
                    familyId, childUid, id,
                    onChange = { command ->
                        if (command.state == CommandState.DONE) {
                            finish(Answer.DONE)
                        } else if (command.state == CommandState.FAILED) {
                            finish(
                                if (command.error == CommandType.ERROR_UNKNOWN_TYPE) Answer.OUTDATED
                                else Answer.NONE,
                            )
                        }
                    },
                    onError = { finish(Answer.NONE) },
                )
                continuation.invokeOnCancellation { registration?.remove() }
            }
        } ?: Answer.NONE
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Log.w(TAG, "명령 실패: $type", e)
        Answer.NONE
    }
}
