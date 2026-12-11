package com.parmscript.trickle

import android.content.SharedPreferences
import androidx.core.content.edit

/** Accessed on the activity's main thread. Preferences survive activity and engine recreation. */
internal class IncomingShareInbox(private val preferences: SharedPreferences) {
    fun enqueue(text: String) {
        val tail = preferences.getLong("tail", 0)
        preferences.edit {
            putString("item.$tail", text)
            putLong("tail", tail + 1)
        }
    }

    fun takeNext(): String? {
        val head = preferences.getLong("head", 0)
        val text = preferences.getString("item.$head", null) ?: return null
        preferences.edit {
            if (head + 1 == preferences.getLong("tail", 0)) {
                clear()
            } else {
                remove("item.$head")
                putLong("head", head + 1)
            }
        }
        return text
    }
}
