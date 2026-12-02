package com.example.scroll

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.graphics.Color
import android.graphics.Paint
import android.net.Uri
import android.os.Build
import android.view.View
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetProvider
import org.json.JSONArray
import org.json.JSONObject

class ShoppingListWidget : HomeWidgetProvider() {
  override fun onUpdate(
          context: Context,
          appWidgetManager: AppWidgetManager,
          appWidgetIds: IntArray,
          widgetData: SharedPreferences
  ) {
    render(context, appWidgetManager, appWidgetIds)
  }

  companion object {
    private const val PREFS = "HomeWidgetPreferences"

    /** Re-renders every widget instance from the current widget data. */
    fun updateAll(context: Context) {
      val appWidgetManager = AppWidgetManager.getInstance(context)
      val ids = appWidgetManager.getAppWidgetIds(ComponentName(context, ShoppingListWidget::class.java))
      render(context, appWidgetManager, ids)
    }

    private fun render(context: Context, appWidgetManager: AppWidgetManager, appWidgetIds: IntArray) {
      val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
      appWidgetIds.forEach { widgetId ->
        val views = buildViews(context, prefs, widgetId)
        appWidgetManager.updateAppWidget(widgetId, views)
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
          appWidgetManager.notifyAppWidgetViewDataChanged(widgetId, R.id.widget_list_view)
        }
      }
    }

    private fun buildViews(context: Context, prefs: SharedPreferences, widgetId: Int): RemoteViews {
      val views = RemoteViews(context.packageName, R.layout.widget_layout)

      val activeListName = prefs.getString("active_list_name", "Shopping List")
      views.setTextViewText(R.id.widget_title_text, "$activeListName ▼")

      val selectListIntent =
              Intent(context, ListSelectActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
              }
      views.setOnClickPendingIntent(
              R.id.widget_title_text,
              PendingIntent.getActivity(
                      context,
                      widgetId,
                      selectListIntent,
                      PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
              )
      )

      views.setOnClickPendingIntent(
              R.id.widget_add_button,
              PendingIntent.getActivity(
                      context,
                      widgetId,
                      Intent(context, QuickAddActivity::class.java),
                      PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
              )
      )

      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        // Items are embedded in the RemoteViews. A legacy (service backed)
        // adapter makes the system send "deferred" updates, which some
        // launchers never apply, leaving the title stale.
        val listId = prefs.getString("active_list_id", null)
        val builder = RemoteViews.RemoteCollectionItems.Builder().setHasStableIds(true).setViewTypeCount(1)
        readItems(prefs).forEach { item ->
          builder.addItem(item.optString("id").hashCode().toLong(), buildItemViews(context, item, listId))
        }
        views.setRemoteAdapter(R.id.widget_list_view, builder.build())
      } else {
        val intent =
                Intent(context, WidgetService::class.java).apply {
                  putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, widgetId)
                  data = Uri.parse(toUri(Intent.URI_INTENT_SCHEME))
                }
        @Suppress("DEPRECATION") views.setRemoteAdapter(R.id.widget_list_view, intent)
      }

      views.setPendingIntentTemplate(
              R.id.widget_list_view,
              PendingIntent.getBroadcast(
                      context,
                      0,
                      Intent(context, WidgetActionReceiver::class.java),
                      PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
              )
      )
      return views
    }

    fun readItems(prefs: SharedPreferences): List<JSONObject> {
      val result = ArrayList<JSONObject>()
      try {
        val jsonArray = JSONArray(prefs.getString("list_data_json", "[]"))
        for (i in 0 until jsonArray.length()) result.add(jsonArray.getJSONObject(i))
      } catch (e: Exception) {
        e.printStackTrace()
      }
      return result
    }

    fun buildItemViews(context: Context, item: JSONObject, listId: String?): RemoteViews {
      val views = RemoteViews(context.packageName, R.layout.widget_list_item)
      val id = item.optString("id", "")
      val name = item.optString("name", "Error")
      val isBought = item.optBoolean("isBought", false)

      views.setTextViewText(R.id.widget_item_text, name)

      if (id == "empty") {
        views.setViewVisibility(R.id.widget_item_checkbox, View.GONE)
        views.setTextColor(R.id.widget_item_text, Color.parseColor("#757575"))
        views.setInt(R.id.widget_item_text, "setPaintFlags", Paint.ANTI_ALIAS_FLAG)
        return views
      }

      views.setViewVisibility(R.id.widget_item_checkbox, View.VISIBLE)
      if (isBought) {
        views.setImageViewResource(R.id.widget_item_checkbox, R.drawable.widget_cb_checked)
        views.setTextColor(R.id.widget_item_text, Color.parseColor("#9E9E9E"))
        views.setInt(
                R.id.widget_item_text,
                "setPaintFlags",
                Paint.STRIKE_THRU_TEXT_FLAG or Paint.ANTI_ALIAS_FLAG
        )
      } else {
        views.setImageViewResource(R.id.widget_item_checkbox, R.drawable.widget_cb_unchecked)
        views.setTextColor(R.id.widget_item_text, Color.parseColor("#000000"))
        views.setInt(R.id.widget_item_text, "setPaintFlags", Paint.ANTI_ALIAS_FLAG)
      }

      fun actionIntent(action: String, extra: Uri.Builder.() -> Unit = {}) =
              Intent().apply {
                data =
                        Uri.Builder()
                                .scheme("scrollapp")
                                .authority(action)
                                .appendQueryParameter("id", id)
                                .apply(extra)
                                .apply { listId?.let { appendQueryParameter("listId", it) } }
                                .build()
              }

      views.setOnClickFillInIntent(R.id.widget_item_checkbox, actionIntent("toggle"))
      views.setOnClickFillInIntent(
              R.id.widget_item_row,
              actionIntent("edit") { appendQueryParameter("name", name) }
      )
      return views
    }
  }
}
