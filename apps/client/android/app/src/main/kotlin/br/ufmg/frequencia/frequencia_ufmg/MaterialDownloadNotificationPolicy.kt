package br.ufmg.frequencia.frequencia_ufmg

import org.json.JSONArray
import org.json.JSONObject

/** One visible queue, not one notification lifetime per file. */
object MaterialDownloadNotificationPolicy {
    data class Item(val id: String, val name: String, val state: String)
    data class View(val title: String, val text: String, val remaining: Int, val activeId: String?)
    fun view(items: List<Item>, preparing: Int): View? {
        val pending = items.filter { it.state in PENDING }
        if (pending.isEmpty() && preparing == 0) return null
        val current = pending.firstOrNull { it.state == "running" }
        val text = when {
            current != null -> current.name
            preparing > 0 -> "Preparando arquivos…"
            else -> "Aguardando download"
        }
        return View("Baixando materiais", text, pending.size, current?.id)
    }

    /**
     * A user-started batch, kept until every file it queued has finished.
     * [failed] counts materials that never reached the queue (preparation),
     * classified by the client as [reason]; [files] are the queued file ids.
     */
    data class Batch(
        val id: String,
        val label: String,
        val courseId: String,
        val failed: Int,
        val reason: String,
        val files: List<String>,
    ) {
        /** One failure notification per discipline: a new batch replaces the last. */
        val key: String get() = courseId.ifEmpty { label }
        fun toJson(): JSONObject = JSONObject().put("id", id).put("label", label)
            .put("course_id", courseId).put("failed", failed).put("reason", reason)
            .put("files", JSONArray(files))
        companion object {
            fun fromJson(json: JSONObject): Batch {
                val files = json.optJSONArray("files") ?: JSONArray()
                return Batch(json.getString("id"), json.getString("label"), json.optString("course_id"),
                    json.optInt("failed"), json.optString("reason"), (0 until files.length()).map(files::getString))
            }
            fun listFromJson(raw: String?): List<Batch> = try {
                val rows = JSONArray(raw ?: "[]")
                (0 until rows.length()).map { fromJson(rows.getJSONObject(it)) }
            } catch (_: Exception) { emptyList() }
            fun listToJson(batches: List<Batch>): String = JSONArray(batches.map { it.toJson() }).toString()
        }
    }

    /** Latest known WorkManager state of one queued file. */
    data class Outcome(val state: String, val failureCode: String)
    data class Failure(val title: String, val text: String)
    /** A settled batch; [failure] is null when every file was saved. */
    data class Settled(val failure: Failure?)

    /** Same classes as the client's `failureReasonForCode`. */
    fun reason(code: String): String = when (code) {
        "unavailable", "timeout", "ufmgUnavailable", "credentialsUnavailable", "io_failure", "incomplete_body",
        "SocketException", "ClientException", "TimeoutException", "network-request-failed" -> "network"
        "moodleAuthorizationRequired", "ufmgReauthenticationRequired", "ufmgCredentialsInvalid",
        "upstream_401", "upstream_403" -> "authentication"
        "notSynced", "no_files", "upstream_404", "upstream_410" -> "absent"
        else -> "other"
    }

    /** What the user should do first: reconnect, then wait for a connection. */
    fun dominant(reasons: Collection<String>): String = when {
        "authentication" in reasons -> "authentication"
        "network" in reasons -> "network"
        reasons.isNotEmpty() && reasons.all { it == "absent" } -> "absent"
        else -> "other"
    }

    private fun failed(outcome: Outcome): Boolean = when (outcome.state) {
        "failed" -> true
        "succeeded" -> outcome.failureCode.isNotEmpty() && outcome.failureCode != "cancelled"
        else -> false
    }

    /**
     * Null while any queued file can still run. A file whose work was pruned
     * (unknown) is not counted as failed: it is no longer actionable here.
     */
    fun settle(batch: Batch, outcomes: Map<String, Outcome>): Settled? {
        val known = batch.files.mapNotNull { outcomes[it] }
        if (known.any { it.state in PENDING }) return null
        val reasons = known.filter(::failed).map { reason(it.failureCode) } +
            List(batch.failed) { batch.reason.ifEmpty { "other" } }
        if (reasons.isEmpty()) return Settled(null)
        return Settled(failure(reasons.size, batch.label, dominant(reasons)))
    }

    fun failure(count: Int, label: String, reason: String): Failure {
        val title = if (count == 1) "1 arquivo não baixado" else "$count arquivos não baixados"
        val next = when (reason) {
            "network" -> "Sem conexão. Toque para tentar de novo."
            "authentication" -> "Reconecte a conta UFMG. Toque para abrir."
            "absent" -> if (count == 1) "Não está mais no Moodle." else "Não estão mais no Moodle."
            else -> "Toque para tentar de novo."
        }
        return Failure(title, "$label · $next")
    }

    private val PENDING = setOf("running", "enqueued", "blocked")
}
