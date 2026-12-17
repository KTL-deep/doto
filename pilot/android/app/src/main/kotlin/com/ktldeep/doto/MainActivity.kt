package com.ktldeep.doto

import android.Manifest
import android.app.NotificationManager
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val reminders by lazy { Reminders(applicationContext) }
    private var channel: MethodChannel? = null
    private var pendingPermission: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.ktldeep.doto/reminders"
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "checkPermission" -> result.success(reminders.permissions())
                        "enablePermissions" -> enablePermissions(result)
                        "schedule", "cancel" -> {
                            val args = call.arguments as? Map<*, *>
                                ?: throw IllegalArgumentException("Expected arguments")
                            val id = args["id"] as? String
                                ?: throw IllegalArgumentException("Missing id")
                            Reminders.validateId(id)
                            if (call.method == "cancel") {
                                runWork(result) { reminders.cancel(id) }
                            } else {
                                val title = args["title"] as? String
                                    ?: throw IllegalArgumentException("Missing title")
                                require(title.isNotBlank() && title.length <= 512) {
                                    "Title must contain 1 to 512 characters"
                                }
                                val at = when (val value = args["atMillis"]) {
                                    is Long -> value
                                    is Int -> value.toLong()
                                    else -> throw IllegalArgumentException("Invalid atMillis")
                                }
                                require(at in 1L..253402300799999L) { "Invalid timestamp" }
                                val allowInexact = if (args.containsKey("allowInexact")) {
                                    args["allowInexact"] as? Boolean
                                        ?: throw IllegalArgumentException("Invalid allowInexact")
                                } else false
                                runWork(result) {
                                    reminders.schedule(id, title, at, allowInexact)
                                }
                            }
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: IllegalArgumentException) {
                    result.error("invalid_argument", e.message, null)
                } catch (e: Exception) {
                    if (pendingPermission === result) pendingPermission = null
                    result.error("reminder_error", e.message, null)
                }
            }
        }
    }

    private fun runWork(result: MethodChannel.Result, work: () -> Map<String, Any>) {
        Reminders.worker.execute {
            try {
                result.success(work())
            } catch (e: Exception) {
                result.error("reminder_error", e.message, null)
            }
        }
    }

    override fun onResume() {
        super.onResume()
        val service = reminders
        Reminders.worker.execute { service.restore(boot = false) }
    }

    // Only an explicit Flutter request may enter a permission flow.
    // Each invocation opens at most one dialog or settings screen.
    private fun enablePermissions(result: MethodChannel.Result) {
        if (pendingPermission != null) {
            result.error("permission_busy", "A permission request is active", null)
            return
        }
        val state = reminders.permissions()
        val packageUri = Uri.fromParts("package", packageName, null)
        val prefs = getPreferences(MODE_PRIVATE)
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED &&
            (!prefs.getBoolean("notificationsAsked", false) ||
                shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS))
        ) {
            pendingPermission = result
            prefs.edit().putBoolean("notificationsAsked", true).apply()
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_REQUEST)
            return
        }

        val intent = when {
            state["notifications"] != true -> {
                val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
                if (Build.VERSION.SDK_INT >= 26 && manager.areNotificationsEnabled()) {
                    Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        .putExtra(Settings.EXTRA_CHANNEL_ID, Reminders.CHANNEL_ID)
                } else if (Build.VERSION.SDK_INT >= 26) {
                    Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                } else {
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri)
                }
            }
            Build.VERSION.SDK_INT >= 31 && state["exactAlarms"] != true ->
                Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM, packageUri)
            else -> {
                result.success(state)
                return
            }
        }
        pendingPermission = result
        try {
            startActivityForResult(intent, SETTINGS_REQUEST)
        } catch (e: Exception) {
            pendingPermission = null
            result.error("settings_unavailable", e.message, null)
        }
    }

    private fun finishPermissionRequest() {
        val result = pendingPermission ?: return
        pendingPermission = null
        try {
            result.success(reminders.permissions())
        } catch (e: Exception) {
            result.error("permission_error", e.message, null)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == NOTIFICATION_REQUEST) finishPermissionRequest()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == SETTINGS_REQUEST) finishPermissionRequest()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        channel?.setMethodCallHandler(null)
        channel = null
        pendingPermission?.error("activity_detached", "Activity detached", null)
        pendingPermission = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private companion object {
        const val NOTIFICATION_REQUEST = 6410
        const val SETTINGS_REQUEST = 6411
    }
}
