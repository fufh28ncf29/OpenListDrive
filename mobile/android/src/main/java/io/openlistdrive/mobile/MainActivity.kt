package io.openlistdrive.mobile

import android.annotation.SuppressLint
import android.graphics.Bitmap
import android.os.Bundle
import android.webkit.*
import android.widget.MediaController
import android.widget.VideoView
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.grid.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.*
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.*
import org.json.JSONObject

class MainActivity : ComponentActivity() {
    private var drive: Drive? = null
    override fun onStop() {
        super.onStop()
        drive?.clear()
        Thread { Core.flush() }.start()
    }
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        setContent {
            val scheme = if (isSystemInDarkTheme()) darkColorScheme(primary=Color(0xFF63D9CE))
                else lightColorScheme(primary=Color(0xFF006E68))
            MaterialTheme(colorScheme=scheme) {
                Surface(Modifier.fillMaxSize()) {
                    var client by remember { mutableStateOf<Drive?>(null) }
                    var error by remember { mutableStateOf("") }
                    var run by remember { mutableIntStateOf(0) }
                    LaunchedEffect(run) {
                        error = ""
                        try {
                            drive = withContext(Dispatchers.IO) { Core.connect(applicationContext) }
                            client = drive
                        } catch (e: Exception) { error = e.message ?: "启动失败" }
                    }
                    val d = client
                    if (d != null) Home(d)
                    else Column(Modifier.safeDrawingPadding().padding(32.dp),verticalArrangement=Arrangement.Center) {
                        if (error.isBlank()) Text("正在启动本机 OpenList…")
                        else { Text(error); Button(onClick={ run++ }) { Text("重试") } }
                    }
                }
            }
        }
    }
}

@Composable private fun Home(d: Drive) {
    val prefs = LocalContext.current.getSharedPreferences("drive",0)
    var source by remember { mutableStateOf(prefs.getString("source","").orEmpty()) }
    var fill by remember { mutableStateOf(prefs.getBoolean("fill",false)) }
    var tab by rememberSaveable { mutableIntStateOf(0) }
    var path by rememberSaveable { mutableStateOf("/") }
    var admin by remember { mutableStateOf(false) }
    var viewer by remember { mutableStateOf<Pair<Entry,Entry?>?>(null) }
    var album by remember { mutableStateOf<List<Pair<Entry,Entry?>>>(emptyList()) }
    val tabs = listOf("文件","时光","设置")
    val current = viewer
    if (current != null) {
        fun close() { viewer = null; album = emptyList() }
        androidx.compose.ui.window.Dialog(onDismissRequest={ close() },
            properties=androidx.compose.ui.window.DialogProperties(usePlatformDefaultWidth=false)) {
            Surface(Modifier.fillMaxSize()) {
                key(current.first.path) {
                    Viewer(d,current.first,current.second, { offset ->
                        val index=album.indexOfFirst { it.first.path == current.first.path }
                        if(index >= 0) album.getOrNull(index+offset)?.let { viewer=it }
                    }) { close() }
                }
            }
        }
    }
    if (admin) {
        BackHandler { admin = false }
        Column(Modifier.safeDrawingPadding()) {
            TextButton(onClick={ admin=false }) { Text("完成 · 本机管理") }
            Admin(d)
        }
        return
    }
    BackHandler(enabled=current == null && tab == 0 && path != "/") { path = path.substringBeforeLast('/').ifEmpty { "/" } }
    Column(Modifier.safeDrawingPadding()) {
        Row(Modifier.fillMaxWidth().padding(16.dp),verticalAlignment=Alignment.CenterVertically) {
            Text(if (tab == 1) "时光相册" else tabs[tab],style=MaterialTheme.typography.headlineMedium,modifier=Modifier.weight(1f))
            Text("● 本机",color=MaterialTheme.colorScheme.primary)
        }
        Box(Modifier.weight(1f).fillMaxWidth()) {
            when (tab) {
                0 -> key(path) { Files(d,path,{ path=it },{ admin=true },{
                    source=path; prefs.edit().putString("source",source).apply(); tab=1
                }) { viewer=Pair(it,null) } }
                1 -> if (source.isEmpty()) {
                    TextButton(onClick={ tab=0 },modifier=Modifier.align(Alignment.Center)) { Text("在文件中选取 Crypt 解密目录") }
                } else key(source) { Gallery(d,source,fill) { item,entries ->
                    album=entries
                    viewer=entries.first { it.first.path==item.path }
                } }
                else -> Column(Modifier.padding(18.dp).verticalScroll(rememberScrollState()),verticalArrangement=Arrangement.spacedBy(16.dp)) {
                    Text(d.base)
                    Button(onClick={ admin=true }) { Text("管理存储与 Crypt") }
                    Text("添加源存储和 Crypt 驱动，使用原加密参数。建议使用只读账户。")
                    HorizontalDivider()
                    Text("相册目录 · "+source.ifEmpty { "未选择" })
                    Row(verticalAlignment=Alignment.CenterVertically) {
                        Text("允许读取小图原件生成预览",Modifier.weight(1f))
                        Switch(checked=fill,onCheckedChange={ fill=it; prefs.edit().putBoolean("fill",it).apply() })
                    }
                    Text("默认只请求前 96 KiB。开启后，缺少预览的照片可能额外读取最多 8 MiB 原件。只查看，无备份。")
                    TextButton(onClick={ d.clear() }) { Text("清除内存缩略图") }
                    TextButton(onClick={ source=""; prefs.edit().remove("source").apply() }) { Text("移除相册入口") }
                    Text("OpenList Drive · AGPL-3.0\ngithub.com/fufh28ncf29/OpenListDrive")
                }
            }
        }
        NavigationBar {
            tabs.forEachIndexed { index,title ->
                NavigationBarItem(selected=index==tab,onClick={tab=index},icon={Text(listOf("▤","◫","⚙")[index])},label={Text(title)})
            }
        }
    }
}

@SuppressLint("SetJavaScriptEnabled")
@Composable private fun Admin(d: Drive) {
    AndroidView(factory={ ctx ->
        WebView(ctx).apply {
            settings.javaScriptEnabled=true
            settings.domStorageEnabled=true
            settings.allowFileAccess=false
            settings.allowContentAccess=false
            settings.cacheMode=WebSettings.LOAD_NO_CACHE
            webViewClient=object:WebViewClient() {
                override fun shouldOverrideUrlLoading(view:WebView,request:WebResourceRequest): Boolean =
                    !request.url.toString().startsWith(d.base+"/")
            }
            val html = "<script>localStorage.setItem('token',"+JSONObject.quote(d.token)+");location.replace('/@manage/storages')</script>"
            loadDataWithBaseURL(d.base+"/",html,"text/html","utf-8",null)
        }
    },modifier=Modifier.fillMaxSize(),onRelease={
        it.stopLoading()
        WebStorage.getInstance().deleteOrigin(d.base)
        it.destroy()
    })
}

@Composable private fun Files(d:Drive,path:String,open:(String)->Unit,admin:()->Unit,select:()->Unit,preview:(Entry)->Unit) {
    val items = remember { mutableStateListOf<Entry>() }
    var page by remember { mutableIntStateOf(1) }
    var run by remember { mutableIntStateOf(0) }
    var busy by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf("") }
    LaunchedEffect(run) {
        busy = true; error = ""
        try {
            val batch=d.list(path,page,page==1 && run>0)
            items.addAll(batch.entries)
            page=batch.next
        } catch(e:Exception) { error=e.message ?: "读取失败" } finally { busy=false }
    }
    LazyColumn {
        item {
            Row(verticalAlignment=Alignment.CenterVertically) {
                if(path!="/") TextButton(onClick={open(path.substringBeforeLast('/').ifEmpty { "/" })}) { Text("上级") }
                Text(path,Modifier.weight(1f).padding(12.dp),maxLines=1,overflow=TextOverflow.Ellipsis)
                TextButton(enabled=!busy,onClick={items.clear();page=1;run++}) {Text("刷新")}
            }
            if(path=="/") TextButton(onClick=admin) { Text("添加或管理存储") }
            else TextButton(onClick=select) { Text("设为时光相册") }
        }
        items(items) { e ->
            ListItem(headlineContent={Text(e.name)},leadingContent={Text(if(e.dir) "▰" else if(e.video) "▶" else "◇")},
                modifier=Modifier.clickable(enabled=e.dir||e.photo||e.video) { if(e.dir) open(e.path) else preview(e) })
        }
        item {
            if(error.isNotEmpty()) Text(error)
            if(busy) LinearProgressIndicator()
            else if(page>0) TextButton(onClick={run++}) {Text("继续读取")}
        }
    }
}

@Composable private fun Gallery(d:Drive,source:String,fill:Boolean,open:(Entry,List<Pair<Entry,Entry?>>)->Unit) {
    val queue = remember { ArrayDeque(listOf(source)) }
    val seen = remember { mutableSetOf(source) }
    val all = remember { linkedMapOf<String,Entry>() }
    val movies = remember { mutableMapOf<String,Entry>() }
    var dates by remember { mutableStateOf<Map<String,List<Entry>>>(emptyMap()) }
    var run by remember { mutableIntStateOf(0) }
    var page by remember { mutableIntStateOf(1) }
    var busy by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf("") }
    LaunchedEffect(run) {
        busy=true; error=""
        try {
            for(i in 1..12) {
                val dir=queue.firstOrNull() ?: break
                val batch=d.list(dir,page,run>0 && page==1)
                for(e in batch.entries) {
                    if(e.dir) {
                        if(!e.name.startsWith(".") && !e.name.startsWith("@") && seen.add(e.path)) queue.addLast(e.path)
                    } else if(e.photo || e.video) {
                        all[e.path]=e
                        if(e.suffix=="mov" && e.size in 1L..18874368L) movies[e.stem]=e
                    }
                }
                if(batch.next==0) { queue.removeFirst(); page=1 } else page=batch.next
            }
        } catch(e:Exception) { error=e.message ?: "目录读取失败" }
        finally {
            val paired=all.values.filter { it.photo }.mapNotNull { movies[it.stem]?.path }.toSet()
            dates=all.values.filterNot { it.path in paired }.sortedByDescending { it.modified }
                .groupBy { it.day }.toSortedMap(reverseOrder())
            busy=false
        }
    }
    LazyVerticalGrid(columns=GridCells.Adaptive(96.dp),horizontalArrangement=Arrangement.spacedBy(2.dp),verticalArrangement=Arrangement.spacedBy(2.dp)) {
        item(span={GridItemSpan(maxLineSpan)}) {
            TextButton(enabled=!busy,onClick={queue.clear();queue.add(source);seen.clear();seen.add(source);movies.clear();all.clear();dates=emptyMap();page=1;run++}) {
                Text("刷新 · $source",maxLines=1)
            }
        }
        dates.forEach { (date,entries) ->
            item(span={GridItemSpan(maxLineSpan)}) { Text(date,Modifier.padding(10.dp),style=MaterialTheme.typography.titleMedium) }
            items(entries,key={it.path}) { e ->
                val paired=if(e.photo) movies[e.stem] else null
                Box(Modifier.aspectRatio(1f).background(MaterialTheme.colorScheme.surfaceVariant).clickable {
                    open(e,dates.values.flatten().map { it to if(it.photo) movies[it.stem] else null })
                },contentAlignment=Alignment.Center) {
                    Picture(d,e,false,fill)
                    if(e.video) Text("▶",Modifier.align(Alignment.BottomEnd).background(Color.Black.copy(alpha=.5f)),color=Color.White)
                    if(paired!=null) Text("◎",Modifier.align(Alignment.TopStart).background(Color.Black.copy(alpha=.5f)),color=Color.White)
                }
            }
        }
        item(span={GridItemSpan(maxLineSpan)}) {
            Column {
                if(error.isNotEmpty()) Text(error)
                if(busy) LinearProgressIndicator()
                else if(queue.isNotEmpty()) TextButton(onClick={run++}) {Text("继续读取目录")}
                else if(dates.isEmpty()) Text("暂无可显示的照片或视频")
            }
        }
    }
}

@Composable private fun Picture(d:Drive,e:Entry,large:Boolean,fill:Boolean) {
    var image by remember(e.key) { mutableStateOf<Bitmap?>(null) }
    var pending by remember(e.key) { mutableStateOf(e.photo) }
    LaunchedEffect(e.key,fill) {
        if(e.photo || d.thumbnail(e) != null) image=runCatching {d.bitmap(e,large,fill)}.getOrNull()
        pending=false
    }
    val b=image
    var zoom by remember(e.key) { mutableStateOf(false) }
    val picture = if(large) Modifier.fillMaxSize().pointerInput(e.key) {
        detectTapGestures(onDoubleTap={ zoom = !zoom })
    }.graphicsLayer { scaleX=if(zoom) 2f else 1f; scaleY=scaleX } else Modifier.fillMaxSize()
    if(b!=null) Image(b.asImageBitmap(),e.name,picture,contentScale=if(large) ContentScale.Fit else ContentScale.Crop)
    else if(pending) CircularProgressIndicator(Modifier.size(20.dp))
    else Text(if(large) "无法预览（上限 48 MiB）" else (if(e.video) "▶ " else "◇ ")+e.name,Modifier.padding(6.dp),maxLines=2,overflow=TextOverflow.Ellipsis,style=MaterialTheme.typography.labelSmall)
}

@Composable private fun Viewer(d:Drive,e:Entry,paired:Entry?,step:(Int)->Unit,close:()->Unit) {
    var movie by remember { mutableStateOf(if(e.video) e else null) }
    Column(Modifier.safeDrawingPadding()) {
        Row(verticalAlignment=Alignment.CenterVertically) {
            TextButton(onClick=close) {Text("关闭")}
            Text(e.name,Modifier.weight(1f),maxLines=1,overflow=TextOverflow.Ellipsis)
            if(paired!=null) TextButton(onClick={movie=if(movie==null) paired else null}) {Text(if(movie==null) "实况" else "照片")}
        }
        Box(Modifier.fillMaxSize(),contentAlignment=Alignment.Center) {
            val current=movie
            if(current!=null) AndroidView(factory={ ctx ->
                VideoView(ctx).apply {
                    setMediaController(MediaController(ctx))
                    setVideoPath(d.link(current).toString())
                    start()
                }
            },onRelease={it.stopPlayback()})
            else Box(Modifier.fillMaxSize().pointerInput(e.path) {
                var delta=0f
                detectHorizontalDragGestures(onDragStart={delta=0f}, onDragEnd={
                    if(kotlin.math.abs(delta)>60.dp.toPx()) step(if(delta<0) 1 else -1)
                }) { _, distance -> delta += distance }
            },contentAlignment=Alignment.Center) { Picture(d,e,true,false) }
        }
    }
}
