package br.ufmg.frequencia.frequencia_ufmg

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.work.*
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Periodic check for newly published class offers; the check itself is Dart. */
object ClassOffersWatch {
    const val CHANNEL = "br.ufmg.frequencia/class_offers"
    const val ACCOUNT = "account_id"
    private const val WORK = "class_offers_watch"
    private const val NOTIFICATIONS = "class_offers"
    private const val ACTION_OPEN = "br.ufmg.frequencia.frequencia_ufmg.OPEN_CLASS_OFFERS"
    private const val OPEN_TOKEN = "open_token"

    private fun state(context: Context) = context.getSharedPreferences(NOTIFICATIONS, 0)

    /** Remembers a tapped notification until the signed-in app asks for it. */
    fun opened(context: Context, intent: Intent?) {
        if (intent?.action != ACTION_OPEN) return
        val account = intent.getStringExtra(ACCOUNT) ?: return
        val token = intent.getStringExtra(OPEN_TOKEN) ?: return
        // Activity recreation redelivers the same intent: open once per notice.
        if (state(context).getString(OPEN_TOKEN, "") == token) return
        state(context).edit().putString(OPEN_TOKEN, token).putString(ACCOUNT, account).apply()
    }

    /** Handles the calls shared by the app and the background engine. */
    fun handle(context: Context, call: MethodCall, result: MethodChannel.Result): Boolean {
        if (call.method == "takeOpen") {
            val requested = state(context).getString(ACCOUNT, null)
            val matches = requested != null && requested == call.argument<String>("userId")
            if (matches) state(context).edit().remove(ACCOUNT).apply()
            result.success(matches)
            return true
        }
        if (call.method != "configure") return false
        val account = call.argument<String>("userId")
        val enabled = call.argument<Boolean>("enabled")
        if (account.isNullOrEmpty() || enabled == null) {
            result.error("invalid_arguments", null, null)
            return true
        }
        try {
            val manager = WorkManager.getInstance(context)
            if (enabled) {
                manager.enqueueUniquePeriodicWork(
                    WORK, ExistingPeriodicWorkPolicy.UPDATE,
                    PeriodicWorkRequestBuilder<ClassOffersWorker>(12, TimeUnit.HOURS)
                        .setInputData(workDataOf(ACCOUNT to account))
                        .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                        .setInitialDelay(15, TimeUnit.MINUTES)
                        .build(),
                )
            } else {
                manager.cancelUniqueWork(WORK)
            }
            result.success(null)
        } catch (error: Exception) {
            result.error("schedule_failed", error.javaClass.simpleName, null)
        }
        return true
    }

    /** Returns false when Android does not let the app notify. */
    fun notify(context: Context, account: String, title: String, body: String): Boolean {
        val manager = NotificationManagerCompat.from(context)
        if (!manager.areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT >= 26) {
            val system = context.getSystemService(NotificationManager::class.java)
            system.createNotificationChannel(
                NotificationChannel(NOTIFICATIONS, "Oferta de turmas", NotificationManager.IMPORTANCE_DEFAULT),
            )
            // Posting to a blocked channel fails silently.
            if (system.getNotificationChannel(NOTIFICATIONS)?.importance == NotificationManager.IMPORTANCE_NONE) return false
        }
        val open = Intent(context, MainActivity::class.java)
            .setAction(ACTION_OPEN)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra(ACCOUNT, account)
            .putExtra(OPEN_TOKEN, java.util.UUID.randomUUID().toString())
        val builder = NotificationCompat.Builder(context, NOTIFICATIONS)
            .setSmallIcon(context.applicationInfo.icon)
            .setContentTitle(title)
            .setContentText(body.lineSequence().first())
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setAutoCancel(true)
        builder.setContentIntent(
            PendingIntent.getActivity(context, title.hashCode(), open, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT),
        )
        return try {
            manager.notify(title.hashCode(), builder.build())
            true
        } catch (_: SecurityException) {
            false
        }
    }
}

/** Starts a headless Flutter engine so the check reuses the app's own login and data code. */
class ClassOffersWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result {
        val account = inputData.getString(ClassOffersWatch.ACCOUNT) ?: return Result.success()
        val main = Handler(Looper.getMainLooper())
        val finished = CountDownLatch(1)
        var engine: FlutterEngine? = null
        main.post {
            try {
                val loader = FlutterInjector.instance().flutterLoader()
                loader.startInitialization(applicationContext)
                loader.ensureInitializationComplete(applicationContext, null)
                val started = FlutterEngine(applicationContext)
                engine = started
                MethodChannel(started.dartExecutor.binaryMessenger, ClassOffersWatch.CHANNEL)
                    .setMethodCallHandler { call, result ->
                        when (call.method) {
                            "begin" -> result.success(account)
                            "notify" -> {
                                val posted = ClassOffersWatch.notify(
                                    applicationContext,
                                    account,
                                    call.argument<String>("title").orEmpty(),
                                    call.argument<String>("body").orEmpty(),
                                )
                                // An error keeps the news pending until notifications are allowed.
                                if (posted) result.success(null) else result.error("notifications_blocked", null, null)
                            }
                            "done" -> {
                                result.success(null)
                                finished.countDown()
                            }
                            else -> if (!ClassOffersWatch.handle(applicationContext, call, result)) result.notImplemented()
                        }
                    }
                started.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "classOffersBackground"),
                )
            } catch (error: Exception) {
                Log.w(TAG, "class_offers_engine_failed cause=${error.javaClass.simpleName}")
                finished.countDown()
            }
        }
        // A silent login plus one slow call per followed map can take over five
        // minutes; WorkManager stops a worker at ten.
        val completed = try {
            finished.await(8, TimeUnit.MINUTES)
        } catch (_: InterruptedException) {
            false
        }
        if (!completed) Log.w(TAG, "class_offers_check_unfinished")
        main.post { engine?.destroy() }
        return Result.success()
    }

    private companion object {
        const val TAG = "ClassOffers"
    }
}
