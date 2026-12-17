package com.ktldeep.doto

import android.Manifest
import android.app.Activity
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.CharacterCodingException
import java.util.concurrent.Executors
import android.app.NotificationManager
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val reminders by lazy { Reminders(applicationContext) }
    private var channel: MethodChannel? = null
    private var pendingPermission: MethodChannel.Result? = null
    private var backupChannel: MethodChannel? = null
    private class BackupRequest(
        val result: MethodChannel.Result,
        val contents: String?,
        val csv: Boolean
    ) {
        var processing = false
        val requestCode: Int
            get() = when {
                csv -> BACKUP_READ_CSV
                contents != null -> BACKUP_SAVE
                else -> BACKUP_READ
            }
    }
    private class InvalidCsvSelection : IOException()
    private var pendingBackup: BackupRequest? = null
    private class BackupTooLarge : IOException()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        backupChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.ktldeep.doto/backup_files"
        ).also { backup ->
            backup.setMethodCallHandler { call, result ->
                when (call.method) {
                    "read" -> chooseBackup(null, result)
                    "readCsv" -> chooseBackup(null, result, csv = true)
                    "save" -> {
                        val text = call.arguments as? String
                        if (text == null) {
                            result.error("invalid_argument", "Expected backup text", null)
                        } else {
                            chooseBackup(text, result)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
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

    private fun chooseBackup(
        contents: String?,
        result: MethodChannel.Result,
        csv: Boolean = false
    ) {
        if (pendingBackup != null) {
            result.error("busy", "A backup operation is active", null)
            return
        }
        if (contents != null && contents.length > BACKUP_LIMIT) {
            result.error("too_large", "Backup exceeds 8 MiB", null)
            return
        }
        val request = BackupRequest(result, contents, csv)
        pendingBackup = request
        if (contents == null) {
            launchBackup(request)
            return
        }
        backupWorker.execute {
            val error = try {
                encodeBackup(contents)
                null
            } catch (_: BackupTooLarge) {
                "too_large"
            } catch (_: CharacterCodingException) {
                "invalid_utf8"
            } catch (_: Exception) {
                "io_error"
            }
            runOnUiThread {
                if (pendingBackup === request) {
                    if (error == null) launchBackup(request)
                    else completeBackup(request, null, error)
                }
            }
        }
    }

    private fun launchBackup(request: BackupRequest) {
        val saving = request.contents != null
        val intent = Intent(if (saving) Intent.ACTION_CREATE_DOCUMENT else Intent.ACTION_OPEN_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType(if (request.csv) "*/*" else "application/json")
            .putExtra(Intent.EXTRA_LOCAL_ONLY, true)
        if (request.csv) {
            // Different document providers label the same CSV differently.
            // verifyCsvSelection still checks .csv before any bytes are read.
            intent.putExtra(Intent.EXTRA_MIME_TYPES, arrayOf(
                "text/csv", "text/comma-separated-values", "application/csv",
                "application/vnd.ms-excel", "text/plain", "application/octet-stream"
            ))
        }
        if (saving) intent.putExtra(Intent.EXTRA_TITLE, "DoTo-backup.json")
        try {
            startActivityForResult(intent, request.requestCode)
        } catch (_: Exception) {
            completeBackup(request, null, "dialog_error")
        }
    }

    private fun completeBackup(request: BackupRequest, value: Any?, error: String? = null) {
        if (pendingBackup !== request) return
        pendingBackup = null
        if (error == null) request.result.success(value)
        else request.result.error(error, "Backup operation failed", null)
    }

    private fun verifyCsvSelection(uri: Uri) {
        val resolver = applicationContext.contentResolver
        val valid = try {
            resolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                val column = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (column < 0 || !cursor.moveToFirst() || cursor.isNull(column)) {
                    return@use false
                }
                val name = cursor.getString(column) ?: return@use false
                name.length > 4 &&
                    name.dropLast(4).isNotBlank() &&
                    name.endsWith(".csv", ignoreCase = true) &&
                    name.none { it == '/' || it == '\\' || it.isISOControl() } &&
                    !cursor.moveToNext()
            } == true
        } catch (_: Exception) {
            false
        }
        if (!valid) throw InvalidCsvSelection()
    }

    private fun handleBackup(code: Int, status: Int, data: Intent?) {
        val request = pendingBackup ?: return
        val saving = request.contents != null
        if (request.processing || code != request.requestCode) return
        if (status == Activity.RESULT_CANCELED) {
            completeBackup(request, if (saving) false else null)
            return
        }
        val uri = data?.data
        if (status != Activity.RESULT_OK || uri == null || uri.scheme != "content" ||
            uri.authority.isNullOrEmpty()) {
            completeBackup(request, null, "invalid_selection")
            return
        }
        request.processing = true
        val resolver = applicationContext.contentResolver
        backupWorker.execute {
            var value: Any? = null
            val error = try {
                val contents = request.contents
                if (contents != null) {
                    val bytes = encodeBackup(contents)
                    val output = resolver.openOutputStream(uri, "wt") ?: throw IOException()
                    output.use { it.write(bytes) }
                    value = true
                } else {
                    if (request.csv) verifyCsvSelection(uri)
                    val input = resolver.openInputStream(uri) ?: throw IOException()
                    input.use { stream ->
                        val bytes = ByteArrayOutputStream()
                        val buffer = ByteArray(16384)
                        while (true) {
                            val count = stream.read(buffer, 0, minOf(buffer.size, BACKUP_LIMIT - bytes.size() + 1))
                            if (count < 0) break
                            if (count == 0) throw IOException()
                            if (count > BACKUP_LIMIT - bytes.size()) throw BackupTooLarge()
                            bytes.write(buffer, 0, count)
                        }
                        value = Charsets.UTF_8.newDecoder()
                            .decode(ByteBuffer.wrap(bytes.toByteArray())).toString()
                    }
                }
                null
            } catch (_: BackupTooLarge) {
                "too_large"
            } catch (_: CharacterCodingException) {
                "invalid_utf8"
            } catch (_: InvalidCsvSelection) {
                "invalid_selection"
            } catch (_: Exception) {
                "io_error"
            }
            runOnUiThread { completeBackup(request, value, error) }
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
        if (requestCode == BACKUP_READ || requestCode == BACKUP_SAVE ||
            requestCode == BACKUP_READ_CSV) {
            handleBackup(requestCode, resultCode, data)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        backupChannel?.setMethodCallHandler(null)
        backupChannel = null
        pendingBackup?.let { completeBackup(it, null, "activity_detached") }
        channel?.setMethodCallHandler(null)
        channel = null
        pendingPermission?.error("activity_detached", "Activity detached", null)
        pendingPermission = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private companion object {
        const val NOTIFICATION_REQUEST = 6410
        const val SETTINGS_REQUEST = 6411
        const val BACKUP_READ = 6412
        const val BACKUP_SAVE = 6413
        const val BACKUP_READ_CSV = 6414
        const val BACKUP_LIMIT = 8 * 1024 * 1024
        val backupWorker = Executors.newSingleThreadExecutor()

        fun encodeBackup(text: String): ByteArray {
            if (text.length > BACKUP_LIMIT) throw BackupTooLarge()
            val encoded = Charsets.UTF_8.newEncoder().encode(CharBuffer.wrap(text))
            if (encoded.remaining() > BACKUP_LIMIT) throw BackupTooLarge()
            return ByteArray(encoded.remaining()).also { encoded.get(it) }
        }
    }
}
