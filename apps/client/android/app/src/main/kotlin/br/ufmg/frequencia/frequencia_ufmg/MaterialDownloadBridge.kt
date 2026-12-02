package br.ufmg.frequencia.frequencia_ufmg

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ResultReceiver
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.Data
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.WorkQuery
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.TimeUnit

class MaterialDownloadBridge(private val context: Context) {
    private val workManager = WorkManager.getInstance(context)

    fun handle(method: String, rawArguments: Any?, result: MethodChannel.Result) {
        try {
            val arguments = rawArguments as? Map<*, *> ?: emptyMap<Any, Any>()
            when (method) {
                "beginPreparation" -> beginPreparation(arguments, result)
                "endPreparation" -> {
                    MaterialPreparationService.finish(requireString(arguments, "session_id", 96))
                    result.success(null)
                }
                "enqueue" -> {
                    val spec = MaterialDownloadSpec.from(arguments)
                    val persisted = enqueue(spec).result
                    persisted.addListener({
                        try {
                            persisted.get()
                            MaterialDownloadNotifications.refresh(context, spec.namespace)
                            result.success(null)
                        } catch (error: Exception) {
                            val cause = error.cause ?: error
                            android.util.Log.e("MaterialDownload", org.json.JSONObject()
                                .put("event", "material_download_enqueue_failed")
                                .put("file_id", spec.id).put("namespace", spec.namespace)
                                .put("error_type", cause.javaClass.simpleName)
                                .put("stage", "queue_commit")
                                .put("error_message", cause.message?.take(600)).toString())
                            result.error("material_download_enqueue_failed", "Não foi possível incluir o arquivo na fila.", null)
                        }
                    }, ContextCompat.getMainExecutor(context))
                }
                "listQueue" -> listQueue(arguments, result)
                "reportBatch" -> {
                    reportBatch(arguments)
                    result.success(null)
                }
                "dismiss" -> {
                    dismiss(arguments)
                    result.success(null)
                }
                "cancel" -> {
                    cancel(arguments)
                    result.success(null)
                }
                "cancelAll" -> {
                    cancelAll(arguments)
                    result.success(null)
                }
                else -> {
                    result.notImplemented()
                    return
                }
            }
        } catch (_: IllegalArgumentException) {
            result.error("invalid_material_download", "Dados de download inválidos.", null)
        }
    }

    private fun beginPreparation(arguments: Map<*, *>, result: MethodChannel.Result) {
        val namespace = requireNamespace(arguments)
        val session = requireString(arguments, "session_id", 96)
        require(Regex("^[A-Za-z0-9-]+$").matches(session))
        val operation = requireString(arguments, "operation_id", 128)
        val count = (arguments["material_count"] as? Number)?.toInt() ?: 0
        require(count in 1..1000)
        val handler = Handler(Looper.getMainLooper())
        var answered = false
        val timeout = Runnable {
            if (!answered) {
                answered = true
                MaterialPreparationService.finish(session)
                result.error("material_preparation_start_timeout", "O Android não confirmou o início da preparação.",
                    mapOf("stage" to "foreground_ack", "batch_id" to session))
            }
        }
        val receiver = object : ResultReceiver(handler) {
            override fun onReceiveResult(code: Int, data: Bundle?) {
                if (answered) { MaterialPreparationService.finish(session); return }
                answered = true
                handler.removeCallbacks(timeout)
                if (code == 0) result.success(null)
                else result.error("material_preparation_start_denied", "O Android recusou a preparação em segundo plano.",
                    mapOf("stage" to "foreground_ack", "batch_id" to session,
                        "cause_type" to data?.getString("cause_type"), "cause_message" to data?.getString("cause_message")))
            }
        }
        handler.postDelayed(timeout, 10_000)
        try {
            ContextCompat.startForegroundService(context, Intent(context, MaterialPreparationService::class.java)
                .putExtra("namespace", namespace)
                .putExtra("session_id", session)
                .putExtra("operation_id", operation)
                .putExtra("material_count", count)
                .putExtra("ready", receiver))
        } catch (error: Exception) {
            answered = true
            handler.removeCallbacks(timeout)
            result.error("material_preparation_start_failed", "Não foi possível iniciar a preparação.",
                mapOf("stage" to "service_launch", "batch_id" to session,
                    "cause_type" to error.javaClass.simpleName, "cause_message" to error.message?.take(600)))
        }
    }

    private fun reportBatch(arguments: Map<*, *>) {
        val namespace = requireNamespace(arguments)
        val failed = (arguments["failed_count"] as? Number)?.toInt() ?: throw IllegalArgumentException("failed_count")
        require(failed in 0..1000)
        val reason = arguments["failure_reason"] as? String ?: ""
        require(reason in setOf("", "network", "authentication", "absent", "other"))
        val course = arguments["course_id"] as? String ?: ""
        require(course.length <= 128)
        val files = (arguments["file_ids"] as? List<*> ?: emptyList<Any>()).map {
            (it as? String)?.takeIf { id -> id.isNotEmpty() && id.length <= 512 } ?: throw IllegalArgumentException("file_ids")
        }
        require(files.size <= 2000)
        MaterialDownloadNotifications.reportBatch(context, namespace, MaterialDownloadNotificationPolicy.Batch(
            requireString(arguments, "batch_id", 96), requireString(arguments, "label", 200), course, failed, reason, files))
    }

    private fun listQueue(arguments: Map<*, *>, result: MethodChannel.Result) {
        val namespace = requireNamespace(arguments)
        val dismissed = dismissedIds(namespace)
        val future = workManager.getWorkInfosByTag(namespaceTag(namespace))
        future.addListener(
            {
                try {
                    result.success(
                        // WorkManager retains old failures after a successful retry.
                        // Show the latest request, not every historical attempt.
                        future.get().sortedByDescending {
                            MaterialDownloadExecution.queuedAt(it.tags)
                        }.map(::progressMap).filter {
                            (it["id"] as String).isNotEmpty()
                        }.distinctBy {
                            it["id"]
                        }.filterNot {
                            dismissed.contains(it["id"] as String)
                        },
                    )
                } catch (_: Exception) {
                    result.error("material_download_status", "Não foi possível consultar os downloads.", null)
                }
            },
            ContextCompat.getMainExecutor(context),
        )
    }

    private fun progressMap(info: WorkInfo): Map<String, Any> {
        val progress = if (info.state.isFinished) info.outputData else info.progress
        val failureCode = progress.getString("failure_code") ?: ""
        return mapOf(
            "id" to (progress.getString("id") ?: info.tags.firstOrNull {
                it.startsWith("material-id-")
            }?.removePrefix("material-id-") ?: ""),
            "name" to (progress.getString("name") ?: info.tags.firstOrNull {
                it.startsWith("material-name-")
            }?.removePrefix("material-name-") ?: "Material"),
            "state" to if (failureCode.isEmpty()) info.state.name.lowercase() else "failed",
            "downloaded" to progress.getLong("downloaded", 0),
            "total" to progress.getLong("total", 0),
            "failureCode" to failureCode,
            "stage" to (progress.getString("stage") ?: "native_worker"),
            "workId" to info.id.toString(),
            "attempt" to progress.getInt("attempt", 0),
            "elapsedMs" to progress.getLong("elapsed_ms", 0),
            "httpStatus" to progress.getInt("http_status", 0),
        )
    }

    private fun enqueue(spec: MaterialDownloadSpec): androidx.work.Operation {
        setDismissed(spec.namespace, spec.id, dismissed = false)
        val request = OneTimeWorkRequestBuilder<MaterialDownloadWorker>()
            .setInputData(
                Data.Builder()
                    .putAll(spec.workerInput())
                    .build(),
            )
            .setConstraints(
                Constraints.Builder()
                    .setRequiredNetworkType(NetworkType.CONNECTED)
                    .build(),
            )
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 15, TimeUnit.SECONDS)
            .apply {
                if (MaterialDownloadExecution.usesScheduledJob(Build.VERSION.SDK_INT)) {
                    setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
                }
            }
            .addTag(namespaceTag(spec.namespace))
            .addTag(spec.itemTag)
            .addTag("material-queued-at-${System.currentTimeMillis()}")
            .addTag("material-id-${spec.id}")
            .addTag("material-name-${spec.name}")
            .build()
        return workManager.beginUniqueWork(
            spec.queueWorkName,
            ExistingWorkPolicy.APPEND_OR_REPLACE,
            request,
        ).enqueue()
    }

    private fun cancel(arguments: Map<*, *>) {
        val id = requireString(arguments, "id", 512)
        val namespace = requireNamespace(arguments)
        setDismissed(namespace, id, dismissed = true)
        val itemTag = MaterialDownloadSpec.uniqueWorkName(namespace, id)
        workManager.cancelAllWorkByTag(itemTag)
    }

    private fun dismiss(arguments: Map<*, *>) {
        val id = requireString(arguments, "id", 512)
        val namespace = requireNamespace(arguments)
        setDismissed(namespace, id, dismissed = true)
    }

    private fun dismissedIds(namespace: String): Set<String> =
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
            .getStringSet(dismissedKey(namespace), emptySet())
            ?.toSet() ?: emptySet()

    private fun setDismissed(namespace: String, id: String, dismissed: Boolean) {
        val preferences = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
        val ids = preferences.getStringSet(dismissedKey(namespace), emptySet())
            ?.toMutableSet() ?: mutableSetOf()
        if (dismissed) ids.add(id) else ids.remove(id)
        preferences.edit().putStringSet(dismissedKey(namespace), ids).apply()
    }

    private fun dismissedKey(namespace: String) = "dismissed-$namespace"

    /**
     * Clearing an account's materials also forgets its download history:
     * cancelled requests stay in WorkManager's database with their source URL
     * (which carries the Moodle token) and file names in tags. WorkManager can
     * only prune globally, so they are pruned at once when no other account on
     * this device has download history to keep; otherwise WorkManager drops
     * them with its own retention of finished work (about a day). The
     * account's dismissed list is removed either way.
     */
    private fun cancelAll(arguments: Map<*, *>) {
        val namespace = requireNamespace(arguments)
        val executor = ContextCompat.getMainExecutor(context)
        workManager.cancelAllWorkByTag(namespaceTag(namespace)).result.addListener(
            {
                val finished = workManager.getWorkInfos(
                    WorkQuery.fromStates(
                        WorkInfo.State.SUCCEEDED,
                        WorkInfo.State.FAILED,
                        WorkInfo.State.CANCELLED,
                    ),
                )
                finished.addListener(
                    {
                        val tags = runCatching { finished.get() }.getOrNull()
                            ?.map { it.tags }
                        if (tags != null && mayPruneAfterClearing(namespace, tags)) {
                            workManager.pruneWork()
                        }
                    },
                    executor,
                )
            },
            executor,
        )
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
            .edit()
            .remove(dismissedKey(namespace))
            .apply()
    }

    private fun requireNamespace(arguments: Map<*, *>): String {
        val namespace = requireString(arguments, "namespace", 24)
        require(Regex("^[0-9a-f]{24}$").matches(namespace))
        return namespace
    }

    private fun requireString(arguments: Map<*, *>, key: String, max: Int): String {
        val value = arguments[key] as? String ?: throw IllegalArgumentException(key)
        require(value.isNotEmpty() && value.length <= max)
        return value
    }

    companion object {
        const val CHANNEL = "br.ufmg.frequencia.frequencia_ufmg/material_downloads"
        private const val PREFERENCES = "material_downloads"
        private const val NAMESPACE_PREFIX = "moodle-materials-"
        fun namespaceTag(namespace: String) = "$NAMESPACE_PREFIX$namespace"

        /** True when no finished work belongs to another account's downloads. */
        fun mayPruneAfterClearing(namespace: String, finishedTags: List<Set<String>>): Boolean {
            val own = namespaceTag(namespace)
            return finishedTags.none { tags ->
                tags.any { it.startsWith(NAMESPACE_PREFIX) && it != own }
            }
        }
    }
}
