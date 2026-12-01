package br.ufmg.frequencia.frequencia_ufmg

import org.junit.Assert.*
import org.junit.Test

class MaterialDownloadNotificationPolicyTest {
    private fun file(id: String, state: String) = MaterialDownloadNotificationPolicy.Item(id,"Arquivo $id.pdf",state)
    @Test fun `one queue stays visible between consecutive files`() {
        val first=MaterialDownloadNotificationPolicy.view(listOf(file("a","running"),file("b","blocked")),0)!!
        val between=MaterialDownloadNotificationPolicy.view(listOf(file("a","succeeded"),file("b","enqueued")),0)!!
        val second=MaterialDownloadNotificationPolicy.view(listOf(file("a","succeeded"),file("b","running")),0)!!
        assertEquals("Baixando materiais",first.title);assertEquals(first.title,between.title);assertEquals(first.title,second.title)
        assertEquals(2,first.remaining);assertEquals(1,between.remaining);assertEquals("b",second.activeId)
        assertNull(MaterialDownloadNotificationPolicy.view(listOf(file("a","succeeded"),file("b","succeeded")),0))
    }
    @Test fun `preparation and download share a continuous queue lifetime`() {
        assertNotNull(MaterialDownloadNotificationPolicy.view(emptyList(),5))
        assertEquals("Preparando arquivos…",MaterialDownloadNotificationPolicy.view(emptyList(),5)!!.text)
        assertNotNull(MaterialDownloadNotificationPolicy.view(listOf(file("a","succeeded")),3))
        assertEquals("Arquivo b.pdf",MaterialDownloadNotificationPolicy.view(listOf(file("b","running")),3)!!.text)
        assertNull(MaterialDownloadNotificationPolicy.view(emptyList(),0))
    }
    @Test fun `retry and offline wait remain visible without success claims`() {
        val view=MaterialDownloadNotificationPolicy.view(listOf(file("a","enqueued")),0)!!
        assertNull(view.activeId);assertEquals("Aguardando download",view.text)
        assertEquals(1,view.remaining)
    }
    @Test fun `failure and cancellation do not hide remaining work or leave an orphan notification`() {
        assertNotNull(MaterialDownloadNotificationPolicy.view(listOf(file("a","failed"),file("b","blocked")),0))
        assertNull(MaterialDownloadNotificationPolicy.view(listOf(file("a","cancelled"),file("b","failed")),0))
    }
    @Test fun `queue identities do not change between preparation and file workers`() {
        val namespace="a".repeat(24)
        val a=MaterialDownloadSpec("a","A.pdf","https://virtual.ufmg.br/a",10,"application/pdf",namespace)
        val b=MaterialDownloadSpec("b","B.pdf","https://virtual.ufmg.br/b",20,"application/pdf",namespace)
        assertEquals(a.notificationId,b.notificationId)
        assertEquals(MaterialDownloadSpec.notificationId(namespace),a.notificationId)
        assertNotEquals(MaterialDownloadSpec.notificationId(namespace),MaterialDownloadSpec.notificationId("b".repeat(24)))
    }
    private fun batch(failed: Int = 0, reason: String = "", files: List<String> = emptyList(), course: String = "course-1") =
        MaterialDownloadNotificationPolicy.Batch("batch-1","ANALISE DE CIRCUITOS ELETRICOS II",course,failed,reason,files)
    private fun outcome(state: String, code: String = "") = MaterialDownloadNotificationPolicy.Outcome(state, code)
    @Test fun `an offline batch that never reached the queue settles at once as one notice`() {
        val settled=MaterialDownloadNotificationPolicy.settle(batch(failed=29,reason="network"),emptyMap())!!
        assertEquals("29 arquivos não baixados",settled.failure!!.title)
        assertEquals("ANALISE DE CIRCUITOS ELETRICOS II · Sem conexão. Toque para tentar de novo.",settled.failure.text)
    }
    @Test fun `a batch waits for every queued file, then counts preparation and transfer failures together`() {
        val b=batch(failed=1,reason="other",files=listOf("a","b","c"))
        assertNull(MaterialDownloadNotificationPolicy.settle(b,mapOf("a" to outcome("succeeded"),"b" to outcome("enqueued"))))
        assertNull(MaterialDownloadNotificationPolicy.settle(b,mapOf("a" to outcome("running"))))
        val settled=MaterialDownloadNotificationPolicy.settle(b,mapOf(
            "a" to outcome("succeeded"),"b" to outcome("succeeded","timeout"),"c" to outcome("failed")))!!
        assertEquals("3 arquivos não baixados",settled.failure!!.title)
        assertTrue(settled.failure.text.endsWith("Sem conexão. Toque para tentar de novo."))
    }
    @Test fun `a fully successful or cancelled batch posts nothing`() {
        val b=batch(files=listOf("a","b","c"))
        val settled=MaterialDownloadNotificationPolicy.settle(b,mapOf(
            "a" to outcome("succeeded"),"b" to outcome("succeeded","cancelled"),"c" to outcome("cancelled")))!!
        assertNull(settled.failure)
        // A file whose history was pruned is no longer actionable here.
        assertNull(MaterialDownloadNotificationPolicy.settle(batch(files=listOf("gone")),emptyMap())!!.failure)
    }
    @Test fun `the notice names what to do first`() {
        val auth=MaterialDownloadNotificationPolicy.settle(batch(failed=1,reason="network",files=listOf("a")),
            mapOf("a" to outcome("succeeded","upstream_401")))!!.failure!!
        assertEquals("ANALISE DE CIRCUITOS ELETRICOS II · Reconecte a conta UFMG. Toque para abrir.",auth.text)
        assertEquals("1 arquivo não baixado",MaterialDownloadNotificationPolicy.failure(1,"X","absent").title)
        assertEquals("X · Não está mais no Moodle.",MaterialDownloadNotificationPolicy.failure(1,"X","absent").text)
        assertEquals("X · Não estão mais no Moodle.",MaterialDownloadNotificationPolicy.failure(2,"X","absent").text)
        assertEquals("X · Toque para tentar de novo.",MaterialDownloadNotificationPolicy.failure(2,"X","other").text)
        assertEquals("other",MaterialDownloadNotificationPolicy.dominant(listOf("absent","other")))
        assertEquals("other",MaterialDownloadNotificationPolicy.dominant(emptyList()))
        // A preparation failure without a reason reads as a plain retry.
        assertEquals("ANALISE DE CIRCUITOS ELETRICOS II · Toque para tentar de novo.",
            MaterialDownloadNotificationPolicy.settle(batch(failed=1),emptyMap())!!.failure!!.text)
        for ((code,reason) in listOf("io_failure" to "network","credentialsUnavailable" to "network","ufmgCredentialsInvalid" to "authentication",
            "upstream_410" to "absent","body_too_large" to "other")) assertEquals(reason,MaterialDownloadNotificationPolicy.reason(code))
    }
    @Test fun `batches survive process death and one discipline keeps one notice`() {
        val b=batch(failed=2,reason="network",files=listOf("a","b"))
        val restored=MaterialDownloadNotificationPolicy.Batch.listFromJson(MaterialDownloadNotificationPolicy.Batch.listToJson(listOf(b)))
        assertEquals(listOf(b),restored)
        assertEquals(emptyList<MaterialDownloadNotificationPolicy.Batch>(),MaterialDownloadNotificationPolicy.Batch.listFromJson("not json"))
        assertEquals(emptyList<MaterialDownloadNotificationPolicy.Batch>(),MaterialDownloadNotificationPolicy.Batch.listFromJson(null))
        assertEquals("course-1",b.key)
        assertEquals("ANALISE DE CIRCUITOS ELETRICOS II",batch(course="").key)
    }
}
