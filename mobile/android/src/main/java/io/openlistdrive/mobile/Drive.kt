package io.openlistdrive.mobile

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.LruCache
import androidx.exifinterface.media.ExifInterface
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import okhttp3.*
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody.Companion.toRequestBody
import openlistlib.*
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.File
import java.util.concurrent.TimeUnit

object Core : Event, LogCallback {
    private var ready = false
    override fun onStartError(type: String, msg: String) {}
    override fun onProcessExit(code: Long) {}
    override fun onLog(level: Short, time: Long, log: String) {}
    override fun onShutdown(type: String) {}
    @Synchronized fun connect(context: Context): Drive {
        if (!ready) {
            val data = File(context.noBackupFilesDir, "OpenList").apply { mkdirs() }
            Openlistlib.setConfigData(data.absolutePath)
            Openlistlib.setConfigLogStd(false)
            Openlistlib.init(this, this)
            ready = true
        }
        if (!Openlistlib.isRunning("")) Openlistlib.startWithOptions("""{"mode":"local"}""")
        val status = JSONObject(Openlistlib.runtimeStatus())
        val port = status.getInt("http_port")
        check(status.getString("address") == "127.0.0.1" && port in 1..65535 &&
            status.getJSONObject("endpoints").getBoolean("http")) { "本机地址不可用" }
        return Drive("http://127.0.0.1:$port", Openlistlib.adminToken().also { check(it.isNotBlank()) })
    }
    @Synchronized fun flush() { if (ready) runCatching { Openlistlib.forceDBSync() } }
}

data class Entry(val path: String, val dir: Boolean, val size: Long, val sign: String, val modified: String, val thumb: String) {
    val name = path.substringAfterLast('/')
    val suffix = name.substringAfterLast('.', "").lowercase()
    val stem = path.substringBeforeLast('.').lowercase()
    val video = suffix in listOf("mp4","mov","m4v","webm","mkv","3gp")
    val photo = suffix in listOf("jpg","jpeg","heif","heic","png","webp","gif","avif","dng")
    val key = "$path\n$size\n$modified"
    val day = stamp.find(name)?.groupValues?.let { "${it[1]}-${it[2]}-${it[3]}" }
        ?: modified.take(10).ifEmpty { "未知日期" }
    companion object {
        val stamp = Regex("""(?:^|[^0-9])((?:19|20)[0-9]{2})[-_.]?(0[1-9]|1[0-2])[-_.]?(0[1-9]|[12][0-9]|3[01])(?:[^0-9]|$)""")
    }
}

data class Batch(val entries: List<Entry>, val next: Int)
class Drive(val base: String, val token: String) {
    private val client = OkHttpClient.Builder().followRedirects(false)
        .callTimeout(60,TimeUnit.SECONDS).build()
    private val permits = Semaphore(2)
    private val cache = object : LruCache<String,Bitmap>(32*1024*1024) {
        override fun sizeOf(key: String, value: Bitmap) = value.allocationByteCount
    }
    fun clear() = cache.evictAll()
    fun thumbnail(e:Entry): HttpUrl? {
        if (e.thumb.isBlank()) return null
        val target = base.toHttpUrl().resolve(e.thumb) ?: return null
        return target.takeIf { it.scheme=="http" && it.host=="127.0.0.1" && it.port==base.toHttpUrl().port &&
            it.username.isEmpty() && it.password.isEmpty() && it.encodedPath.startsWith("/d/") }
    }
    fun link(e: Entry) = base.toHttpUrl().newBuilder().addPathSegment("p")
        .addPathSegments(e.path.removePrefix("/")).addQueryParameter("force","1")
        .addQueryParameter("d","1").addQueryParameter("sign",e.sign).build()
    suspend fun list(path: String, page: Int, refresh: Boolean) = withContext(Dispatchers.IO) {
        val body = JSONObject().put("path",path).put("page",page).put("per_page",100)
            .put("password","").put("refresh",refresh).toString()
        val req = Request.Builder().url("$base/api/fs/list").header("Authorization",token)
            .post(body.toRequestBody("application/json".toMediaType())).build()
        client.newCall(req).execute().use { res ->
            val json = JSONObject(checkNotNull(res.body).string())
            check(json.optInt("code") == 200) { json.optString("message","目录读取失败") }
            val data = json.getJSONObject("data")
            val list = data.optJSONArray("content")
            val entries = buildList {
                for (i in 0 until (list?.length() ?: 0)) {
                    val item = list!!.getJSONObject(i)
                    val name = item.getString("name")
                    if (name.isEmpty() || name in listOf(".","..") || '/' in name) continue
                    add(Entry(path.trimEnd('/') + "/" + name, item.getBoolean("is_dir"),
                        item.optLong("size"), item.optString("sign"), item.optString("modified"),item.optString("thumb")))
                }
            }
            Batch(entries, if (entries.isEmpty() || page*100 >= data.optInt("total")) 0 else page+1)
        }
    }
    private suspend fun bytes(e: Entry, max: Int, partial: Boolean, url: HttpUrl = link(e)): ByteArray? {
        val req = Request.Builder().url(url)
        if (partial) req.header("Range","bytes=0-${max-1}")
        client.newCall(req.build()).execute().use { response ->
            val body = response.body ?: return null
            if (response.code !in listOf(200,206) || body.contentLength() > max ||
                (response.code == 206 && response.header("Content-Range")?.startsWith("bytes 0-") != true)) return null
            val buffer = okio.Buffer()
            while (buffer.size <= max) {
                currentCoroutineContext().ensureActive()
                if (body.source().read(buffer,minOf(32768L,max+1L-buffer.size)) == -1L) return buffer.readByteArray()
            }
            return null
        }
    }
    suspend fun bitmap(e: Entry, large: Boolean, fill: Boolean): Bitmap? = withContext(Dispatchers.IO) {
        permits.withPermit {
            if (!large) cache.get(e.key)?.let { return@withPermit it }
            val limit = if (large) 48*1024*1024 else 96*1024
            val thumb = if (large) null else thumbnail(e)?.let { url ->
                runCatching { bytes(e,limit,false,url) }.getOrNull()
            }
            if (thumb == null && !e.photo) return@withPermit null
            val data = thumb ?: bytes(e,limit,!large)
            val preview = if (thumb == null && !large && data != null && data.size.toLong() != e.size)
                runCatching { ExifInterface(ByteArrayInputStream(data)).thumbnail }.getOrNull() else data
            val payload = preview ?: if (fill && !large && e.size in (limit+1L)..8388608L)
                bytes(e,8388608,false) else null
            if (payload == null) return@withPermit null
            val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(payload,0,payload.size,opts)
            opts.inJustDecodeBounds = false
            opts.inSampleSize = 1
            val edge = if (large) 2800 else 320
            while (maxOf(opts.outWidth,opts.outHeight)/opts.inSampleSize > edge) opts.inSampleSize *= 2
            val bitmap = BitmapFactory.decodeByteArray(payload,0,payload.size,opts) ?: return@withPermit null
            val exif = runCatching { ExifInterface(ByteArrayInputStream(data ?: payload)) }.getOrNull()
            val oriented = if (exif == null || (exif.rotationDegrees == 0 && !exif.isFlipped)) bitmap else {
                val matrix = android.graphics.Matrix()
                if (exif.isFlipped) matrix.setScale(-1f,1f)
                matrix.postRotate(exif.rotationDegrees.toFloat())
                Bitmap.createBitmap(bitmap,0,0,bitmap.width,bitmap.height,matrix,true)
            }
            if (!large) cache.put(e.key,oriented)
            oriented
        }
    }
}
