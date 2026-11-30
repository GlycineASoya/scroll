package com.example.scroll

import android.app.Activity
import android.app.AlertDialog
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.net.Uri
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.ArrayAdapter
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.RemoteViews
import android.widget.TextView
import android.widget.Toast
import es.antonborri.home_widget.HomeWidgetBackgroundReceiver
import org.json.JSONArray
import org.json.JSONObject

data class ShoppingListEntry(
        val id: String,
        val name: String,
        val isTrashed: Boolean,
        val ownedByMe: Boolean
)

/** List picker opened from the widget title. */
class ListSelectActivity : Activity() {
  private var alertDialog: AlertDialog? = null

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)

    val prefs = getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)
    val activeListId = prefs.getString("active_list_id", null)
    val shoppingLists = mutableListOf<ShoppingListEntry>()

    try {
      val jsonArray = JSONArray(prefs.getString("available_lists", "[]"))
      for (i in 0 until jsonArray.length()) {
        val item = jsonArray.getJSONObject(i)
        if (item.optBoolean("isHidden", false)) continue
        shoppingLists.add(
                ShoppingListEntry(
                        item.getString("id"),
                        item.getString("name"),
                        item.optBoolean("isTrashed", false),
                        item.optBoolean("ownedByMe", true)
                )
        )
      }
    } catch (e: Exception) {
      e.printStackTrace()
    }

    if (shoppingLists.isEmpty()) {
      Toast.makeText(this, "Open the app to create a list", Toast.LENGTH_SHORT).show()
      finishAndRemoveTask()
      return
    }

    val adapter =
            object : ArrayAdapter<ShoppingListEntry>(this, 0, shoppingLists) {
              override fun isEnabled(position: Int): Boolean = !getItem(position)!!.isTrashed

              override fun getView(position: Int, convertView: View?, parent: ViewGroup): View {
                val item = getItem(position)!!
                val isActive = item.id == activeListId
                val layout =
                        LinearLayout(context).apply {
                          orientation = LinearLayout.HORIZONTAL
                          setPadding(48, 36, 48, 36)
                          gravity = Gravity.CENTER_VERTICAL
                          if (isActive) setBackgroundColor(Color.parseColor("#E0F2F1"))
                        }
                val textView =
                        TextView(context).apply {
                          text = if (item.ownedByMe) item.name else "${item.name} (shared)"
                          textSize = 18f
                          layoutParams =
                                  LinearLayout.LayoutParams(
                                          0,
                                          LinearLayout.LayoutParams.WRAP_CONTENT,
                                          1f
                                  )
                          when {
                            item.isTrashed -> {
                              setTextColor(Color.GRAY)
                              paintFlags = paintFlags or Paint.STRIKE_THRU_TEXT_FLAG
                            }
                            isActive -> {
                              setTextColor(Color.parseColor("#00796B"))
                              setTypeface(typeface, Typeface.BOLD)
                            }
                            else -> setTextColor(Color.BLACK)
                          }
                        }
                val actionIcon =
                        ImageView(context).apply {
                          layoutParams =
                                  LinearLayout.LayoutParams(
                                                  LinearLayout.LayoutParams.WRAP_CONTENT,
                                                  LinearLayout.LayoutParams.WRAP_CONTENT
                                          )
                                          .apply { setMargins(32, 0, 0, 0) }
                          when {
                            item.isTrashed -> {
                              setImageResource(android.R.drawable.ic_menu_revert)
                              setColorFilter(Color.parseColor("#4CAF50"))
                            }
                            !item.ownedByMe -> {
                              setImageResource(android.R.drawable.ic_menu_close_clear_cancel)
                              setColorFilter(Color.parseColor("#D32F2F"))
                            }
                            else -> {
                              setImageResource(android.R.drawable.ic_menu_delete)
                              setColorFilter(Color.parseColor("#D32F2F"))
                            }
                          }
                        }

                actionIcon.setOnClickListener {
                  val (host, message) =
                          when {
                            item.isTrashed -> "restore_list" to "Restoring list..."
                            !item.ownedByMe -> "unsubscribe_list" to "Unsubscribing..."
                            else -> "trash_list" to "Moving to Trash..."
                          }
                  sendToDart("scrollapp://$host?id=${Uri.encode(item.id)}")
                  Toast.makeText(applicationContext, message, Toast.LENGTH_SHORT).show()
                  alertDialog?.dismiss()
                  finishAndRemoveTask()
                }
                layout.addView(textView)
                layout.addView(actionIcon)
                return layout
              }
            }

    alertDialog =
            AlertDialog.Builder(this, android.R.style.Theme_DeviceDefault_Light_Dialog_Alert)
                    .setTitle("Select list")
                    .setAdapter(adapter) { _, which ->
                      val selected = shoppingLists[which]
                      if (selected.isTrashed) return@setAdapter
                      if (selected.id != activeListId) switchTo(selected)
                      alertDialog?.dismiss()
                      finishAndRemoveTask()
                    }
                    .setOnCancelListener { finishAndRemoveTask() }
                    .show()
  }

  /** Shows the new list immediately; Dart fills in the items right after. */
  private fun switchTo(list: ShoppingListEntry) {
    val placeholder =
            JSONArray().put(
                    JSONObject().apply {
                      put("id", "empty")
                      put("name", "Loading...")
                      put("isBought", false)
                    }
            )
    getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)
            .edit()
            .putString("active_list_id", list.id)
            .putString("active_list_name", list.name)
            .putString("list_data_json", placeholder.toString())
            .commit()

    val appWidgetManager = AppWidgetManager.getInstance(applicationContext)
    val appWidgetIds =
            appWidgetManager.getAppWidgetIds(
                    ComponentName(applicationContext, ShoppingListWidget::class.java)
            )
    // Partial update: a full updateAppWidget with these views would drop the
    // list adapter and all click handlers.
    val views = RemoteViews(packageName, R.layout.widget_layout)
    views.setTextViewText(R.id.widget_title_text, "${list.name} ▼")
    appWidgetManager.partiallyUpdateAppWidget(appWidgetIds, views)
    appWidgetManager.notifyAppWidgetViewDataChanged(appWidgetIds, R.id.widget_list_view)

    sendToDart("scrollapp://switch_list?id=${Uri.encode(list.id)}")
  }

  private fun sendToDart(uri: String) {
    val intent =
            Intent(applicationContext, HomeWidgetBackgroundReceiver::class.java).apply {
              action = "es.antonborri.home_widget.action.BACKGROUND"
              data = Uri.parse(uri)
            }
    applicationContext.sendBroadcast(intent)
  }
}
