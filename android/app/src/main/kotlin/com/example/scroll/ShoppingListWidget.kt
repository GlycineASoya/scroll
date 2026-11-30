package com.example.scroll

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetProvider

class ShoppingListWidget : HomeWidgetProvider() {
  override fun onUpdate(
          context: Context,
          appWidgetManager: AppWidgetManager,
          appWidgetIds: IntArray,
          widgetData: SharedPreferences
  ) {
    val prefs = context.getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)

    appWidgetIds.forEach { widgetId ->
      val views = RemoteViews(context.packageName, R.layout.widget_layout)

      val activeListName = prefs.getString("active_list_name", "Shopping List")
      views.setTextViewText(R.id.widget_title_text, "$activeListName ▼")

      val selectListIntent =
              Intent(context, ListSelectActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
              }
      val pendingSelectIntent =
              PendingIntent.getActivity(
                      context,
                      widgetId,
                      selectListIntent,
                      PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
              )
      views.setOnClickPendingIntent(R.id.widget_title_text, pendingSelectIntent)

      val intent =
              Intent(context, WidgetService::class.java).apply {
                putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, widgetId)
                data = Uri.parse(toUri(Intent.URI_INTENT_SCHEME))
              }
      views.setRemoteAdapter(R.id.widget_list_view, intent)

      val backgroundIntent = Intent(context, WidgetActionReceiver::class.java)
      val pendingIntentTemplate =
              android.app.PendingIntent.getBroadcast(
                      context,
                      0,
                      backgroundIntent,
                      android.app.PendingIntent.FLAG_UPDATE_CURRENT or
                              android.app.PendingIntent.FLAG_MUTABLE
              )
      views.setPendingIntentTemplate(R.id.widget_list_view, pendingIntentTemplate)

      val addIntent = Intent(context, QuickAddActivity::class.java)
      val pendingAddIntent =
              PendingIntent.getActivity(
                      context,
                      widgetId,
                      addIntent,
                      PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
              )
      views.setOnClickPendingIntent(R.id.widget_add_button, pendingAddIntent)

      appWidgetManager.updateAppWidget(widgetId, views)
      appWidgetManager.notifyAppWidgetViewDataChanged(widgetId, R.id.widget_list_view)
    }
  }
}
