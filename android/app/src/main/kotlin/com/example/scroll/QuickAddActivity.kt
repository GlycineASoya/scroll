package com.example.scroll

import android.app.Activity
import android.app.AlertDialog
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent // <-- ТОТ САМЫЙ ПРОПАВШИЙ ИМПОРТ
import android.net.Uri
import android.os.Bundle
import android.widget.EditText
import android.widget.LinearLayout
import es.antonborri.home_widget.HomeWidgetBackgroundReceiver
import org.json.JSONArray
import org.json.JSONObject

class QuickAddActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val editId = intent.getStringExtra("edit_id")
        val editName = intent.getStringExtra("edit_name")

        val context: Context = this
        val input = EditText(context).apply {
            hint = "What to buy?"
            setText(editName ?: "") 
            setSingleLine(true)
        }
        
        val container = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(60, 20, 60, 0)
            addView(input)
        }

        val dialog = AlertDialog.Builder(context)
            .setTitle(if (editId != null) "Edit" else "Quick add")
            .setView(container)
            .setPositiveButton("Save") { _, _ ->
                val text = input.text.toString().trim()
                if (text.isNotEmpty()) {
                    if (editId != null) {
                        saveEditToWidgetAndPending(context, editId, text)
                    } else {
                        saveItemToWidgetAndPending(context, text) 
                    }
                }
                finishAndRemoveTask()
            }
            .setNegativeButton("Cancel") { _, _ -> finishAndRemoveTask() }
            .setOnCancelListener { finishAndRemoveTask() }
            .create()

        dialog.show()
    }

    private fun saveItemToWidgetAndPending(context: Context, itemName: String) {
        val prefs = context.getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)
        val jsonString = prefs.getString("list_data_json", "[]")
        val updatedArray = JSONArray()
        
        updatedArray.put(JSONObject().apply {
            put("id", "pending_${System.currentTimeMillis()}")
            put("name", itemName)
            put("isBought", false)
        })
        try {
            val oldArray = JSONArray(jsonString)
            for (i in 0 until oldArray.length()) {
                val oldItem = oldArray.getJSONObject(i)
                if (oldItem.optString("id") != "empty") { updatedArray.put(oldItem) }
            }
        } catch (e: Exception) { e.printStackTrace() }

        val pendingString = prefs.getString("pending_adds", "[]")
        val pendingArray = try { JSONArray(pendingString) } catch (e: Exception) { JSONArray() }
        pendingArray.put(itemName)

        prefs.edit()
            .putString("list_data_json", updatedArray.toString())
            .putString("pending_adds", pendingArray.toString())
            .apply()

        refreshWidget(context)
    }

    private fun saveEditToWidgetAndPending(context: Context, id: String, newName: String) {
        val prefs = context.getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)
        
        val jsonString = prefs.getString("list_data_json", "[]")
        val updatedArray = JSONArray()
        try {
            val oldArray = JSONArray(jsonString)
            for (i in 0 until oldArray.length()) {
                val item = oldArray.getJSONObject(i)
                if (item.optString("id") == id) {
                    item.put("name", newName)
                }
                updatedArray.put(item)
            }
        } catch (e: Exception) { e.printStackTrace() }

        val pendingString = prefs.getString("pending_edits", "[]")
        val pendingArray = try { JSONArray(pendingString) } catch (e: Exception) { JSONArray() }
        pendingArray.put(JSONObject().apply {
            put("id", id)
            put("name", newName)
        })

        prefs.edit()
            .putString("list_data_json", updatedArray.toString())
            .putString("pending_edits", pendingArray.toString())
            .apply()

        refreshWidget(context)
    }

    private fun refreshWidget(context: Context) {
        val appWidgetManager = AppWidgetManager.getInstance(context)
        val thisWidget = ComponentName(context, ShoppingListWidget::class.java)
        appWidgetManager.notifyAppWidgetViewDataChanged(appWidgetManager.getAppWidgetIds(thisWidget), R.id.widget_list_view)

        // Intent is imported
        val syncIntent = Intent(context, HomeWidgetBackgroundReceiver::class.java).apply {
            action = "es.antonborri.home_widget.action.BACKGROUND"
            data = Uri.parse("scrollapp://sync_pending")
        }
        context.sendBroadcast(syncIntent)
    }
}