package com.parmscript.trickle

import android.content.Context
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [35])
class IncomingShareInboxTest {
    @Test
    fun keepsEveryShareInOrderAcrossRecreation() {
        val app = RuntimeEnvironment.getApplication()
        fun reopen() = IncomingShareInbox(app.getSharedPreferences("incoming-shares", Context.MODE_PRIVATE))

        val writer = reopen()
        writer.enqueue("first")
        writer.enqueue("second")
        assertEquals("first", reopen().takeNext())
        reopen().enqueue("third")
        assertEquals("second", reopen().takeNext())
        assertEquals("third", reopen().takeNext())
        assertNull(reopen().takeNext())
        reopen().enqueue("next batch")
        assertEquals("next batch", reopen().takeNext())
    }
}
