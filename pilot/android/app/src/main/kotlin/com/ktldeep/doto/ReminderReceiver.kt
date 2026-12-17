package com.ktldeep.doto

import android.Manifest
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.util.Log
import org.json.JSONObject
import java.util.concurrent.Executors

class ReminderReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Reminders.ACTION_FIRE) return
        val uri = intent.data ?: return
        val id = uri.lastPathSegment ?: return
        if (!Reminders.validId(id) || uri != Reminders.uriFor(id)) return
        dispatch(context) { deliver(id) }
    }
}

class ReminderBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val boot = intent.action == Intent.ACTION_BOOT_COMPLETED
        if (!boot && intent.action != Intent.ACTION_MY_PACKAGE_REPLACED &&
            !(Build.VERSION.SDK_INT >= 31 && intent.action ==
                AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED)
        ) return
        dispatch(context) { restore(boot) }
    }
}

private fun BroadcastReceiver.dispatch(context: Context, work: Reminders.() -> Unit) {
    val pending = goAsync()
    val app = context.applicationContext
    Reminders.worker.execute {
        try {
            Reminders(app).work()
        } catch (e: Exception) {
            Log.e("DoToReminders", "Reminder operation failed", e)
        } finally {
            pending.finish()
        }
    }
}

internal class Reminders(private val context: Context) {
    companion object {
        const val CHANNEL_ID = "doto_task_reminders_v1"
        const val ACTION_FIRE = "com.ktldeep.doto.action.REMINDER"
        private const val NOTIFICATION_ID = 1
        private const val MAX_LATENESS_MS = 60L * 60L * 1000L
        // Serialize schedule, cancel, recovery and delivery inside the app process.
        val worker = Executors.newSingleThreadExecutor()

        fun validId(id: String): Boolean = id.isNotBlank() && id.length <= 256 &&
            id.none { it.isISOControl() } &&
            id.toByteArray(Charsets.UTF_8).toString(Charsets.UTF_8) == id

        fun validateId(id: String) {
            require(validId(id)) { "Invalid task id" }
        }

        fun uriFor(id: String): Uri = Uri.Builder()
            .scheme("doto")
            .authority("reminder")
            .appendPath(id)
            .build()
    }

    private val alarms = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
    private val notifications = context.getSystemService(Context.NOTIFICATION_SERVICE)
        as NotificationManager
    private val prefs = context.getSharedPreferences("doto_reminders_v1", Context.MODE_PRIVATE)

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= 26) {
            notifications.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "Task reminders",
                    NotificationManager.IMPORTANCE_DEFAULT
                )
            )
        }
    }

    private fun notificationsAllowed(): Boolean {
        ensureChannel()
        if (Build.VERSION.SDK_INT >= 33 &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED
        ) return false
        if (Build.VERSION.SDK_INT >= 24 && !notifications.areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT >= 26) {
            val channel = notifications.getNotificationChannel(CHANNEL_ID) ?: return false
            if (channel.importance == NotificationManager.IMPORTANCE_NONE) return false
        }
        return true
    }

    private fun exactAllowed(): Boolean =
        Build.VERSION.SDK_INT < 31 || alarms.canScheduleExactAlarms()

    fun permissions(): Map<String, Any> = mapOf(
        "supported" to true,
        "notifications" to notificationsAllowed(),
        "exactAlarms" to exactAllowed()
    )

    private fun operation(id: String): PendingIntent {
        val intent = Intent(context, ReminderReceiver::class.java)
            .setAction(ACTION_FIRE)
            .setData(uriFor(id))
        val immutable = if (Build.VERSION.SDK_INT >= 23) PendingIntent.FLAG_IMMUTABLE else 0
        return PendingIntent.getBroadcast(
            context, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT or immutable
        )
    }

    // A null mode means exact access was unavailable and fallback was forbidden.
    private fun arm(id: String, at: Long, allowInexact: Boolean): String? {
        val operation = operation(id)
        if (exactAllowed()) {
            try {
                if (Build.VERSION.SDK_INT >= 23) {
                    alarms.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, operation)
                } else {
                    alarms.setExact(AlarmManager.RTC_WAKEUP, at, operation)
                }
                return "exact"
            } catch (e: SecurityException) {
                // Access may have been revoked between checking and scheduling.
                if (Build.VERSION.SDK_INT < 31) throw e
            }
        }
        if (!allowInexact) return null
        if (Build.VERSION.SDK_INT >= 23) {
            alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, operation)
        } else {
            alarms.set(AlarmManager.RTC_WAKEUP, at, operation)
        }
        return "inexact"
    }

    private fun disarm(id: String) {
        val operation = operation(id)
        alarms.cancel(operation)
        operation.cancel()
    }

    private fun remove(id: String) {
        check(prefs.edit().remove(uriFor(id).toString()).commit()) {
            "Could not remove reminder"
        }
    }

    fun schedule(id: String, title: String, at: Long, allowInexact: Boolean): Map<String, Any> {
        if (at <= System.currentTimeMillis()) return mapOf("status" to "past")
        if (!notificationsAllowed()) return mapOf("status" to "notificationsDisabled")
        val mode = arm(id, at, allowInexact)
            ?: return mapOf("status" to "exactAlarmDenied")
        val record = JSONObject()
            .put("title", title)
            .put("atMillis", at)
            .put("allowInexact", allowInexact)
            .put("mode", mode)
        if (!prefs.edit().putString(uriFor(id).toString(), record.toString()).commit()) {
            disarm(id)
            prefs.edit().remove(uriFor(id).toString()).apply()
            throw IllegalStateException("Could not persist reminder")
        }
        notifications.cancel(id, NOTIFICATION_ID)
        return mapOf("status" to "scheduled", "mode" to mode)
    }

    fun cancel(id: String): Map<String, Any> {
        disarm(id)
        notifications.cancel(id, NOTIFICATION_ID)
        remove(id)
        return mapOf("status" to "cancelled")
    }

    fun restore(boot: Boolean) {
        try {
            val enabled = notificationsAllowed()
            val now = System.currentTimeMillis()
            val edits = prefs.edit()
            for ((key, raw) in prefs.all) {
                val uri = Uri.parse(key)
                val id = uri.lastPathSegment
                if (id == null || !validId(id) || uri != uriFor(id) || raw !is String) {
                    edits.remove(key)
                    continue
                }
                try {
                    val record = JSONObject(raw)
                    val at = record.getLong("atMillis")
                    val title = record.getString("title")
                    val allowInexact = record.getBoolean("allowInexact")
                    if (at !in 1L..253402300799999L || title.isBlank() || title.length > 512) {
                        disarm(id)
                        edits.remove(key)
                        continue
                    }
                    if (at <= now) {
                        // Never replay missed reminders on boot. On an ordinary resume,
                        // leave a recently due alarm alone so Android can deliver it.
                        if (boot || now - at > MAX_LATENESS_MS) {
                            disarm(id)
                            edits.remove(key)
                        }
                        continue
                    }
                    if (!enabled) {
                        disarm(id)
                        continue
                    }
                    val mode = arm(id, at, allowInexact)
                    if (mode == null) {
                        disarm(id)
                    } else if (record.optString("mode") != mode) {
                        edits.putString(key, record.put("mode", mode).toString())
                    }
                } catch (e: org.json.JSONException) {
                    edits.remove(key)
                    disarm(id)
                } catch (e: Exception) {
                    Log.w("DoToReminders", "Could not restore a reminder", e)
                }
            }
            if (!edits.commit()) Log.e("DoToReminders", "Could not persist recovery")
        } catch (e: Exception) {
            Log.e("DoToReminders", "Reminder recovery failed", e)
        }
    }

    fun deliver(id: String) {
        // Read trusted private state, never notification content from intent extras.
        val raw = prefs.getString(uriFor(id).toString(), null) ?: return
        val record = JSONObject(raw)
        val at = record.getLong("atMillis")
        val now = System.currentTimeMillis()
        if (now < at) return // A superseded broadcast raced with rescheduling.
        remove(id)
        if (now - at > MAX_LATENESS_MS || !notificationsAllowed()) return
        val title = record.getString("title")
        if (title.isBlank() || title.length > 512) return
        val launch = Intent(context, MainActivity::class.java)
            .setAction(Intent.ACTION_MAIN)
            .addCategory(Intent.CATEGORY_LAUNCHER)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val immutable = if (Build.VERSION.SDK_INT >= 23) PendingIntent.FLAG_IMMUTABLE else 0
        val content = PendingIntent.getActivity(
            context, 0, launch, PendingIntent.FLAG_UPDATE_CURRENT or immutable
        )
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            Notification.Builder(context, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        val notification = builder
            .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
            .setContentTitle(title)
            .setContentText("Task reminder")
            .setContentIntent(content)
            .setCategory(Notification.CATEGORY_REMINDER)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setWhen(at)
            .setAutoCancel(true)
            .build()
        try {
            notifications.notify(id, NOTIFICATION_ID, notification)
        } catch (_: SecurityException) {
            // Notification permission was revoked during delivery.
        }
    }
}
