package io.github.bassmannate.baffle

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * Zero-dependency Android Storage Access Framework (SAF) and audio document
 * picker bridge exposed over `MethodChannel('io.github.bassmannate.baffle/platform')`.
 *
 * Keeps all SonicIR business logic (slot naming, backup policy, FILELIST rules)
 * in Dart while exposing atomic SAF document-tree and audio-import primitives.
 */
class SafUsbBridge(
    private val activity: Activity,
) {
    companion object {
        private const val PREFS_NAME = "baffle_prefs"
        private const val KEY_SAF_TREE_URI = "saf_tree_uri"
        private const val KEY_SAF_TREE_DISPLAY_NAME = "saf_tree_display_name"

        private const val REQ_OPEN_DOCUMENT_TREE = 41001
        private const val REQ_OPEN_AUDIO_WAVS = 41002

        private const val BACKUP_DIR_NAME = "_baffle_backup"
        private const val IMPORTED_IRS_DIR_NAME = "imported_irs"

        private val ILLEGAL_FILENAME_CHARS = Regex("""[\\/:*?"<>|\u0000-\u001F]""")
    }

    private val ioExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private var pendingTreePickerResult: MethodChannel.Result? = null
    private var pendingAudioPickerResult: MethodChannel.Result? = null

    fun dispose() {
        pendingTreePickerResult = null
        pendingAudioPickerResult = null
        ioExecutor.shutdownNow()
    }

    /**
     * Handles SAF and audio-picker method calls. Returns `true` if handled.
     */
    fun handleMethodCall(call: MethodCall, result: MethodChannel.Result): Boolean {
        return when (call.method) {
            "pickSafTreeDirectory" -> {
                handlePickSafTreeDirectory(result)
                true
            }
            "getSavedSafTreeDirectory" -> {
                runIo(result) { getSavedSafTreeDirectoryInternal() }
                true
            }
            "clearSavedSafTreeDirectory" -> {
                runIo(result) {
                    clearSavedSafTreeDirectoryInternal()
                    null
                }
                true
            }
            "listSafTreeChildren" -> {
                val treeUri = call.argument<String>("treeUri")
                if (treeUri.isNullOrBlank()) {
                    result.error("INVALID_ARGS", "Missing required argument 'treeUri'.", null)
                    return true
                }
                runIo(result) { listSafTreeChildrenInternal(treeUri) }
                true
            }
            "listSafDirectoryChildren" -> {
                val treeUri = call.argument<String>("treeUri")
                val parentDocumentId = call.argument<String>("parentDocumentId")
                if (treeUri.isNullOrBlank() || parentDocumentId.isNullOrBlank()) {
                    result.error(
                        "INVALID_ARGS",
                        "Missing required arguments 'treeUri' and 'parentDocumentId'.",
                        null,
                    )
                    return true
                }
                runIo(result) {
                    listChildrenOfDocument(Uri.parse(treeUri), parentDocumentId)
                }
                true
            }
            "readSafDocumentBytes" -> {
                val treeUri = call.argument<String>("treeUri")
                val documentId = call.argument<String>("documentId")
                if (treeUri.isNullOrBlank() || documentId.isNullOrBlank()) {
                    result.error(
                        "INVALID_ARGS",
                        "Missing required arguments 'treeUri' and 'documentId'.",
                        null,
                    )
                    return true
                }
                runIo(result) { readSafDocumentBytesInternal(treeUri, documentId) }
                true
            }
            "writeSafDocumentBytes" -> {
                val treeUri = call.argument<String>("treeUri")
                val fileName = call.argument<String>("fileName")
                val mimeType = call.argument<String>("mimeType") ?: "audio/wav"
                val bytes = call.argument<ByteArray>("bytes")
                if (treeUri.isNullOrBlank() || fileName.isNullOrBlank() || bytes == null) {
                    result.error(
                        "INVALID_ARGS",
                        "Missing required arguments 'treeUri', 'fileName', or 'bytes'.",
                        null,
                    )
                    return true
                }
                runIo(result) {
                    writeSafDocumentBytesInternal(treeUri, fileName, mimeType, bytes)
                }
                true
            }
            "deleteSafDocument" -> {
                val treeUri = call.argument<String>("treeUri")
                val documentId = call.argument<String>("documentId")
                if (treeUri.isNullOrBlank() || documentId.isNullOrBlank()) {
                    result.error(
                        "INVALID_ARGS",
                        "Missing required arguments 'treeUri' and 'documentId'.",
                        null,
                    )
                    return true
                }
                runIo(result) { deleteSafDocumentInternal(treeUri, documentId) }
                true
            }
            "archiveSafDocumentToBackup" -> {
                val treeUri = call.argument<String>("treeUri")
                val documentId = call.argument<String>("documentId")
                val backupFileName = call.argument<String>("backupFileName")
                if (treeUri.isNullOrBlank() ||
                    documentId.isNullOrBlank() ||
                    backupFileName.isNullOrBlank()
                ) {
                    result.error(
                        "INVALID_ARGS",
                        "Missing required arguments 'treeUri', 'documentId', or 'backupFileName'.",
                        null,
                    )
                    return true
                }
                runIo(result) {
                    archiveSafDocumentToBackupInternal(treeUri, documentId, backupFileName)
                }
                true
            }
            "pickAudioWavFiles" -> {
                val allowMultiple = call.argument<Boolean>("allowMultiple") ?: true
                handlePickAudioWavFiles(allowMultiple, result)
                true
            }
            else -> false
        }
    }

    /**
     * Dispatches Android activity results for SAF folder and audio pickers.
     * Returns `true` if the request code belonged to this bridge.
     */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        return when (requestCode) {
            REQ_OPEN_DOCUMENT_TREE -> {
                val callback = pendingTreePickerResult
                pendingTreePickerResult = null
                if (callback == null) {
                    return true
                }
                if (resultCode != Activity.RESULT_OK || data?.data == null) {
                    callback.success(null)
                    return true
                }
                val treeUri = data.data!!
                val intentFlags = data.flags
                runIo(callback) { persistSelectedTreeUri(treeUri, intentFlags) }
                true
            }
            REQ_OPEN_AUDIO_WAVS -> {
                val callback = pendingAudioPickerResult
                pendingAudioPickerResult = null
                if (callback == null) {
                    return true
                }
                if (resultCode != Activity.RESULT_OK || data == null) {
                    callback.success(emptyList<String>())
                    return true
                }
                val selectedUris = extractSelectedUris(data)
                if (selectedUris.isEmpty()) {
                    callback.success(emptyList<String>())
                    return true
                }
                runIo(callback) { copyAudioUrisToCache(selectedUris) }
                true
            }
            else -> false
        }
    }

    @Suppress("DEPRECATION")
    private fun handlePickSafTreeDirectory(result: MethodChannel.Result) {
        if (pendingTreePickerResult != null) {
            result.error("PICKER_IN_PROGRESS", "A SAF folder picker is already active.", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PREFIX_URI_PERMISSION,
            )
        }
        pendingTreePickerResult = result
        try {
            activity.startActivityForResult(intent, REQ_OPEN_DOCUMENT_TREE)
        } catch (e: Exception) {
            pendingTreePickerResult = null
            result.error("SAF_PICKER_FAILED", "Could not open SAF directory picker: ${e.message}", null)
        }
    }

    @Suppress("DEPRECATION")
    private fun handlePickAudioWavFiles(
        allowMultiple: Boolean,
        result: MethodChannel.Result,
    ) {
        if (pendingAudioPickerResult != null) {
            result.error("PICKER_IN_PROGRESS", "An audio file picker is already active.", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(
                Intent.EXTRA_MIME_TYPES,
                arrayOf("audio/wav", "audio/x-wav", "audio/*"),
            )
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, allowMultiple)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        pendingAudioPickerResult = result
        try {
            activity.startActivityForResult(intent, REQ_OPEN_AUDIO_WAVS)
        } catch (e: Exception) {
            pendingAudioPickerResult = null
            result.error("AUDIO_PICKER_FAILED", "Could not open audio file picker: ${e.message}", null)
        }
    }

    private fun persistSelectedTreeUri(treeUri: Uri, intentFlags: Int): Map<String, Any> {
        val resolver = activity.contentResolver
        val grantedRw = intentFlags and (
            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        )
        val takeFlags = if (grantedRw != 0) {
            grantedRw
        } else {
            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        }

        resolver.takePersistableUriPermission(treeUri, takeFlags)

        val displayName = resolveTreeDisplayName(treeUri)
        val prefs = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit()
            .putString(KEY_SAF_TREE_URI, treeUri.toString())
            .putString(KEY_SAF_TREE_DISPLAY_NAME, displayName)
            .apply()

        return mapOf(
            "uri" to treeUri.toString(),
            "displayName" to displayName,
        )
    }

    private fun getSavedSafTreeDirectoryInternal(): Map<String, Any>? {
        val prefs = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val savedUriStr = prefs.getString(KEY_SAF_TREE_URI, null)?.trim()
        if (savedUriStr.isNullOrEmpty()) {
            return null
        }

        val savedDisplayName = prefs.getString(KEY_SAF_TREE_DISPLAY_NAME, null)?.trim()
        val treeUri = Uri.parse(savedUriStr)
        val resolver = activity.contentResolver

        val hasPersistedPermission = resolver.persistedUriPermissions.any { perm ->
            perm.uri == treeUri && perm.isReadPermission && perm.isWritePermission
        }

        var connected = false
        var displayName = savedDisplayName.takeUnless { it.isNullOrEmpty() }
            ?: fallbackTreeDisplayName(treeUri)

        if (hasPersistedPermission) {
            try {
                val rootDocId = DocumentsContract.getTreeDocumentId(treeUri)
                val rootDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, rootDocId)
                val queriedName = queryDisplayName(rootDocUri)
                if (!queriedName.isNullOrBlank()) {
                    displayName = queriedName
                }
                val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, rootDocId)
                resolver.query(
                    childrenUri,
                    arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID),
                    null,
                    null,
                    null,
                )?.use {
                    connected = true
                }
            } catch (_: Exception) {
                connected = false
            }
        }

        return mapOf(
            "uri" to savedUriStr,
            "displayName" to displayName,
            "connected" to connected,
        )
    }

    private fun clearSavedSafTreeDirectoryInternal() {
        val prefs = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val savedUriStr = prefs.getString(KEY_SAF_TREE_URI, null)?.trim()
        if (!savedUriStr.isNullOrEmpty()) {
            val treeUri = Uri.parse(savedUriStr)
            val resolver = activity.contentResolver
            val persisted = resolver.persistedUriPermissions.firstOrNull { it.uri == treeUri }
            if (persisted != null) {
                var flags = 0
                if (persisted.isReadPermission) {
                    flags = flags or Intent.FLAG_GRANT_READ_URI_PERMISSION
                }
                if (persisted.isWritePermission) {
                    flags = flags or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                }
                if (flags != 0) {
                    try {
                        resolver.releasePersistableUriPermission(treeUri, flags)
                    } catch (_: SecurityException) {
                        // Already released or revoked by the OS.
                    }
                }
            }
        }
        prefs.edit()
            .remove(KEY_SAF_TREE_URI)
            .remove(KEY_SAF_TREE_DISPLAY_NAME)
            .apply()
    }

    private fun listSafTreeChildrenInternal(treeUriStr: String): List<Map<String, Any>> {
        val treeUri = Uri.parse(treeUriStr)
        val rootDocId = DocumentsContract.getTreeDocumentId(treeUri)
        return listChildrenOfDocument(treeUri, rootDocId)
    }

    private fun listChildrenOfDocument(
        treeUri: Uri,
        parentDocId: String,
    ): List<Map<String, Any>> {
        val resolver = activity.contentResolver
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
            DocumentsContract.Document.COLUMN_SIZE,
        )

        val entries = mutableListOf<Map<String, Any>>()
        val cursor = resolver.query(childrenUri, projection, null, null, null)
            ?: throw IOException("Unable to query SAF tree children for $treeUri.")

        cursor.use { c ->
            val idIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
            val nameIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            val mimeIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
            val sizeIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE)

            while (c.moveToNext()) {
                val docId = if (idIdx >= 0 && !c.isNull(idIdx)) c.getString(idIdx) else ""
                val name = if (nameIdx >= 0 && !c.isNull(nameIdx)) c.getString(nameIdx) else ""
                val mimeType = if (mimeIdx >= 0 && !c.isNull(mimeIdx)) c.getString(mimeIdx) else ""
                val size = if (sizeIdx >= 0 && !c.isNull(sizeIdx)) c.getLong(sizeIdx).coerceAtLeast(0L) else 0L
                val isDir = mimeType == DocumentsContract.Document.MIME_TYPE_DIR

                if (docId.isNotEmpty() && name.isNotEmpty()) {
                    entries.add(
                        mapOf(
                            "documentId" to docId,
                            "name" to name,
                            "mimeType" to mimeType,
                            "size" to size,
                            "isDirectory" to isDir,
                        ),
                    )
                }
            }
        }
        return entries
    }

    private fun readSafDocumentBytesInternal(
        treeUriStr: String,
        documentId: String,
    ): ByteArray {
        val treeUri = Uri.parse(treeUriStr)
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)
        val resolver = activity.contentResolver
        val stream = resolver.openInputStream(docUri)
            ?: throw IOException("Could not open input stream for SAF document $documentId.")
        return stream.use { it.readBytes() }
    }

    private fun writeSafDocumentBytesInternal(
        treeUriStr: String,
        fileName: String,
        mimeType: String,
        bytes: ByteArray,
    ): String {
        val treeUri = Uri.parse(treeUriStr)
        val rootDocId = DocumentsContract.getTreeDocumentId(treeUri)
        val resolver = activity.contentResolver

        val existing = listChildrenOfDocument(treeUri, rootDocId).firstOrNull { entry ->
            val isDir = entry["isDirectory"] as? Boolean ?: false
            val name = entry["name"] as? String ?: ""
            !isDir && name.equals(fileName, ignoreCase = true)
        }

        val targetUri: Uri = if (existing != null) {
            val existingId = existing["documentId"] as String
            val existingName = existing["name"] as String
            val existingUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, existingId)
            if (existingName == fileName) {
                existingUri
            } else {
                // Replace case-mismatched file so the target filename matches exactly.
                DocumentsContract.deleteDocument(resolver, existingUri)
                createSafDocument(treeUri, rootDocId, mimeType, fileName)
            }
        } else {
            createSafDocument(treeUri, rootDocId, mimeType, fileName)
        }

        writeBytesToUri(targetUri, bytes)
        return DocumentsContract.getDocumentId(targetUri)
    }

    private fun deleteSafDocumentInternal(
        treeUriStr: String,
        documentId: String,
    ): Boolean {
        val treeUri = Uri.parse(treeUriStr)
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)
        return DocumentsContract.deleteDocument(activity.contentResolver, docUri)
    }

    private fun archiveSafDocumentToBackupInternal(
        treeUriStr: String,
        documentId: String,
        backupFileName: String,
    ): String {
        val treeUri = Uri.parse(treeUriStr)
        val rootDocId = DocumentsContract.getTreeDocumentId(treeUri)
        val resolver = activity.contentResolver

        // 1. Read original document bytes before creating/mutating anything.
        val sourceDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)
        val sourceBytes = resolver.openInputStream(sourceDocUri)?.use { it.readBytes() }
            ?: throw IOException("Could not open source SAF document $documentId for archiving.")

        // 2. Ensure `_baffle_backup` directory exists in the SAF tree root.
        val backupDirDocId = ensureChildDirectory(treeUri, rootDocId, BACKUP_DIR_NAME)

        // 3. Disambiguate backup filename if an entry with the same name already exists.
        val existingBackupNames = listChildrenOfDocument(treeUri, backupDirDocId)
            .mapNotNull { (it["name"] as? String)?.lowercase() }
            .toSet()
        val sanitizedBackupName = sanitizeFileName(backupFileName, fallback = "backup.wav")
        val finalBackupName = makeUniqueFileName(sanitizedBackupName, existingBackupNames)

        // 4. Create backup file inside `_baffle_backup` and copy bytes.
        val mimeType = if (finalBackupName.lowercase().endsWith(".wav")) {
            "audio/wav"
        } else {
            "application/octet-stream"
        }
        val backupDocUri = createSafDocument(treeUri, backupDirDocId, mimeType, finalBackupName)
        writeBytesToUri(backupDocUri, sourceBytes)

        // 5. Delete the original root document only after backup write succeeds.
        val deleted = DocumentsContract.deleteDocument(resolver, sourceDocUri)
        if (!deleted) {
            throw IOException(
                "Backed up to $BACKUP_DIR_NAME/$finalBackupName, " +
                    "but failed to delete original document $documentId.",
            )
        }

        return finalBackupName
    }

    private fun ensureChildDirectory(
        treeUri: Uri,
        parentDocId: String,
        directoryName: String,
    ): String {
        val existing = listChildrenOfDocument(treeUri, parentDocId).firstOrNull { entry ->
            val isDir = entry["isDirectory"] as? Boolean ?: false
            val name = entry["name"] as? String ?: ""
            isDir && name.equals(directoryName, ignoreCase = true)
        }
        if (existing != null) {
            return existing["documentId"] as String
        }
        val createdUri = createSafDocument(
            treeUri,
            parentDocId,
            DocumentsContract.Document.MIME_TYPE_DIR,
            directoryName,
        )
        return DocumentsContract.getDocumentId(createdUri)
    }

    private fun createSafDocument(
        treeUri: Uri,
        parentDocId: String,
        mimeType: String,
        displayName: String,
    ): Uri {
        val parentDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentDocId)
        return DocumentsContract.createDocument(
            activity.contentResolver,
            parentDocUri,
            mimeType,
            displayName,
        ) ?: throw IOException("Failed to create SAF document '$displayName' in parent '$parentDocId'.")
    }

    private fun writeBytesToUri(targetUri: Uri, bytes: ByteArray) {
        val resolver = activity.contentResolver
        val outStream = try {
            resolver.openOutputStream(targetUri, "wt")
        } catch (_: Exception) {
            resolver.openOutputStream(targetUri, "w")
        } ?: throw IOException("Could not open output stream for SAF URI $targetUri.")

        outStream.use { stream ->
            stream.write(bytes)
            stream.flush()
        }
    }

    private fun extractSelectedUris(data: Intent): List<Uri> {
        val uris = mutableListOf<Uri>()
        val clipData = data.clipData
        if (clipData != null && clipData.itemCount > 0) {
            for (i in 0 until clipData.itemCount) {
                val uri = clipData.getItemAt(i)?.uri
                if (uri != null) {
                    uris.add(uri)
                }
            }
        } else {
            data.data?.let { uris.add(it) }
        }
        return uris
    }

    private fun copyAudioUrisToCache(uris: List<Uri>): List<String> {
        val resolver = activity.contentResolver
        val importRoot = File(activity.cacheDir, IMPORTED_IRS_DIR_NAME)
        if (!importRoot.exists()) {
            importRoot.mkdirs()
        }

        val batchDir = File(importRoot, System.currentTimeMillis().toString())
        if (!batchDir.exists()) {
            batchDir.mkdirs()
        }

        val usedNamesLower = mutableSetOf<String>()
        val copiedPaths = mutableListOf<String>()

        for ((index, uri) in uris.withIndex()) {
            val rawName = queryDisplayName(uri)
                ?: uri.lastPathSegment?.substringAfterLast('/')
                ?: "imported_${index + 1}.wav"
            val sanitizedName = sanitizeFileName(rawName, fallback = "imported_${index + 1}.wav")

            // Preserve the exact sanitized filename so Dart's IrSlot.sanitizeFromFilePath
            // derives the clean IR name; isolate duplicate filenames in a child subdir.
            val targetDir = if (usedNamesLower.add(sanitizedName.lowercase())) {
                batchDir
            } else {
                File(batchDir, "dup_${index + 1}").apply { mkdirs() }
            }
            val destFile = File(targetDir, sanitizedName)

            val inputStream = resolver.openInputStream(uri)
                ?: throw IOException("Could not open selected audio URI: $uri")
            inputStream.use { input ->
                FileOutputStream(destFile).use { output ->
                    input.copyTo(output)
                    output.flush()
                }
            }
            copiedPaths.add(destFile.absolutePath)
        }

        return copiedPaths
    }

    private fun resolveTreeDisplayName(treeUri: Uri): String {
        return try {
            val rootDocId = DocumentsContract.getTreeDocumentId(treeUri)
            val rootDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, rootDocId)
            queryDisplayName(rootDocUri)?.takeIf { it.isNotBlank() }
                ?: fallbackTreeDisplayName(treeUri)
        } catch (_: Exception) {
            fallbackTreeDisplayName(treeUri)
        }
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            activity.contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0 && !cursor.isNull(idx)) {
                        cursor.getString(idx)
                    } else {
                        null
                    }
                } else {
                    null
                }
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun fallbackTreeDisplayName(treeUri: Uri): String {
        return try {
            val docId = DocumentsContract.getTreeDocumentId(treeUri)
            val cleaned = docId.trimEnd(':').substringAfterLast('/')
            if (cleaned.isNotBlank()) cleaned else treeUri.lastPathSegment ?: "USB Drive"
        } catch (_: Exception) {
            treeUri.lastPathSegment ?: "USB Drive"
        }
    }

    private fun sanitizeFileName(rawName: String, fallback: String): String {
        val base = rawName.substringAfterLast('/').substringAfterLast('\\').trim()
        val stripped = base
            .replace(ILLEGAL_FILENAME_CHARS, "_")
            .replace("..", "_")
            .trim()
        return if (stripped.isEmpty() || stripped == "." || stripped == "..") {
            fallback
        } else {
            stripped
        }
    }

    private fun makeUniqueFileName(desiredName: String, existingNamesLower: Set<String>): String {
        if (!existingNamesLower.contains(desiredName.lowercase())) {
            return desiredName
        }
        val dotIdx = desiredName.lastIndexOf('.')
        val stem = if (dotIdx > 0) desiredName.substring(0, dotIdx) else desiredName
        val ext = if (dotIdx > 0) desiredName.substring(dotIdx) else ""
        var counter = 1
        while (true) {
            val candidate = "${stem}_$counter$ext"
            if (!existingNamesLower.contains(candidate.lowercase())) {
                return candidate
            }
            counter++
        }
    }

    private fun runIo(result: MethodChannel.Result, block: () -> Any?) {
        ioExecutor.execute {
            try {
                val value = block()
                activity.runOnUiThread {
                    result.success(value)
                }
            } catch (e: SecurityException) {
                activity.runOnUiThread {
                    result.error("SAF_PERMISSION_DENIED", e.message ?: "SAF permission denied.", null)
                }
            } catch (e: Exception) {
                activity.runOnUiThread {
                    result.error("SAF_IO_ERROR", e.message ?: e.toString(), null)
                }
            }
        }
    }
}

