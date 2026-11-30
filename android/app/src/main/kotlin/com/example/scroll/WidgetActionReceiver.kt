// android/app/src/main/kotlin/com/example/scroll/WidgetActionReceiver.kt

package com.example.scroll

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import es.antonborri.home_widget.HomeWidgetBackgroundReceiver

class WidgetActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val uri = intent.data
        if (uri?.host == "toggle") {
            val toggleIntent = Intent(context, HomeWidgetBackgroundReceiver::class.java).apply {
                action = "es.antonborri.home_widget.action.BACKGROUND"
                data = uri
            }
            context.sendBroadcast(toggleIntent)
        } else if (uri?.host == "edit") {
            val editIntent = Intent(context, QuickAddActivity::class.java).apply {
                putExtra("edit_id", uri.getQueryParameter("id"))
                putExtra("edit_name", uri.getQueryParameter("name"))
                putExtra("list_id", uri.getQueryParameter("listId"))
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            context.startActivity(editIntent)
        }
    }
}