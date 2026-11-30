package com.example.scroll

import android.content.Context
import android.content.Intent
import android.widget.RemoteViews
import android.widget.RemoteViewsService
import org.json.JSONObject

/** List adapter for Android < 12. Newer versions embed the items directly. */
class WidgetService : RemoteViewsService() {
  override fun onGetViewFactory(intent: Intent): RemoteViewsFactory {
    return WidgetDataProvider(this.applicationContext)
  }
}

class WidgetDataProvider(private val context: Context) : RemoteViewsService.RemoteViewsFactory {
  private var itemsList: List<JSONObject> = emptyList()
  private var listId: String? = null

  override fun onCreate() {}

  override fun onDataSetChanged() {
    val prefs = context.getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)
    listId = prefs.getString("active_list_id", null)
    itemsList = ShoppingListWidget.readItems(prefs)
  }

  override fun onDestroy() {
    itemsList = emptyList()
  }

  override fun getCount(): Int = itemsList.size

  override fun getViewAt(position: Int): RemoteViews {
    if (position >= itemsList.size) {
      return RemoteViews(context.packageName, R.layout.widget_list_item)
    }
    return ShoppingListWidget.buildItemViews(context, itemsList[position], listId)
  }

  override fun getLoadingView(): RemoteViews? = null
  override fun getViewTypeCount(): Int = 1
  override fun getItemId(position: Int): Long =
          itemsList.getOrNull(position)?.optString("id")?.hashCode()?.toLong() ?: position.toLong()
  override fun hasStableIds(): Boolean = true
}
