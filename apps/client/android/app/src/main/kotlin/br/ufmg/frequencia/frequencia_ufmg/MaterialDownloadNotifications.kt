package br.ufmg.frequencia.frequencia_ufmg

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.Observer
import androidx.work.WorkInfo
import androidx.work.WorkManager
import java.util.UUID
import org.json.JSONObject

/** Observes durable WorkManager states, including completion after doWork returns. */
object MaterialDownloadNotifications {
    private const val CHANNEL = "material_downloads"
    private const val FAILURE_CHANNEL = "material_download_failures"
    private const val BATCHES = "material_download_batches"
    private const val MAX_BATCHES = 20
    const val ACTION_OPEN_FAILURES = "br.ufmg.frequencia.frequencia_ufmg.OPEN_MATERIAL_FAILURES"
    private const val UPDATE_INTERVAL_MS = 750L
    private val handler = Handler(Looper.getMainLooper())
    private val queues = mutableMapOf<String, Queue>()
    private class Queue(val context: Context, val namespace: String) {
        val source = WorkManager.getInstance(context).getWorkInfosByTagLiveData(MaterialDownloadBridge.namespaceTag(namespace))
        lateinit var observer: Observer<List<WorkInfo>>
        var lastView: MaterialDownloadNotificationPolicy.View? = null
        var lastPosted = 0L
        var deferred: Runnable? = null
        var denialLogged = false
        var revision = 0L
        var finished = -1
    }
    fun id(namespace: String): Int = MaterialDownloadSpec.notificationId(namespace)
    fun preparation(context: Context): Notification = builder(context)
        .setContentTitle("Baixando materiais").setContentText("Preparando arquivos…")
        .setProgress(0, 0, true).build()
    fun refresh(context: Context, namespace: String) {
        handler.post {
            try {
                val queue = queues[namespace] ?: Queue(context.applicationContext, namespace).also { q ->
                    queues[namespace] = q
                    q.observer = Observer { render(q, it) }
                    q.source.observeForever(q.observer)
                }
                queue.source.value?.let { render(queue, it) }
            } catch (error: Exception) { log(namespace, "queue_observation_failed", error) }
        }
    }
    private fun render(queue: Queue, work: List<WorkInfo>, confirmedEmpty: Boolean = false) {
        if (queues[queue.namespace] !== queue) return
        // Batches settle when a file finishes, not on every progress tick.
        val finished = work.count { it.state.isFinished }
        if (finished != queue.finished) {
            queue.finished = finished
            settleBatches(queue.context, queue.namespace)
        }
        val view = MaterialDownloadNotificationPolicy.view(work.map { info ->
            MaterialDownloadNotificationPolicy.Item(info.id.toString(), info.progress.getString("name")
                ?: info.tags.firstOrNull { it.startsWith("material-name-") }?.removePrefix("material-name-") ?: "Material",
                info.state.name.lowercase())
        }, MaterialPreparationService.pendingCount(queue.namespace))
        if (view == null) {
            if (!confirmedEmpty) {
                // LiveData can still hold the empty snapshot from before enqueue.
                // Confirm against the committed queue before removing the handover notification.
                val revision = queue.revision
                val fresh = WorkManager.getInstance(queue.context)
                    .getWorkInfosByTag(MaterialDownloadBridge.namespaceTag(queue.namespace))
                fresh.addListener({
                    try {
                        if (queue.revision == revision) render(queue, fresh.get(), true)
                    } catch (error: Exception) { log(queue.namespace, "queue_confirmation_failed", error) }
                }, androidx.core.content.ContextCompat.getMainExecutor(queue.context))
                return
            }
            queue.deferred?.let(handler::removeCallbacks)
            queue.source.removeObserver(queue.observer)
            queues.remove(queue.namespace)
            queue.context.getSystemService(NotificationManager::class.java).cancel(id(queue.namespace))
            log(queue.namespace, "queue_finished")
            return
        }
        queue.revision++
        if (view == queue.lastView) return
        val now = SystemClock.elapsedRealtime()
        val wait = UPDATE_INTERVAL_MS - (now - queue.lastPosted)
        if (wait > 0 && queue.lastView != null) {
            if (queue.deferred == null) {
                queue.deferred = Runnable { queue.deferred = null; queue.source.value?.let { render(queue, it) } }
                handler.postDelayed(queue.deferred!!, wait)
            }
            return
        }
        val notification = builder(queue.context).setContentTitle(view.title)
            .setContentText(view.text).setSubText(if (view.remaining > 0) "${view.remaining} na fila" else null)
            .setProgress(0,0,true)
            .setContentIntent(PendingIntent.getActivity(queue.context, id(queue.namespace),
                Intent(queue.context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
        view.activeId?.let { notification.addAction(android.R.drawable.ic_menu_close_clear_cancel,
            "Cancelar arquivo", WorkManager.getInstance(queue.context).createCancelPendingIntent(UUID.fromString(it))) }
        try {
            queue.context.getSystemService(NotificationManager::class.java).notify(id(queue.namespace), notification.build())
            if (queue.lastView == null) log(queue.namespace, "queue_started")
            queue.lastView = view; queue.lastPosted = now
        } catch (error: SecurityException) {
            if (!queue.denialLogged) {
                log(queue.namespace, "notification_denied", error)
                queue.denialLogged = true
            }
        }
    }
    /**
     * Remembers a user-started batch until its queued files finish, so that it
     * ends in exactly one notification (or none when every file was saved).
     * Durable: a worker in a later process settles it through [refresh].
     */
    fun reportBatch(context: Context, namespace: String, batch: MaterialDownloadNotificationPolicy.Batch) {
        handler.post {
            try {
                val prefs = context.getSharedPreferences(BATCHES, Context.MODE_PRIVATE)
                val batches = MaterialDownloadNotificationPolicy.Batch.listFromJson(prefs.getString(namespace, null))
                    .filterNot { it.id == batch.id }.takeLast(MAX_BATCHES - 1) + batch
                prefs.edit().putString(namespace, MaterialDownloadNotificationPolicy.Batch.listToJson(batches)).commit()
                settleBatches(context.applicationContext, namespace)
            } catch (error: Exception) { log(namespace, "batch_report_failed", error) }
        }
    }

    private fun settleBatches(context: Context, namespace: String) {
        val prefs = context.getSharedPreferences(BATCHES, Context.MODE_PRIVATE)
        if (MaterialDownloadNotificationPolicy.Batch.listFromJson(prefs.getString(namespace, null)).isEmpty()) return
        // A fresh query: LiveData may still hold the snapshot from before enqueue.
        val future = WorkManager.getInstance(context).getWorkInfosByTag(MaterialDownloadBridge.namespaceTag(namespace))
        future.addListener({
            try {
                val outcomes = future.get().sortedByDescending { MaterialDownloadExecution.queuedAt(it.tags) }
                    .mapNotNull { info ->
                        val data = if (info.state.isFinished) info.outputData else info.progress
                        val id = data.getString("id") ?: info.tags.firstOrNull { it.startsWith("material-id-") }
                            ?.removePrefix("material-id-") ?: return@mapNotNull null
                        id to MaterialDownloadNotificationPolicy.Outcome(info.state.name.lowercase(),
                            data.getString("failure_code") ?: "")
                    }.distinctBy { it.first }.toMap()
                // Re-read on the main thread: a concurrent settle may have posted already.
                val pending = mutableListOf<MaterialDownloadNotificationPolicy.Batch>()
                for (batch in MaterialDownloadNotificationPolicy.Batch.listFromJson(prefs.getString(namespace, null))) {
                    val settled = MaterialDownloadNotificationPolicy.settle(batch, outcomes)
                    if (settled == null) pending.add(batch) else postBatch(context, namespace, batch, settled.failure)
                }
                prefs.edit().putString(namespace, MaterialDownloadNotificationPolicy.Batch.listToJson(pending)).commit()
            } catch (error: Exception) { log(namespace, "batch_settle_failed", error) }
        }, ContextCompat.getMainExecutor(context))
    }

    private fun postBatch(
        context: Context,
        namespace: String,
        batch: MaterialDownloadNotificationPolicy.Batch,
        failure: MaterialDownloadNotificationPolicy.Failure?,
    ) {
        val manager = context.getSystemService(NotificationManager::class.java)
        val id = MaterialDownloadSpec.notificationId("failures/$namespace/${batch.key}")
        if (failure == null) {
            // A retry that saved everything retires the discipline's old notice.
            manager.cancel(id)
            log(namespace, "batch_succeeded", batchId = batch.id)
            return
        }
        if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) {
            log(namespace, "batch_failure_notification_disabled", batchId = batch.id)
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) manager.createNotificationChannel(
            NotificationChannel(FAILURE_CHANNEL, "Arquivos não baixados", NotificationManager.IMPORTANCE_DEFAULT))
        val open = Intent(context, MainActivity::class.java).setAction(ACTION_OPEN_FAILURES)
            .putExtra("namespace", namespace).putExtra("course_id", batch.courseId)
            .putExtra("open_token", batch.id)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        val notification = NotificationCompat.Builder(context, FAILURE_CHANNEL)
            .setSmallIcon(context.applicationInfo.icon)
            .setContentTitle(failure.title).setContentText(failure.text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(failure.text))
            .setCategory(NotificationCompat.CATEGORY_ERROR).setAutoCancel(true)
            .setContentIntent(PendingIntent.getActivity(context, id, open,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
            .build()
        try {
            manager.notify(id, notification)
            log(namespace, "batch_failure_posted", batchId = batch.id)
        } catch (error: SecurityException) {
            log(namespace, "notification_denied", error, batch.id)
        }
    }

    /** Hands a tapped failure notice to Flutter through the app event stream. */
    fun opened(context: Context, intent: Intent?) {
        if (intent?.action != ACTION_OPEN_FAILURES) return
        val namespace = intent.getStringExtra("namespace") ?: return
        val course = intent.getStringExtra("course_id") ?: ""
        val token = intent.getStringExtra("open_token") ?: ""
        if (!Regex("^[0-9a-f]{24}$").matches(namespace) || course.length > 128 || token.length > 128) return
        val prefs = context.getSharedPreferences(FirstCheckpointBridge.INDEX, 0)
        // Activity recreation redelivers the same intent: open once per notice.
        if (token.isNotEmpty() && prefs.getString("material_last_open", "") == token) return
        prefs.edit().putString("material_last_open", token)
            .putString("material_open_namespace", namespace).putString("material_open_course", course)
            .putBoolean("material_open_pending", true)
            .putLong(CheckpointDeliveryEvents.MATERIAL_OPEN_REVISION,
                prefs.getLong(CheckpointDeliveryEvents.MATERIAL_OPEN_REVISION, 0) + 1)
            .commit()
    }

    private fun builder(context: Context): NotificationCompat.Builder {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.getSystemService(NotificationManager::class.java)
            .createNotificationChannel(NotificationChannel(CHANNEL,"Downloads de materiais",NotificationManager.IMPORTANCE_LOW))
        return NotificationCompat.Builder(context,CHANNEL).setSmallIcon(context.applicationInfo.icon)
            .setOngoing(true).setOnlyAlertOnce(true).setSilent(true)
    }
    private fun log(namespace: String, stage: String, error: Throwable? = null, batchId: String? = null) {
        Log.i("MaterialDownload",JSONObject().put("event","material_download_notification")
            .put("stage",stage).put("namespace",namespace).put("notification_id",id(namespace))
            .put("batch_id",batchId)
            .put("error_type",error?.javaClass?.simpleName).toString())
    }
}
