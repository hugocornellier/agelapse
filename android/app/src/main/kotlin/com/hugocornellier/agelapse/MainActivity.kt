package com.hugocornellier.agelapse

import android.app.Activity
import android.app.AppOpsManager
import android.app.PendingIntent
import android.content.ContentResolver
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.ExifInterface
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.StatFs
import android.provider.MediaStore
import android.util.Log
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Hosts the "shared_photos" channel that keeps a project's source photos in
 * Pictures/AgeLapse/<folder> (see docs/android-shared-photo-storage.md).
 *
 * API 30+ writes through MediaStore so the app owns every file it creates.
 * API 28 and 29 use plain files (legacy storage, the app holds the storage
 * permission) and tell the media scanner about every change.
 *
 * Calls run on background threads: one for calls that may show a system
 * dialog (consent, photo access) and wait for the user, one for everything
 * else, so an open dialog never holds up unrelated calls. Each thread runs
 * its calls in order. The threads and the dialog state live in the
 * companion object: when Android recreates the activity while a dialog is
 * open, the result reaches the new instance and still wakes the waiting
 * call. There is no time limit on a dialog; the caller checks the files
 * afterwards in any case. A dialog is started only while the app is in the
 * foreground: from the background it is not shown and the call returns at
 * once as "not asked", so the dialog thread is never stuck on a dialog that
 * cannot come up.
 */
class MainActivity : FlutterActivity() {
    private val channelName = "com.hugocornellier.agelapse/shared_photos"
    private val mainHandler = Handler(Looper.getMainLooper())

    companion object {
        /**
         * Consent dialogs use request codes from here up, one per dialog
         * ([consentSeq]), so the late result of a dialog AgeLapse stopped
         * waiting for is never taken as the answer to a newer one.
         */
        private const val consentRequestBase = 7400
        private const val consentRequestSpan = 100
        private const val photoAccessRequestCode = 7302

        /**
         * How long a call waits for the user to answer a system dialog.
         * After that the call goes on and decides from the files (and URI
         * grants) as they are, never from an assumed answer.
         */
        private const val dialogTimeoutMinutes = 10L

        /** Quiet time after the last move before the DATE_TAKEN rescans run. */
        private const val dateScanDelayMs = 1500L

        private val worker = Executors.newSingleThreadExecutor()
        private val dialogWorker = Executors.newSingleThreadExecutor()

        /** The live instance, for starting dialogs from a background call. */
        @Volatile private var current: MainActivity? = null

        /**
         * The instance in the foreground (between onResume and onPause), the
         * only one a system dialog is started from. A dialog started from a
         * stopped activity may be blocked or held back by the
         * background-activity-start rules, and its result may never come.
         */
        @Volatile private var resumed: MainActivity? = null

        /** The last dialog was not shown: the app was not in the foreground. */
        @Volatile private var lastDialogNotAsked = false

        /**
         * DATE_TAKEN rescans waiting to run ([ensureDateTaken]): paths, done
         * together in one scan on [scanWorker] shortly after the last move.
         */
        private val pendingDateScans = LinkedHashSet<String>()
        private val scanWorker = Executors.newSingleThreadScheduledExecutor()
        private var scanTask: ScheduledFuture<*>? = null

        @Volatile private var consentLatch: CountDownLatch? = null
        @Volatile private var consentGranted = false
        @Volatile private var consentSeq = 0
        @Volatile private var consentRequestCode = -1
        @Volatile private var photoAccessLatch: CountDownLatch? = null
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        current = this
        super.onCreate(savedInstanceState)
    }

    override fun onResume() {
        current = this
        resumed = this
        super.onResume()
    }

    override fun onPause() {
        if (resumed === this) resumed = null
        super.onPause()
    }

    override fun onDestroy() {
        if (current === this) current = null
        if (resumed === this) resumed = null
        // Leaving for good (not a recreation): no result will come, so wake
        // the waiting call. A recreated instance gets the result instead.
        if (isFinishing) {
            consentLatch?.countDown()
            photoAccessLatch?.countDown()
        }
        super.onDestroy()
    }

    /** Calls that can open a system dialog and wait for the user. */
    private fun mayShowDialog(call: MethodCall): Boolean = when (call.method) {
        "delete", "moveToFolder" -> call.argument<Boolean>("consent") ?: true
        "rename", "requestWrite", "requestWritePaths", "deleteMedia",
        "requestFullPhotoAccess" -> true
        else -> false
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                // Every call gets exactly one answer, whatever goes wrong
                // (an Error such as OutOfMemoryError included): a call
                // without one would leave the Dart side waiting forever.
                val answered = AtomicBoolean(false)
                fun fail(e: Throwable) {
                    if (!answered.compareAndSet(false, true)) return
                    mainHandler.post {
                        runCatching {
                            result.error("shared_photos", e.message ?: e.toString(), null)
                        }
                    }
                }
                val executor = if (mayShowDialog(call)) dialogWorker else worker
                try {
                    executor.execute {
                        try {
                            val value = handle(call)
                            if (answered.compareAndSet(false, true)) {
                                mainHandler.post { runCatching { result.success(value) } }
                            }
                        } catch (e: Throwable) {
                            fail(e)
                        }
                    }
                } catch (e: Throwable) {
                    fail(e)
                }
            }
    }

    private fun handle(call: MethodCall): Any? = when (call.method) {
        "getInfo" -> mapOf(
            "sdkInt" to Build.VERSION.SDK_INT,
            "picturesRoot" to picturesRoot().absolutePath,
            "installId" to installId(),
            "stateDir" to File(noBackupFilesDir, "shared_photos").absolutePath,
        )
        "copyIn" -> copyIn(
            call.argument<String>("src")!!,
            call.argument<String>("folder")!!,
            call.argument<String>("name")!!,
            call.argument<String>("mime"),
            call.argument<Number>("dateTakenMs")?.toLong(),
            call.argument<Number>("modifiedMs")?.toLong(),
        )
        "delete" -> delete(
            call.argument<List<String>>("paths")!!,
            call.argument<Boolean>("consent") ?: true,
        )
        "listFolder" -> listFolder(call.argument<String>("folder")!!)
        "rescanDateTaken" -> rescanDateTaken(
            call.argument<String>("folder")!!,
            call.argument<Number>("limit")?.toInt() ?: 100,
        )
        "listFolders" -> listFolders()
        "queryGallery" -> queryGallery()
        "requestWrite" -> requestWrite(call.argument<List<Number>>("ids")!!.map { it.toLong() })
        "moveMedia" -> moveMedia(
            call.argument<Number>("id")!!.toLong(),
            call.argument<String>("folder")!!,
            call.argument<String>("name")!!,
            call.argument<Number>("dateTakenMs")?.toLong(),
        )
        "deleteMedia" -> deleteMedia(call.argument<List<Number>>("ids")!!.map { it.toLong() })
        "pathForId" -> pathForId(call.argument<Number>("id")!!.toLong())
        "mediaInfo" -> mediaInfo(call.argument<List<Number>>("ids")!!.map { it.toLong() })
        "viewMedia" -> viewMedia(call.argument<String>("path")!!)
        "moveToFolder" -> moveToFolder(
            call.argument<List<String>>("paths")!!,
            call.argument<String>("folder")!!,
            call.argument<Boolean>("consent") ?: true,
        )
        "requestWritePaths" -> requestWritePaths(call.argument<List<String>>("paths")!!)
        "isPartialAccess" -> isPartialAccess()
        "readAccess" -> readAccess()
        "requestFullPhotoAccess" -> requestFullPhotoAccess()
        "rename" -> rename(
            call.argument<String>("path")!!,
            call.argument<String>("name")!!,
            call.argument<Number>("dateTakenMs")?.toLong(),
        )
        "scan" -> {
            scan(call.argument<List<String>>("paths")!!)
            true
        }
        "freeBytes" -> StatFs(Environment.getExternalStorageDirectory().path).availableBytes
        "removeEmptyFolder" -> removeEmptyFolder(call.argument<String>("folder")!!)
        else -> throw IllegalArgumentException("unknown method ${call.method}")
    }

    /**
     * Identifies this install of the app: its first install time, which a
     * reinstall, a backup restore or a move to a new phone all change, while
     * app updates and OS upgrades keep it. Empty when unknown.
     */
    private fun installId(): String = runCatching {
        @Suppress("DEPRECATION")
        packageManager.getPackageInfo(packageName, 0).firstInstallTime.toString()
    }.getOrDefault("")

    @Suppress("DEPRECATION")
    private fun picturesRoot(): File =
        Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES)

    private fun useMediaStore() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R

    private fun relativePath(folder: String) =
        "${Environment.DIRECTORY_PICTURES}/AgeLapse/$folder/"

    private fun collection(): Uri =
        MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)

    private fun mimeFor(name: String, given: String?): String {
        if (!given.isNullOrEmpty()) return given
        val ext = name.substringAfterLast('.', "").lowercase()
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "image/*"
    }

    // ---------------------------------------------------------------- copyIn

    /**
     * Copies [src] into Pictures/AgeLapse/[folder]/[name].
     * Returns {"path": dest} on success, {"exists": dest} when a finished file
     * already has that name (Dart decides whether it is the same photo), or
     * {"error": code} when the copy could not be made.
     */
    private fun copyIn(
        src: String,
        folder: String,
        name: String,
        mime: String?,
        dateTakenMs: Long?,
        modifiedMs: Long?,
    ): Map<String, Any?> {
        val dest = File(File(picturesRoot(), "AgeLapse/$folder"), name)
        return if (useMediaStore()) {
            copyInMediaStore(src, folder, name, mime, dateTakenMs, modifiedMs, dest)
        } else {
            copyInLegacy(src, dest, dateTakenMs, modifiedMs)
        }
    }

    private fun copyInLegacy(
        src: String,
        dest: File,
        dateTakenMs: Long?,
        modifiedMs: Long?,
    ): Map<String, Any?> {
        val dir = dest.parentFile!!
        if (!dir.exists() && !dir.mkdirs()) return mapOf("error" to "mkdir_failed")
        if (dest.exists()) return mapOf("exists" to dest.absolutePath)
        val tmp = File(dir, ".${dest.name}.agelapse-tmp")
        try {
            File(src).copyTo(tmp, overwrite = true)
            if (!tmp.renameTo(dest)) {
                tmp.delete()
                return mapOf("error" to "rename_failed")
            }
        } catch (e: Exception) {
            tmp.delete()
            return mapOf("error" to "copy_failed: ${e.message}")
        }
        if (modifiedMs != null) dest.setLastModified(modifiedMs)
        scan(listOf(dest.absolutePath))
        setDateTakenLegacy(dest, dateTakenMs)
        return mapOf("path" to dest.absolutePath)
    }

    /**
     * API 29 (legacy storage): the scanner fills DATE_TAKEN from EXIF only,
     * so a photo without EXIF would sort in the gallery by when it was copied.
     * Sets DATE_TAKEN on the scanned row; when the row cannot be updated,
     * sets the file's modified time instead (galleries fall back to it) and
     * rescans.
     */
    @Suppress("DEPRECATION")
    private fun setDateTakenLegacy(file: File, dateTakenMs: Long?) {
        if (useMediaStore() || dateTakenMs == null || dateTakenMs <= 0) return
        val id = idForPath(file.absolutePath)
        val updated = id != null && runCatching {
            contentResolver.update(
                ContentUris.withAppendedId(collection(), id),
                ContentValues().apply {
                    put(MediaStore.Images.ImageColumns.DATE_TAKEN, dateTakenMs)
                },
                null,
                null,
            ) > 0
        }.getOrDefault(false)
        if (!updated) {
            file.setLastModified(dateTakenMs)
            scan(listOf(file.absolutePath))
        }
    }

    /**
     * API 30+: after a move or rename through MediaStore, a photo whose row
     * has DATE_TAKEN NULL but whose file carries an EXIF date gets rescanned,
     * so the provider fills DATE_TAKEN from that EXIF date again.
     *
     * Only the scanner can set it: MediaProvider ignores DATE_TAKEN in an
     * app's update on API 30+ (it logs "Ignoring mutation of datetaken").
     * A photo without an EXIF date keeps DATE_TAKEN NULL, as it had before
     * the move, and galleries sort it by its modified time, which a move or
     * rename keeps.
     *
     * The rescan does not hold up the move: the path is queued and the
     * queue is scanned in one batch on its own thread once no move came for
     * [dateScanDelayMs] (a folder of photos then costs one scan, not one per
     * photo, each of which could wait up to 30 s). Before the scan each path
     * is checked again, so a file moved or renamed again in the meantime is
     * not scanned under its old path (it is queued under its new one).
     */
    private fun ensureDateTaken(uri: Uri) {
        if (!useMediaStore()) return
        runCatching {
            val path = dateTakenMissing(uri) ?: return
            if (exifDateTakenMs(uri) == null) return
            queueDateScan(path)
        }
    }

    /**
     * API 30+, on project open: queues for a rescan up to [limit] photos of
     * Pictures/AgeLapse/[folder] whose DATE_TAKEN is empty and whose file has
     * an EXIF date. A rescan queued by [ensureDateTaken] is lost when the
     * process dies before it runs; this picks those photos up again. The
     * work runs on the scan thread, so the call returns at once and no
     * other call waits for it. Returns false where there is nothing to do.
     */
    private fun rescanDateTaken(folder: String, limit: Int): Boolean {
        if (!useMediaStore() || limit <= 0) return false
        val context = applicationContext
        scanWorker.execute {
            runCatching {
                val ids = mutableListOf<Long>()
                contentResolver.query(
                    collection(),
                    arrayOf(MediaStore.MediaColumns._ID),
                    "${MediaStore.MediaColumns.RELATIVE_PATH}=? AND " +
                        "(${MediaStore.Images.ImageColumns.DATE_TAKEN} IS NULL OR " +
                        "${MediaStore.Images.ImageColumns.DATE_TAKEN}<=0)",
                    arrayOf(relativePath(folder)),
                    null,
                )?.use { c ->
                    while (c.moveToNext() && ids.size < limit) ids.add(c.getLong(0))
                }
                var queued = 0
                for (id in ids) {
                    val uri = ContentUris.withAppendedId(collection(), id)
                    val path = dateTakenMissing(uri) ?: continue
                    if (exifDateTakenMs(uri) == null) continue
                    synchronized(pendingDateScans) { pendingDateScans.add(path) }
                    queued++
                }
                if (queued > 0) {
                    Log.i("AgeLapseShared", "date rescan of $queued photo(s) in $folder")
                    runDateScans(context)
                }
            }
        }
        return true
    }

    /** The row's path when its DATE_TAKEN is empty, else null. */
    private fun dateTakenMissing(uri: Uri): String? = contentResolver.query(
        uri,
        arrayOf(MediaStore.Images.ImageColumns.DATE_TAKEN, MediaStore.MediaColumns.DATA),
        null,
        null,
        null,
    )?.use { c ->
        if (!c.moveToFirst()) return@use null
        val current = if (c.isNull(0)) null else c.getLong(0)
        if (current != null && current > 0) null else c.getString(1)
    }

    private fun queueDateScan(path: String) {
        val context = applicationContext
        synchronized(pendingDateScans) {
            pendingDateScans.add(path)
            scanTask?.cancel(false)
            scanTask = scanWorker.schedule(
                { runDateScans(context) },
                dateScanDelayMs,
                TimeUnit.MILLISECONDS,
            )
        }
    }

    private fun runDateScans(context: Context) {
        val paths = synchronized(pendingDateScans) {
            val list = pendingDateScans.toList()
            pendingDateScans.clear()
            list
        }
        if (paths.isEmpty()) return
        // Only paths that still have a row with an empty DATE_TAKEN: a path
        // with no row any more (moved on, deleted) is left alone.
        val todo = paths.filter { p ->
            runCatching {
                val id = idForPath(p) ?: return@runCatching false
                dateTakenMissing(ContentUris.withAppendedId(collection(), id)) != null
            }.getOrDefault(false)
        }
        if (todo.isEmpty()) return
        val latch = CountDownLatch(todo.size)
        MediaScannerConnection.scanFile(context, todo.toTypedArray(), null) { _, _ ->
            latch.countDown()
        }
        latch.await(30, TimeUnit.SECONDS)
    }

    /** EXIF DateTimeOriginal (or DateTime) in epoch ms, or null. */
    private fun exifDateTakenMs(uri: Uri): Long? = runCatching {
        contentResolver.openInputStream(uri)?.use { input ->
            val exif = ExifInterface(input)
            val raw = exif.getAttribute(ExifInterface.TAG_DATETIME_ORIGINAL)
                ?: exif.getAttribute(ExifInterface.TAG_DATETIME)
                ?: return@use null
            val offset = exif.getAttribute("OffsetTimeOriginal")
                ?: exif.getAttribute("OffsetTime")
            val format = SimpleDateFormat("yyyy:MM:dd HH:mm:ss", Locale.US)
            format.timeZone = if (offset != null && Regex("[+-]\\d{2}:\\d{2}").matches(offset)) {
                TimeZone.getTimeZone("GMT$offset")
            } else {
                TimeZone.getDefault()
            }
            format.isLenient = false
            format.parse(raw.trim())?.time?.takeIf { it > 0 }
        }
    }.getOrNull()

    private fun copyInMediaStore(
        src: String,
        folder: String,
        name: String,
        mime: String?,
        dateTakenMs: Long?,
        modifiedMs: Long?,
        dest: File,
    ): Map<String, Any?> {
        val resolver = contentResolver
        val relPath = relativePath(folder)

        // A finished file with this name, or a stale pending row of ours from
        // a copy that was killed half way.
        val args = Bundle().apply {
            putString(
                ContentResolver.QUERY_ARG_SQL_SELECTION,
                "${MediaStore.MediaColumns.RELATIVE_PATH}=? AND ${MediaStore.MediaColumns.DISPLAY_NAME}=?",
            )
            putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, arrayOf(relPath, name))
            putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_INCLUDE)
        }
        resolver.query(
            collection(),
            arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.IS_PENDING,
                MediaStore.MediaColumns.OWNER_PACKAGE_NAME,
            ),
            args,
            null,
        )?.use { c ->
            while (c.moveToNext()) {
                val id = c.getLong(0)
                val pending = c.getInt(1) == 1
                val owner = c.getString(2)
                if (pending && owner == packageName) {
                    resolver.delete(ContentUris.withAppendedId(collection(), id), null, null)
                } else if (!pending) {
                    return mapOf("exists" to dest.absolutePath)
                }
            }
        }
        if (dest.exists()) return mapOf("exists" to dest.absolutePath)

        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, mimeFor(name, mime))
            put(MediaStore.MediaColumns.RELATIVE_PATH, relPath)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
            if (dateTakenMs != null) put(MediaStore.Images.Media.DATE_TAKEN, dateTakenMs)
        }
        val uri = try {
            resolver.insert(collection(), values)
        } catch (e: Exception) {
            return mapOf("error" to "insert_refused: ${e.message}")
        } ?: return mapOf("error" to "insert_refused")

        try {
            resolver.openOutputStream(uri, "w")!!.use { out ->
                FileInputStream(src).use { it.copyTo(out, 1 shl 16) }
            }
            val done = ContentValues().apply {
                put(MediaStore.MediaColumns.IS_PENDING, 0)
                if (dateTakenMs != null) put(MediaStore.Images.Media.DATE_TAKEN, dateTakenMs)
            }
            resolver.update(uri, done, null, null)
        } catch (e: Exception) {
            runCatching { resolver.delete(uri, null, null) }
            return mapOf("error" to "copy_failed: ${e.message}")
        }

        // MediaStore renames silently on a clash ("x (1).jpg"). The file name
        // is the photo's timestamp, so a renamed copy is useless: drop it.
        val finalName = resolver.query(
            uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null,
        )?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
        if (finalName != name) {
            runCatching { resolver.delete(uri, null, null) }
            return mapOf("exists" to dest.absolutePath)
        }
        if (modifiedMs != null) runCatching { dest.setLastModified(modifiedMs) }
        return mapOf("path" to dest.absolutePath)
    }

    // ---------------------------------------------------------------- lookup

    /** True when neither a MediaStore row nor a file is left at [path]. */
    private fun isGone(path: String): Boolean =
        idForPath(path) == null && !File(path).exists()

    private fun idForPath(path: String): Long? {
        contentResolver.query(
            collection(),
            arrayOf(MediaStore.MediaColumns._ID),
            "${MediaStore.MediaColumns.DATA}=?",
            arrayOf(path),
            null,
        )?.use { c -> if (c.moveToFirst()) return c.getLong(0) }
        return null
    }

    // ---------------------------------------------------------------- consent

    /**
     * Shows the system dialog that lets the user approve changing or deleting
     * files this install does not own (photos moved in from the gallery, any
     * file after a reinstall). Blocks the dialog thread, never the main
     * worker, until the user answers or [dialogTimeoutMinutes] pass. The
     * answer is only a hint: callers decide from the files themselves
     * afterwards, and a timeout counts as no answer, not as a refusal. The
     * system may still carry out an approval given after the timeout; the
     * callers keep the copy they need for that (the trash copy stays until
     * the photo leaves the trash).
     */
    private fun askConsent(intent: PendingIntent): Boolean {
        val latch = CountDownLatch(1)
        val code = consentRequestBase + (++consentSeq % consentRequestSpan)
        consentRequestCode = code
        consentLatch = latch
        consentGranted = false
        lastDialogNotAsked = false
        awaitForeground()
        mainHandler.post {
            val activity = resumed
            try {
                if (activity == null || activity.isFinishing) {
                    lastDialogNotAsked = true
                    latch.countDown()
                } else {
                    activity.startIntentSenderForResult(
                        intent.intentSender, code, null, 0, 0, 0,
                    )
                }
            } catch (e: Exception) {
                latch.countDown()
            }
        }
        val answered = latch.await(dialogTimeoutMinutes, TimeUnit.MINUTES)
        consentLatch = null
        consentRequestCode = -1
        if (!answered) {
            Log.w("AgeLapseShared", "consent dialog not answered in $dialogTimeoutMinutes min")
            return false
        }
        return consentGranted
    }

    /**
     * Waits up to a second (on the dialog thread) for the app to be in the
     * foreground: a call made right as the app comes back (after a
     * permission prompt, say) may arrive just before onResume. A dialog is
     * then started only from a resumed activity; otherwise the caller gets
     * "not asked" at once, which it handles like a refusal.
     */
    private fun awaitForeground() {
        var waited = 0
        while (resumed == null && waited < 1000) {
            Thread.sleep(50)
            waited += 50
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode >= consentRequestBase &&
            requestCode < consentRequestBase + consentRequestSpan
        ) {
            // A result for an older dialog (one AgeLapse stopped waiting
            // for) is not the answer to the current one.
            if (requestCode == consentRequestCode) {
                consentGranted = resultCode == Activity.RESULT_OK
                consentLatch?.countDown()
            }
            return
        }
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

    /**
     * Asks the system again for photo access, so a user who chose "Select
     * photos" can pick "Allow all". permission_handler cannot do this: it
     * sees READ_MEDIA_IMAGES as granted in compat mode and does not ask.
     * Blocks the dialog thread until the user answers. True = full access.
     */
    private fun requestFullPhotoAccess(): Boolean {
        if (Build.VERSION.SDK_INT < 34) return !isPartialAccess()
        val latch = CountDownLatch(1)
        photoAccessLatch = latch
        awaitForeground()
        mainHandler.post {
            val activity = resumed
            try {
                if (activity == null || activity.isFinishing) {
                    latch.countDown()
                } else {
                    activity.requestPermissions(
                        arrayOf(
                            android.Manifest.permission.READ_MEDIA_IMAGES,
                            android.Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
                        ),
                        photoAccessRequestCode,
                    )
                }
            } catch (e: Exception) {
                latch.countDown()
            }
        }
        latch.await(dialogTimeoutMinutes, TimeUnit.MINUTES)
        photoAccessLatch = null
        // Decided by the access the app has now, whatever happened.
        return !isPartialAccess()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (requestCode == photoAccessRequestCode) {
            photoAccessLatch?.countDown()
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    // ---------------------------------------------------------------- delete

    /**
     * Returns {"deleted": [...], "failed": [...], "unseen": [...]}. Files this
     * install does not own are deleted after one system consent dialog for
     * all of them when [consent] is true, and reported as failed (no dialog)
     * when it is false.
     *
     * A file the app cannot see is "deleted" only with full read access
     * (then it is really gone). Without it (Android 14 "Select photos", read
     * permission revoked) a file of another app is invisible but still
     * there: it goes to "unseen", and the caller decides from what it knows
     * about the file's owner (an owned file is always visible).
     */
    private fun delete(paths: List<String>, consent: Boolean): Map<String, Any?> {
        val deleted = mutableListOf<String>()
        val failed = mutableListOf<String>()
        val unseen = mutableListOf<String>()
        val fullRead = readAccess() == "full"
        if (!useMediaStore()) {
            for (p in paths) {
                val f = File(p)
                when {
                    f.exists() -> if (f.delete()) deleted.add(p) else failed.add(p)
                    fullRead -> deleted.add(p)
                    else -> unseen.add(p)
                }
            }
            scan(paths)
            return mapOf("deleted" to deleted, "failed" to failed, "unseen" to unseen)
        }
        val needConsent = mutableMapOf<String, Uri>()
        var notAsked = false
        for (p in paths) {
            val id = idForPath(p)
            if (id == null) {
                val f = File(p)
                when {
                    f.exists() -> if (f.delete()) deleted.add(p) else failed.add(p)
                    fullRead -> deleted.add(p)
                    else -> unseen.add(p)
                }
                continue
            }
            val uri = ContentUris.withAppendedId(collection(), id)
            try {
                // Zero rows: nothing was deleted (the row went away by
                // itself, or the provider refused quietly). Only a file that
                // is really gone counts as deleted.
                val rows = contentResolver.delete(uri, null, null)
                if (rows > 0 || isGone(p)) deleted.add(p) else failed.add(p)
            } catch (e: SecurityException) {
                needConsent[p] = uri
            } catch (e: Exception) {
                failed.add(p)
            }
        }
        if (needConsent.isNotEmpty()) {
            // Without consent nothing was asked and every file is still
            // there. After the dialog, what is left decides, not the answer.
            var asked = consent
            if (asked) {
                askConsent(
                    MediaStore.createDeleteRequest(contentResolver, needConsent.values.toList()),
                )
                if (lastDialogNotAsked) {
                    asked = false
                    notAsked = true
                }
            }
            for (p in needConsent.keys) {
                if (asked && isGone(p)) {
                    deleted.add(p)
                } else {
                    failed.add(p)
                }
            }
        }
        return mapOf(
            "deleted" to deleted,
            "failed" to failed,
            "unseen" to unseen,
            "notAsked" to notAsked,
        )
    }

    // ---------------------------------------------------------------- move

    /**
     * Moves each file into Pictures/AgeLapse/[folder], keeping its name.
     * Returns {"moved": {old: new}, "failed": [...]}.
     */
    private fun moveToFolder(
        paths: List<String>,
        folder: String,
        consent: Boolean,
    ): Map<String, Any?> {
        val moved = mutableMapOf<String, String>()
        val failed = mutableListOf<String>()
        val destDir = File(picturesRoot(), "AgeLapse/$folder")
        if (!useMediaStore()) {
            if (!destDir.exists()) destDir.mkdirs()
            val scanList = mutableListOf<String>()
            for (p in paths) {
                val src = File(p)
                val dst = File(destDir, src.name)
                if (dst.exists() || !src.renameTo(dst)) {
                    failed.add(p)
                } else {
                    moved[p] = dst.absolutePath
                    scanList.add(p)
                    scanList.add(dst.absolutePath)
                }
            }
            scan(scanList)
            return mapOf("moved" to moved, "failed" to failed)
        }
        val relPath = relativePath(folder)
        val needConsent = mutableMapOf<String, Uri>()
        // Moved only when the row was updated, kept its name, and the file
        // is at the destination. Anything else counts as failed and the row
        // is put back where it was, so a failure never leaves a file moved.
        fun tryMove(p: String, uri: Uri): Boolean {
            val name = File(p).name
            val dst = File(destDir, name)
            if (dst.exists()) return false
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.RELATIVE_PATH, relPath)
            }
            val rows = contentResolver.update(uri, values, null, null)
            if (rows <= 0) return false
            val finalName = contentResolver.query(
                uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null,
            )?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
            if (finalName != name || !dst.exists()) {
                // Renamed on a clash, or not where it should be: put it back.
                val back = ContentValues().apply {
                    put(MediaStore.MediaColumns.RELATIVE_PATH, relativeOf(p))
                    put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                }
                runCatching { contentResolver.update(uri, back, null, null) }
                return false
            }
            ensureDateTaken(uri)
            moved[p] = dst.absolutePath
            return true
        }
        for (p in paths) {
            val id = idForPath(p)
            if (id == null) {
                failed.add(p)
                continue
            }
            val uri = ContentUris.withAppendedId(collection(), id)
            try {
                if (!tryMove(p, uri)) failed.add(p)
            } catch (e: SecurityException) {
                needConsent[p] = uri
            } catch (e: Exception) {
                failed.add(p)
            }
        }
        if (!consent) failed.addAll(needConsent.keys)
        if (consent && needConsent.isNotEmpty()) {
            askConsent(
                MediaStore.createWriteRequest(contentResolver, needConsent.values.toList()),
            )
            for ((p, uri) in needConsent) {
                // Decided by trying: an approval whose result was lost still
                // lets the move go through, a refusal makes it throw.
                val done = runCatching { tryMove(p, uri) }.getOrDefault(false)
                if (!done) failed.add(p)
            }
        }
        return mapOf("moved" to moved, "failed" to failed)
    }

    private fun relativeOf(path: String): String {
        val root = Environment.getExternalStorageDirectory().absolutePath.trimEnd('/') + "/"
        val parent = File(path).parent ?: return ""
        return parent.removePrefix(root).trimEnd('/') + "/"
    }

    // ---------------------------------------------------------------- rename

    /** Renames one file in place. Returns the new path, or null. */
    private fun rename(path: String, name: String, dateTakenMs: Long?): String? {
        val src = File(path)
        val dst = File(src.parentFile, name)
        if (dst.exists()) return null
        if (!useMediaStore()) {
            if (!src.renameTo(dst)) return null
            scan(listOf(path, dst.absolutePath))
            setDateTakenLegacy(dst, dateTakenMs)
            return dst.absolutePath
        }
        val id = idForPath(path) ?: return null
        val uri = ContentUris.withAppendedId(collection(), id)
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
        }
        fun attempt(): Boolean {
            contentResolver.update(uri, values, null, null)
            return dst.exists()
        }
        val done = try {
            attempt()
        } catch (e: SecurityException) {
            askConsent(MediaStore.createWriteRequest(contentResolver, listOf(uri)))
            runCatching { attempt() }.getOrDefault(false)
        }
        if (!done) return null
        ensureDateTaken(uri)
        return dst.absolutePath
    }

    // ---------------------------------------------------------------- listing

    /**
     * Files in Pictures/AgeLapse/[folder] that this app can see:
     * [{"name", "path", "size", "modifiedMs", "owned"}].
     */
    private fun listFolder(folder: String): List<Map<String, Any?>> {
        val dir = File(picturesRoot(), "AgeLapse/$folder")
        val out = mutableListOf<Map<String, Any?>>()
        if (!useMediaStore()) {
            dir.listFiles()?.forEach { f ->
                if (f.isFile && !f.name.startsWith(".")) {
                    out.add(
                        mapOf(
                            "name" to f.name,
                            "path" to f.absolutePath,
                            "size" to f.length(),
                            "modifiedMs" to f.lastModified(),
                            "owned" to true,
                        ),
                    )
                }
            }
            return out
        }
        contentResolver.query(
            collection(),
            arrayOf(
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.SIZE,
                MediaStore.MediaColumns.DATE_MODIFIED,
                MediaStore.MediaColumns.OWNER_PACKAGE_NAME,
            ),
            "${MediaStore.MediaColumns.RELATIVE_PATH}=?",
            arrayOf(relativePath(folder)),
            null,
        )?.use { c ->
            while (c.moveToNext()) {
                val name = c.getString(0) ?: continue
                out.add(
                    mapOf(
                        "name" to name,
                        "path" to File(dir, name).absolutePath,
                        "size" to c.getLong(1),
                        "modifiedMs" to c.getLong(2) * 1000L,
                        "owned" to (c.getString(3) == packageName),
                    ),
                )
            }
        }
        return out
    }

    /** Names of the folders under Pictures/AgeLapse that hold at least one image. */
    private fun listFolders(): List<String> {
        val names = mutableSetOf<String>()
        File(picturesRoot(), "AgeLapse").listFiles()?.forEach { f ->
            if (f.isDirectory) names.add(f.name)
        }
        if (useMediaStore()) {
            val prefix = "${Environment.DIRECTORY_PICTURES}/AgeLapse/"
            contentResolver.query(
                collection(),
                arrayOf(MediaStore.MediaColumns.RELATIVE_PATH),
                "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ?",
                arrayOf("$prefix%"),
                null,
            )?.use { c ->
                while (c.moveToNext()) {
                    val rel = c.getString(0) ?: continue
                    val rest = rel.removePrefix(prefix).trimEnd('/')
                    if (rest.isNotEmpty() && !rest.contains('/')) names.add(rest)
                }
            }
        }
        return names.toList()
    }

    /**
     * Every image on the primary volume outside Pictures/AgeLapse that this
     * app can read: [{"id", "path", "size", "owned"}]. Used to find gallery
     * copies of project photos (the caller compares sizes, then hashes).
     */
    private fun queryGallery(): List<Map<String, Any?>> {
        val out = mutableListOf<Map<String, Any?>>()
        val prefix = "${Environment.DIRECTORY_PICTURES}/AgeLapse/"
        val ownerCol = if (useMediaStore()) MediaStore.MediaColumns.OWNER_PACKAGE_NAME else null
        val projection = listOfNotNull(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.DATA,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.DATE_ADDED,
            ownerCol,
        ).toTypedArray()
        contentResolver.query(
            collection(),
            projection,
            "${MediaStore.MediaColumns.RELATIVE_PATH} IS NULL OR ${MediaStore.MediaColumns.RELATIVE_PATH} NOT LIKE ?",
            arrayOf("$prefix%"),
            null,
        )?.use { c ->
            while (c.moveToNext()) {
                val path = c.getString(1) ?: continue
                out.add(
                    mapOf(
                        "id" to c.getLong(0),
                        "path" to path,
                        "size" to c.getLong(2),
                        // DATE_ADDED is in seconds.
                        "dateAdded" to c.getLong(3) * 1000L,
                        "owned" to (ownerCol == null || c.getString(4) == packageName),
                    ),
                )
            }
        }
        return out
    }

    /**
     * For each id: when MediaStore first saw the photo (ms), when it was taken
     * and the folder it is in. Used to leave recent photos for backup apps.
     */
    private fun mediaInfo(ids: List<Long>): Map<String, Map<String, Any?>> {
        val out = mutableMapOf<String, Map<String, Any?>>()
        for (chunk in ids.chunked(500)) {
            val marks = chunk.joinToString(",") { "?" }
            contentResolver.query(
                collection(),
                arrayOf(
                    MediaStore.MediaColumns._ID,
                    MediaStore.MediaColumns.DATE_ADDED,
                    MediaStore.MediaColumns.DATE_TAKEN,
                    MediaStore.MediaColumns.RELATIVE_PATH,
                    MediaStore.MediaColumns.SIZE,
                    MediaStore.MediaColumns.DATA,
                ),
                "${MediaStore.MediaColumns._ID} IN ($marks)",
                chunk.map { it.toString() }.toTypedArray(),
                null,
            )?.use { c ->
                while (c.moveToNext()) {
                    out[c.getLong(0).toString()] = mapOf(
                        "dateAdded" to c.getLong(1) * 1000L,
                        "dateTaken" to if (c.isNull(2)) null else c.getLong(2),
                        "relativePath" to c.getString(3),
                        "size" to if (c.isNull(4)) null else c.getLong(4),
                        "path" to c.getString(5),
                    )
                }
            }
        }
        return out
    }

    /** Opens a photo in the system viewer. */
    private fun viewMedia(path: String): Boolean {
        val id = idForPath(path) ?: return false
        val uri = ContentUris.withAppendedId(collection(), id)
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, contentResolver.getType(uri) ?: "image/*")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        mainHandler.post {
            try {
                startActivity(intent)
            } catch (_: Exception) {
                // No viewer installed: nothing to open.
            }
        }
        return true
    }

    private fun pathForId(id: Long): String? {
        contentResolver.query(
            ContentUris.withAppendedId(collection(), id),
            arrayOf(MediaStore.MediaColumns.DATA),
            null,
            null,
            null,
        )?.use { c -> if (c.moveToFirst()) return c.getString(0) }
        return null
    }

    /**
     * True when the app holds write access to [uri] now: the grant a write
     * dialog gives, checked directly, so a result that was lost (activity
     * recreated, timed out) does not decide.
     */
    private fun hasWriteGrant(uri: Uri): Boolean =
        checkUriPermission(
            uri,
            Process.myPid(),
            Process.myUid(),
            Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
        ) == PackageManager.PERMISSION_GRANTED

    private fun isOwned(uri: Uri): Boolean {
        if (!useMediaStore()) return true
        contentResolver.query(
            uri, arrayOf(MediaStore.MediaColumns.OWNER_PACKAGE_NAME), null, null, null,
        )?.use { c -> if (c.moveToFirst()) return c.getString(0) == packageName }
        return false
    }

    // ---------------------------------------------------------------- media ids

    /**
     * Asks once for permission to change the given gallery photos. API 30+
     * shows the system dialog for the ones this app does not own; API 29 has
     * no such dialog (legacy storage and the storage permission cover it).
     */
    private fun requestWrite(ids: List<Long>): Boolean {
        if (!useMediaStore()) return true
        val uris = ids.map { ContentUris.withAppendedId(collection(), it) }.filter { !isOwned(it) }
        if (uris.isEmpty()) return true
        return askConsent(MediaStore.createWriteRequest(contentResolver, uris)) ||
            uris.all { hasWriteGrant(it) }
    }

    /**
     * One system dialog for write access to the given files AgeLapse does not
     * own (API 30+). True when nothing needed asking or the user allowed it.
     */
    private fun requestWritePaths(paths: List<String>): Boolean {
        if (!useMediaStore()) return true
        val uris = paths.mapNotNull { p -> idForPath(p)?.let { ContentUris.withAppendedId(collection(), it) } }
            .filter { !isOwned(it) }
        if (uris.isEmpty()) return true
        return askConsent(MediaStore.createWriteRequest(contentResolver, uris)) ||
            uris.all { hasWriteGrant(it) }
    }

    /**
     * Android 14 "Select photos": only some gallery photos are visible.
     *
     * When READ_MEDIA_IMAGES is requested on its own (as permission_handler
     * does), "Select photos" still grants it in compat mode, with its app op
     * set to ignore, so the permission check alone reads as full access. Full
     * access needs the permission and an allowed app op.
     */
    private fun isPartialAccess(): Boolean {
        if (Build.VERSION.SDK_INT < 34) return false
        val granted = android.content.pm.PackageManager.PERMISSION_GRANTED
        val images = android.Manifest.permission.READ_MEDIA_IMAGES
        val imagesGranted = checkSelfPermission(images) == granted
        val op = AppOpsManager.permissionToOp(images)
        val opAllowed = op == null ||
            getSystemService(AppOpsManager::class.java).unsafeCheckOpNoThrow(
                op,
                Process.myUid(),
                packageName,
            ) == AppOpsManager.MODE_ALLOWED
        if (imagesGranted && opAllowed) return false
        val selected = checkSelfPermission(
            android.Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
        ) == granted
        return selected || imagesGranted
    }

    /**
     * How much of the shared storage the app can read: "full" (every image),
     * "partial" (Android 14 "Select photos") or "none" (only files this
     * install owns are visible).
     */
    private fun readAccess(): String {
        val granted = android.content.pm.PackageManager.PERMISSION_GRANTED
        if (Build.VERSION.SDK_INT >= 33) {
            if (isPartialAccess()) return "partial"
            val images = checkSelfPermission(android.Manifest.permission.READ_MEDIA_IMAGES)
            return if (images == granted) "full" else "none"
        }
        val storage = checkSelfPermission(android.Manifest.permission.READ_EXTERNAL_STORAGE)
        return if (storage == granted) "full" else "none"
    }

    /**
     * Moves gallery photo [id] to Pictures/AgeLapse/[folder]/[name].
     * Returns {"path": new} or {"error": code}. Needs write access to the row
     * (owned, granted by [requestWrite], or legacy storage on API 29).
     */
    private fun moveMedia(
        id: Long,
        folder: String,
        name: String,
        dateTakenMs: Long?,
    ): Map<String, Any?> {
        val destDir = File(picturesRoot(), "AgeLapse/$folder")
        val dst = File(destDir, name)
        val srcPath = pathForId(id) ?: return mapOf("error" to "not_found")
        if (dst.exists()) return mapOf("error" to "name_in_use")
        if (!useMediaStore()) {
            if (!destDir.exists() && !destDir.mkdirs()) return mapOf("error" to "mkdir_failed")
            val src = File(srcPath)
            val modified = src.lastModified()
            if (!src.renameTo(dst)) return mapOf("error" to "rename_failed")
            if (modified > 0) dst.setLastModified(modified)
            scan(listOf(srcPath, dst.absolutePath))
            setDateTakenLegacy(dst, dateTakenMs)
            return mapOf("path" to dst.absolutePath)
        }
        val uri = ContentUris.withAppendedId(collection(), id)
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.RELATIVE_PATH, relativePath(folder))
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
        }
        try {
            contentResolver.update(uri, values, null, null)
        } catch (e: SecurityException) {
            return mapOf("error" to "no_access")
        } catch (e: Exception) {
            return mapOf("error" to "update_failed: ${e.message}")
        }
        val finalName = contentResolver.query(
            uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null,
        )?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
        if (finalName != name || !dst.exists()) {
            // Renamed on a clash, or not where expected: put it back.
            val back = ContentValues().apply {
                put(MediaStore.MediaColumns.RELATIVE_PATH, relativeOf(srcPath))
                put(MediaStore.MediaColumns.DISPLAY_NAME, File(srcPath).name)
            }
            runCatching { contentResolver.update(uri, back, null, null) }
            return mapOf("error" to "name_in_use")
        }
        ensureDateTaken(uri)
        return mapOf("path" to dst.absolutePath)
    }

    /**
     * Deletes gallery photos by id with one system consent dialog for all the
     * ones this app does not own (API 30+). Returns the ids that are gone.
     */
    private fun deleteMedia(ids: List<Long>): List<Long> {
        val gone = mutableListOf<Long>()
        val needConsent = mutableMapOf<Long, Uri>()
        val scanList = mutableListOf<String>()
        for (id in ids) {
            val uri = ContentUris.withAppendedId(collection(), id)
            val path = pathForId(id)
            if (path == null) {
                gone.add(id)
                continue
            }
            if (useMediaStore() && !isOwned(uri)) {
                needConsent[id] = uri
                continue
            }
            try {
                if (!useMediaStore()) {
                    val f = File(path)
                    if (!f.exists() || f.delete()) {
                        gone.add(id)
                        scanList.add(path)
                    }
                } else {
                    val rows = contentResolver.delete(uri, null, null)
                    if (rows > 0 || pathForId(id) == null) gone.add(id)
                }
            } catch (e: SecurityException) {
                needConsent[id] = uri
            } catch (e: Exception) {
                // left in place
            }
        }
        scan(scanList)
        if (needConsent.isNotEmpty() && useMediaStore()) {
            askConsent(
                MediaStore.createDeleteRequest(contentResolver, needConsent.values.toList()),
            )
            // Decided by what is left, not by the answer alone.
            for (id in needConsent.keys) if (pathForId(id) == null) gone.add(id)
        }
        return gone
    }

    // ---------------------------------------------------------------- folders

    /**
     * Removes Pictures/AgeLapse/[folder], then Pictures/AgeLapse itself, each
     * only when it holds no file at all. The check is the directory removal
     * itself: rmdir fails on a directory with any entry, including files of
     * other apps this app cannot see on API 30+ and hidden files, so nothing
     * but an empty directory can go. Returns true when [folder] was removed.
     */
    private fun removeEmptyFolder(folder: String): Boolean {
        val root = File(picturesRoot(), "AgeLapse")
        var removed = false
        if (folder.isNotEmpty() && !folder.contains('/') && folder != "." && folder != "..") {
            val dir = File(root, folder)
            if (dir.isDirectory && dir.list()?.isEmpty() == true) {
                removed = runCatching { dir.delete() }.getOrDefault(false)
            }
        }
        if (root.isDirectory && root.list()?.isEmpty() == true) {
            runCatching { root.delete() }
        }
        return removed
    }

    // ---------------------------------------------------------------- scan

    private fun scan(paths: List<String>) {
        if (paths.isEmpty()) return
        val latch = CountDownLatch(paths.size)
        MediaScannerConnection.scanFile(this, paths.toTypedArray(), null) { _, _ ->
            latch.countDown()
        }
        latch.await(30, TimeUnit.SECONDS)
    }
}
