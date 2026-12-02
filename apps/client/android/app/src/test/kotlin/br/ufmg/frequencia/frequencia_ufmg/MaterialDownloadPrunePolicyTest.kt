package br.ufmg.frequencia.frequencia_ufmg

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MaterialDownloadPrunePolicyTest {
    private val mine = "a".repeat(24)
    private val other = "b".repeat(24)

    @Test
    fun `prunes when only the cleared account or other workers have finished work`() {
        assertTrue(MaterialDownloadBridge.mayPruneAfterClearing(mine, emptyList()))
        assertTrue(
            MaterialDownloadBridge.mayPruneAfterClearing(
                mine,
                listOf(
                    setOf(MaterialDownloadBridge.namespaceTag(mine), "material-id-1"),
                    setOf("checkpoint-worker"),
                ),
            ),
        )
    }

    @Test
    fun `keeps another account's download history`() {
        assertFalse(
            MaterialDownloadBridge.mayPruneAfterClearing(
                mine,
                listOf(
                    setOf(MaterialDownloadBridge.namespaceTag(mine)),
                    setOf(MaterialDownloadBridge.namespaceTag(other), "material-id-2"),
                ),
            ),
        )
    }
}
