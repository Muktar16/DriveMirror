package com.example.saf_plugin

import android.app.Activity
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import android.provider.DocumentsContract
import android.webkit.MimeTypeMap
import androidx.documentfile.provider.DocumentFile
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry.ActivityResultListener
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.concurrent.Executors
import kotlin.math.abs

/// Storage Access Framework bridge used by the Dart sync engine.
///
/// Android does not expose a writable filesystem path for an
/// ACTION_OPEN_DOCUMENT_TREE selection, so every local file operation is done
/// with DocumentFile + ContentResolver on the native side.
class SafPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    ActivityAware,
    ActivityResultListener {

    companion object {
        private const val CHANNEL = "com.example.drivesync/saf"
        private const val REQUEST_PICK_TREE = 0x5A1F
        private const val PREFS = "drive_sync"
        private const val KEY_URI = "local_tree_uri"
        private const val KEY_MTIMES = "local_mtime_overrides"

        /// A document provider that does not support setting lastModified will
        /// report the write time instead. If the file's mtime is still within
        /// this window of the time we wrote it, we report the original (remote)
        /// timestamp so the sync engine does not mistake a download for a
        /// local edit. Once the user edits the file the mtime moves outside the
        /// window and the real value is used again.
        private const val MTIME_WRITE_TOLERANCE_MS = 10_000L
    }

    private lateinit var channel: MethodChannel
    private lateinit var appContext: Context
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var pendingPicker: MethodChannel.Result? = null
    private val executor = Executors.newSingleThreadExecutor()

    private val prefs: SharedPreferences
        get() = appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        executor.shutdown()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() = detachActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() = detachActivity()

    private fun detachActivity() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        activity = null
        pendingPicker?.error("CANCELLED", "Activity was detached during folder selection.", null)
        pendingPicker = null
    }

    @Synchronized
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pickFolder" -> pickFolder(result)
            "getFolder" -> runAsync(result) { folderInfo() }
            "clearFolder" -> runAsync(result) {
                clearFolder()
                null
            }
            "listFolder" -> runAsync(result) {
                val uri =
                    call.argument<String>("uri")
                        ?: throw IllegalArgumentException("uri is required")
                val path = call.argument<String>("path") ?: ""
                listFolder(uri, path)
            }
            "copyToCache" -> runAsync(result) {
                val uri =
                    call.argument<String>("uri")
                        ?: throw IllegalArgumentException("uri is required")
                val path =
                    call.argument<String>("path")
                        ?: throw IllegalArgumentException("path is required")
                copyToCache(uri, path)
            }
            "writeFromCache" -> runAsync(result) {
                val uri =
                    call.argument<String>("uri")
                        ?: throw IllegalArgumentException("uri is required")
                val path =
                    call.argument<String>("path")
                        ?: throw IllegalArgumentException("path is required")
                val source =
                    call.argument<String>("source")
                        ?: throw IllegalArgumentException("source is required")
                val modifiedMs = call.argument<Long>("modifiedMs") ?: System.currentTimeMillis()
                writeFromCache(uri, path, source, modifiedMs)
                null
            }
            "createDirectory" -> runAsync(result) {
                val uri =
                    call.argument<String>("uri")
                        ?: throw IllegalArgumentException("uri is required")
                val path =
                    call.argument<String>("path")
                        ?: throw IllegalArgumentException("path is required")
                ensureDirectory(uri, path)
                null
            }
            "deleteEntry" -> runAsync(result) {
                val uri =
                    call.argument<String>("uri")
                        ?: throw IllegalArgumentException("uri is required")
                val path =
                    call.argument<String>("path")
                        ?: throw IllegalArgumentException("path is required")
                deleteEntry(uri, path)
                null
            }
            "copyLocalFile" -> runAsync(result) {
                val uri =
                    call.argument<String>("uri")
                        ?: throw IllegalArgumentException("uri is required")
                val from =
                    call.argument<String>("from")
                        ?: throw IllegalArgumentException("from is required")
                val to =
                    call.argument<String>("to")
                        ?: throw IllegalArgumentException("to is required")
                copyLocalFile(uri, from, to)
                null
            }
            else -> result.notImplemented()
        }
    }

    private fun runAsync(result: MethodChannel.Result, block: () -> Any?) {
        executor.execute {
            try {
                result.success(block())
            } catch (error: SecurityException) {
                result.error("PERMISSION", error.message ?: "Folder permission denied", null)
            } catch (error: IOException) {
                result.error("IO", error.message ?: "Local file error", null)
            } catch (error: IllegalArgumentException) {
                result.error("ARGUMENT", error.message ?: "Invalid argument", null)
            } catch (error: Exception) {
                result.error("SAF_ERROR", error.message ?: error.toString(), null)
            }
        }
    }

    @Synchronized
    private fun pickFolder(result: MethodChannel.Result) {
        val current = activity
        if (current == null) {
            result.error("NO_ACTIVITY", "Folder picker requires a foreground activity.", null)
            return
        }
        if (pendingPicker != null) {
            result.error("IN_PROGRESS", "A folder picker is already open.", null)
            return
        }
        pendingPicker = result
        val intent =
            Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                )
            }
        current.startActivityForResult(intent, REQUEST_PICK_TREE)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_PICK_TREE) return false
        val pending = pendingPicker ?: return true
        pendingPicker = null
        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            pending.success(null)
            return true
        }
        return try {
            val uri = data.data!!
            val flags =
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            appContext.contentResolver.takePersistableUriPermission(uri, flags)
            prefs.edit().putString(KEY_URI, uri.toString()).apply()
            pending.success(folderInfo())
            true
        } catch (error: Exception) {
            pending.error("PERMISSION", error.message ?: "Could not keep folder access", null)
            true
        }
    }

    private fun folderInfo(): Map<String, Any?>? {
        val raw = prefs.getString(KEY_URI, null) ?: return null
        val uri = Uri.parse(raw)
        val valid = hasPermission(uri)
        val name =
            DocumentFile.fromTreeUri(appContext, uri)?.name
                ?: uri.lastPathSegment
                ?: raw
        return mapOf("uri" to raw, "name" to name, "valid" to valid)
    }

    private fun clearFolder() {
        val raw = prefs.getString(KEY_URI, null)
        if (raw != null) {
            try {
                val uri = Uri.parse(raw)
                val flags =
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                appContext.contentResolver.releasePersistableUriPermission(uri, flags)
            } catch (_: Exception) {
            }
        }
        prefs.edit().remove(KEY_URI).remove(KEY_MTIMES).apply()
    }

    private fun hasPermission(uri: Uri): Boolean =
        appContext.contentResolver.persistedUriPermissions.any {
            it.uri == uri && it.isReadPermission && it.isWritePermission
        }

    private fun checkPermission(uriString: String): Uri {
        val uri = Uri.parse(uriString)
        if (!hasPermission(uri)) {
            throw SecurityException("Folder permission expired. Re-select the local folder in the app.")
        }
        return uri
    }

    private fun resolveDirectory(
        uriString: String,
        relativePath: String,
    ): DocumentFile {
        val uri = checkPermission(uriString)
        var directory =
            DocumentFile.fromTreeUri(appContext, uri)
                ?: throw IOException("The selected folder is no longer available.")
        if (!directory.isDirectory) throw IOException("The selected URI is not a folder.")
        if (relativePath.isBlank()) return directory
        for (part in relativePath.split('/')) {
            if (part.isBlank() || part == "." || part == "..") {
                throw IllegalArgumentException("Invalid path: $relativePath")
            }
            directory =
                directory.findFile(part)?.takeIf { it.isDirectory }
                    ?: throw IOException("Folder not found: $relativePath")
        }
        return directory
    }

    private fun resolveFile(
        uriString: String,
        path: String,
    ): DocumentFile {
        val (parentPath, name) = splitPath(path)
        val parent = resolveDirectory(uriString, parentPath)
        return parent.findFile(name)?.takeIf { it.isFile }
            ?: throw IOException("File not found: $path")
    }

    private fun listFolder(
        uriString: String,
        parentPath: String,
    ): List<Map<String, Any?>> {
        val directory = resolveDirectory(uriString, parentPath)
        val overrides = loadMtimes()
        val result = ArrayList<Map<String, Any?>>()
        for (child in directory.listFiles()) {
            val name = child.name ?: continue
            val isDirectory = child.isDirectory
            if (!isDirectory && !child.isFile) continue
            val childPath = if (parentPath.isBlank()) name else "$parentPath/$name"
            val rawModified = child.lastModified()
            val reportedModified =
                if (isDirectory) rawModified else adjustedMtime(overrides, childPath, rawModified)
            result.add(
                mapOf(
                    "path" to childPath,
                    "name" to name,
                    "isDirectory" to isDirectory,
                    "size" to if (isDirectory) 0L else child.length(),
                    "modifiedMs" to reportedModified,
                )
            )
        }
        return result
    }

    private fun copyToCache(
        uriString: String,
        path: String,
    ): String {
        val file = resolveFile(uriString, path)
        val transferDir = File(appContext.cacheDir, "saf-transfer").apply { mkdirs() }
        val target = File.createTempFile("upload-", ".bin", transferDir)
        try {
            val input =
                appContext.contentResolver.openInputStream(file.uri)
                    ?: throw IOException("Cannot read $path")
            input.use { stream -> FileOutputStream(target).use { stream.copyTo(it) } }
            return target.absolutePath
        } catch (error: Exception) {
            target.delete()
            throw error
        }
    }

    private fun writeFromCache(
        uriString: String,
        path: String,
        sourcePath: String,
        modifiedMs: Long,
    ) {
        val source = File(sourcePath)
        if (!source.exists()) throw IOException("Transfer file is missing: $sourcePath")
        try {
            val (parentPath, name) = splitPath(path)
            val parent = ensureDirectory(uriString, parentPath)
            val destination =
                parent.findFile(name)?.takeIf { it.isFile }
                    ?: parent.createFile(mimeTypeFor(name), name)
                    ?: throw IOException("Cannot create local file: $path")
            val output =
                appContext.contentResolver.openOutputStream(destination.uri, "wt")
                    ?: throw IOException("Cannot write local file: $path")
            output.use { source.inputStream().use { input -> input.copyTo(it) } }

            // Try to preserve the remote timestamp. Many document providers
            // ignore or reject this, so also keep an override as a fallback.
            try {
                val values =
                    ContentValues().apply {
                        put(DocumentsContract.Document.COLUMN_LAST_MODIFIED, modifiedMs)
                    }
                appContext.contentResolver.update(destination.uri, values, null, null)
            } catch (_: Exception) {
            }
            storeMtimeOverride(path, modifiedMs, System.currentTimeMillis())
        } finally {
            source.delete()
        }
    }

    private fun ensureDirectory(
        uriString: String,
        path: String,
    ): DocumentFile {
        var current = resolveDirectory(uriString, "")
        if (path.isBlank()) return current
        for (part in path.split('/')) {
            if (part.isBlank() || part == "." || part == "..") {
                throw IllegalArgumentException("Invalid path: $path")
            }
            val existing = current.findFile(part)?.takeIf { it.isDirectory }
            current =
                existing ?: current.createDirectory(part)
                    ?: throw IOException("Cannot create local folder: $part")
        }
        return current
    }

    private fun deleteEntry(
        uriString: String,
        path: String,
    ) {
        val (parentPath, name) = splitPath(path)
        val parent = resolveDirectory(uriString, parentPath)
        val child = parent.findFile(name) ?: return
        if (!child.delete()) throw IOException("Cannot delete local item: $path")
        removeMtimeOverrides(path)
    }

    private fun copyLocalFile(
        uriString: String,
        fromPath: String,
        toPath: String,
    ) {
        val source = resolveFile(uriString, fromPath)
        val (parentPath, name) = splitPath(toPath)
        val parent = ensureDirectory(uriString, parentPath)
        val destination =
            parent.findFile(name)?.takeIf { it.isFile }
                ?: parent.createFile(mimeTypeFor(name), name)
                ?: throw IOException("Cannot create local file: $toPath")
        val input =
            appContext.contentResolver.openInputStream(source.uri)
                ?: throw IOException("Cannot read $fromPath")
        val output =
            appContext.contentResolver.openOutputStream(destination.uri, "wt")
                ?: throw IOException("Cannot write $toPath")
        input.use { inputStream -> output.use { inputStream.copyTo(it) } }
        removeMtimeOverrides(toPath)
    }

    // --- mtime override helpers ------------------------------------------------

    private fun loadMtimes(): JSONObject {
        val raw = prefs.getString(KEY_MTIMES, null) ?: return JSONObject()
        return try {
            JSONObject(raw)
        } catch (_: Exception) {
            JSONObject()
        }
    }

    private fun saveMtimes(json: JSONObject) {
        prefs.edit().putString(KEY_MTIMES, json.toString()).apply()
    }

    private fun storeMtimeOverride(
        path: String,
        targetMs: Long,
        writtenAtMs: Long,
    ) {
        val json = loadMtimes()
        val entry =
            JSONObject().apply {
                put("t", targetMs)
                put("w", writtenAtMs)
            }
        json.put(path, entry)
        saveMtimes(json)
    }

    private fun adjustedMtime(
        overrides: JSONObject,
        path: String,
        actual: Long,
    ): Long {
        val entry = overrides.optJSONObject(path) ?: return actual
        val target = entry.optLong("t", actual)
        val writtenAt = entry.optLong("w", 0L)
        if (writtenAt > 0 && abs(actual - writtenAt) <= MTIME_WRITE_TOLERANCE_MS) {
            return target
        }
        return actual
    }

    private fun removeMtimeOverrides(path: String) {
        val json = loadMtimes()
        val keys = json.keys()
        val remove = ArrayList<String>()
        while (keys.hasNext()) {
            val key = keys.next()
            if (key == path || key.startsWith("$path/")) remove.add(key)
        }
        if (remove.isNotEmpty()) {
            remove.forEach { json.remove(it) }
            saveMtimes(json)
        }
    }

    // --- general helpers -------------------------------------------------------

    private fun splitPath(path: String): Pair<String, String> {
        val slash = path.lastIndexOf('/')
        return if (slash < 0) "" to path else path.substring(0, slash) to path.substring(slash + 1)
    }

    private fun mimeTypeFor(name: String): String {
        val extension = name.substringAfterLast('.', "")
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension.lowercase())
            ?: "application/octet-stream"
    }
}
