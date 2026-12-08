package app.trrn.trrn

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.provider.Settings
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.DataInputStream
import java.io.File
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.util.UUID
import java.util.concurrent.Executors
import rikka.shizuku.Shizuku

/**
 * Host side of call audio. Starts the privileged helper (CallAudioCapture)
 * through Shizuku or root, receives the call downlink from it over a
 * localhost socket and hands each 20 ms frame to Dart. Only the downlink:
 * the other direction needs the ESP32 board.
 *
 * Channels:
 *  - "trrn/audio" methods: status, requestShizuku, start {method}, stop
 *  - "trrn/audio_frames" events: ByteArray frames of the downlink
 */
class CallAudioBridge(private val context: Context, messenger: BinaryMessenger) {
    private val main = Handler(Looper.getMainLooper())
    private val writer = Executors.newSingleThreadExecutor()
    private val audioChannel = MethodChannel(messenger, "trrn/audio")
    private var frames: EventChannel.EventSink? = null

    private var server: ServerSocket? = null
    private var helperOut: OutputStream? = null
    private var rootProcess: java.lang.Process? = null
    private var shizukuConnection: ServiceConnection? = null
    private var shizukuArgs: Shizuku.UserServiceArgs? = null
    @Volatile private var streaming = false
    @Volatile private var uplinkReady = false
    @Volatile private var rootGranted = false
    @Volatile private var rootTelephonyTx = false

    init {
        EventChannel(messenger, "trrn/audio_frames").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) { frames = sink }
            override fun onCancel(arguments: Any?) { frames = null }
        })
        audioChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> result.success(status())
                "requestShizuku" -> {
                    requestShizuku()
                    result.success(null)
                }
                "probeRoot" -> {
                    Thread({
                        val info = probeRoot()
                        main.post { result.success(info) }
                    }, "trrn-root-probe").start()
                }
                "uplink" -> {
                    val data = call.argument<ByteArray>("data")
                    if (data != null && uplinkReady) sendUplink(data)
                    result.success(null)
                }
                "start" -> result.success(
                    start(
                        call.argument<String>("method") ?: "",
                        call.argument<Boolean>("quiet") ?: false,
                        call.argument<String>("number") ?: "",
                        call.argument<String>("uplinkMode") ?: "auto",
                    )
                )
                "stop" -> {
                    stop()
                    result.success(null)
                }
                "callScreen" -> {
                    callScreen(call.argument<Boolean>("show") ?: false, call.argument<String>("number") ?: "")
                    result.success(null)
                }
                "enableCompanion" -> {
                    // The user service can connect more than once; reply only once.
                    val replied = java.util.concurrent.atomic.AtomicBoolean(false)
                    enableCompanion(call.argument<String>("method") ?: "") {
                        if (replied.compareAndSet(false, true)) result.success(it)
                    }
                }
                else -> result.notImplemented()
            }
        }
        Shizuku.addRequestPermissionResultListener { _, _ -> }
    }

    // MARK: status

    private fun shizukuState(): String = try {
        when {
            !Shizuku.pingBinder() -> if (shizukuInstalled()) "not_running" else "not_installed"
            Shizuku.isPreV11() -> "too_old"
            Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED -> "no_permission"
            else -> "ready"
        }
    } catch (e: Exception) {
        "not_running"
    }

    private fun shizukuInstalled(): Boolean = try {
        context.packageManager.getPackageInfo("moe.shizuku.privileged.api", 0)
        true
    } catch (e: PackageManager.NameNotFoundException) {
        false
    }

    /** Whether an su binary exists; root access itself is only asked for when audio starts. */
    private fun rootAvailable(): Boolean =
        listOf("/system/bin/su", "/system/xbin/su", "/sbin/su", "/su/bin/su", "/debug_ramdisk/su")
            .any { File(it).exists() }

    private fun status(): Map<String, Any> = mapOf(
        "shizuku" to shizukuState(),
        "root" to rootAvailable(),
        "rootGranted" to rootGranted,
        "rootTelephonyTx" to rootTelephonyTx,
        "uplink" to uplinkReady,
        "streaming" to streaming,
    )

    private fun probeRoot(): Map<String, Any> {
        if (!rootAvailable()) {
            rootGranted = false
            rootTelephonyTx = false
            return mapOf("ok" to false, "error" to "no_su")
        }
        return try {
            val apk = context.applicationInfo.sourceDir
            val cmd = "CLASSPATH=$apk app_process /system/bin app.trrn.trrn.CallAudioProbe ${context.packageName}"
            val proc = Runtime.getRuntime().exec(arrayOf("su", "-c", cmd))
            val out = proc.inputStream.bufferedReader().readText()
            val err = proc.errorStream.bufferedReader().readText()
            val code = proc.waitFor()
            val kv = out.lines()
                .mapNotNull { line ->
                    val i = line.indexOf('=')
                    if (i > 0) line.substring(0, i) to line.substring(i + 1) else null
                }
                .toMap()
            val uid = kv["uid"]?.toIntOrNull() ?: -1
            val ok = code == 0 && uid == 0
            val tx = kv["telephony_tx"] == "1"
            rootGranted = ok
            rootTelephonyTx = tx
            Log.i(TAG, "root probe ok=$ok uid=$uid tx=$tx out=${kv["outputs"]} pcm=${kv["pcm"]} err=${err.take(200)}")
            mapOf(
                "ok" to ok,
                "uid" to uid,
                "telephonyTx" to tx,
                "outputs" to (kv["outputs"] ?: ""),
                "pcm" to (kv["pcm"] ?: ""),
                "error" to if (ok) "" else err.ifBlank { "exit $code" },
            )
        } catch (e: Exception) {
            rootGranted = false
            rootTelephonyTx = false
            Log.w(TAG, "root probe failed: $e")
            mapOf("ok" to false, "error" to (e.message ?: "failed"))
        }
    }

    private fun requestShizuku() {
        try {
            if (Shizuku.pingBinder() && Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED) {
                Shizuku.requestPermission(1)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Shizuku permission request failed: $e")
        }
    }

    // MARK: start / stop

    /** Starts capturing the call downlink with [method] ("shizuku" or "root"). */
    private var method = ""
    private var overlayNumber = ""
    private var helper: ICallAudioHelper? = null

    private fun start(method: String, quietPhone: Boolean, number: String, uplinkMode: String): Boolean {
        stop()
        this.method = method
        overlayNumber = number
        val token = UUID.randomUUID().toString()
        val socket = ServerSocket(0, 1, InetAddress.getLoopbackAddress())
        server = socket
        val port = socket.localPort
        val launched = when (method) {
            "shizuku" -> startShizuku(port, token, uplinkMode)
            "root" -> startRoot(port, token, uplinkMode)
            else -> false
        }
        if (!launched) {
            stop()
            return false
        }
        streaming = true
        Thread({ accept(socket, token, quietPhone) }, "trrn-audio-accept").start()
        return true
    }

    private fun startShizuku(port: Int, token: String, uplinkMode: String): Boolean {
        if (shizukuState() != "ready") return false
        val args = Shizuku.UserServiceArgs(ComponentName(context, CallAudioHelperService::class.java))
            .daemon(false)
            .processNameSuffix("audio")
            .debuggable(false)
            .version(1)
        val connection = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                if (binder == null || !binder.pingBinder()) return
                try {
                    helper = ICallAudioHelper.Stub.asInterface(binder)
                    helper?.start(port, "$token;$uplinkMode")
                } catch (e: Exception) {
                    Log.w(TAG, "helper start failed: $e")
                }
            }

            override fun onServiceDisconnected(name: ComponentName?) {}
        }
        shizukuArgs = args
        shizukuConnection = connection
        Shizuku.bindUserService(args, connection)
        return true
    }

    /**
     * Registers Trrn as a call companion app with Telecom (a shell command
     * that needs Shizuku or root), so TrrnInCallService gets the calls.
     */
    private fun enableCompanion(method: String, done: (Boolean) -> Unit) {
        if (TrrnInCallService.bound) return done(true)
        if (context.checkSelfPermission("android.permission.MANAGE_ONGOING_CALLS") == PackageManager.PERMISSION_GRANTED) {
            return done(true)
        }
        // Telecom binds an in-call service that shows no UI when its app holds
        // the MANAGE_ONGOING_CALLS app-op; shell (Shizuku) and root may grant it.
        val command = arrayOf(
            "sh", "-c",
            "appops set ${context.packageName} MANAGE_ONGOING_CALLS allow && " +
                "cmd telecom add-or-remove-call-companion-app ${context.packageName} 1",
        )
        when (method) {
            "root" -> {
                val ok = try {
                    Runtime.getRuntime().exec(arrayOf("su", "-c", command[2])).waitFor() == 0
                } catch (e: Exception) {
                    false
                }
                done(ok)
            }
            "shizuku" -> runShizuku(command, done)
            else -> done(false)
        }
    }

    /** Runs a shell command once through Shizuku; done(true) when it exited 0. */
    private fun runShizuku(command: Array<String>, done: (Boolean) -> Unit) {
        if (shizukuState() != "ready") return done(false)
        val args = Shizuku.UserServiceArgs(ComponentName(context, CallAudioHelperService::class.java))
            .daemon(false)
            .processNameSuffix("audio")
            .debuggable(false)
            .version(1)
        val connection = object : ServiceConnection {
            private var handled = false

            override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                if (handled) return
                handled = true
                val ok = try {
                    ICallAudioHelper.Stub.asInterface(binder).run(command) == 0
                } catch (e: Exception) {
                    Log.w(TAG, "shell command failed: $e")
                    false
                }
                Log.i(TAG, "shell command ${command.last().take(60)}: $ok")
                main.post { done(ok) }
            }

            override fun onServiceDisconnected(name: ComponentName?) {}
        }
        Shizuku.bindUserService(args, connection)
    }

    // MARK: dark call screen for board calls

    @Volatile private var callScreenWanted = false

    /**
     * The dark "call is on your other phone" screen during a call carried by
     * the board (no Shizuku audio helper then). Trrn opens it itself: from its
     * in-call service, and with "display over other apps", which Android
     * needs to let an app open a screen from the background; that is granted
     * once through Shizuku when available (or by the user in settings).
     */
    private fun callScreen(show: Boolean, number: String) {
        callScreenWanted = show
        if (!show) {
            CallOverlayActivity.close()
            return
        }
        val started = System.currentTimeMillis()
        val open = {
            if (callScreenWanted) {
                try {
                    val from: Context = TrrnInCallService.instance ?: context
                    from.startActivity(
                        Intent(context, CallOverlayActivity::class.java)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            .putExtra("number", number)
                            .putExtra("started", started)
                    )
                } catch (e: Exception) {
                    Log.w(TAG, "call screen failed: $e")
                }
            }
        }
        if (!Settings.canDrawOverlays(context) && shizukuState() == "ready") {
            runShizuku(arrayOf("sh", "-c", "appops set ${context.packageName} SYSTEM_ALERT_WINDOW allow")) { open() }
        } else if (!Settings.canDrawOverlays(context) && method == "root") {
            Thread({
                try {
                    Runtime.getRuntime().exec(
                        arrayOf("su", "-c", "appops set ${context.packageName} SYSTEM_ALERT_WINDOW allow")
                    ).waitFor()
                } catch (_: Exception) {}
                main.post { open() }
            }, "trrn-overlay-perm").start()
        } else {
            open()
        }
        // Again a moment later, in case the phone app's call screen came on top.
        main.postDelayed({ open() }, 2500)
    }

    private fun startRoot(port: Int, token: String, uplinkMode: String): Boolean = try {
        val apk = context.applicationInfo.sourceDir
        val proc = Runtime.getRuntime().exec(
            arrayOf("su", "-c", "CLASSPATH=$apk app_process /system/bin app.trrn.trrn.CallAudioMain $port $token $uplinkMode")
        )
        rootProcess = proc
        Thread({
            try {
                proc.errorStream.bufferedReader().forEachLine { line ->
                    if (line.isNotBlank()) Log.w(TAG, "root helper: $line")
                }
            } catch (_: Exception) {}
        }, "trrn-root-stderr").start()
        true
    } catch (e: Exception) {
        Log.w(TAG, "root start failed: $e")
        false
    }

    private fun accept(socket: ServerSocket, token: String, quietPhone: Boolean) {
        try {
            socket.soTimeout = 15000
            val client = socket.accept()
            client.tcpNoDelay = true
            val input = DataInputStream(client.getInputStream())
            val hello = StringBuilder()
            while (true) {
                val c = input.read()
                if (c == -1 || c == '\n'.code) break
                hello.append(c.toChar())
            }
            val parts = hello.toString().split("|")
            if (parts.firstOrNull() != token) {
                client.close()
                return
            }
            uplinkReady = parts.any { it == "uplink=1" }
            if (method == "root") {
                rootGranted = true
                if (uplinkReady) rootTelephonyTx = true
            }
            main.post {
                audioChannel.invokeMethod("state", mapOf("uplink" to uplinkReady))
            }
            helperOut = client.getOutputStream()
            if (quietPhone) {
                command('M')
                showOverlay()
            }
            Log.i(TAG, "helper connected (uplink=$uplinkReady), streaming downlink")
            val frame = ByteArray(CallAudioCapture.FRAME_BYTES)
            var received = 0
            while (streaming) {
                input.readFully(frame)
                if (++received % 250 == 0) Log.i(TAG, "downlink frames to Dart: $received, sink=${frames != null}")
                val copy = frame.copyOf()
                main.post { frames?.success(copy) }
            }
        } catch (e: Exception) {
            Log.i(TAG, "downlink stream ended: $e")
        } finally {
            main.post { if (streaming) stop() }
        }
    }

    private fun command(c: Char) {
        val out = helperOut ?: return
        writer.execute {
            try {
                out.write(c.code)
                out.flush()
            } catch (_: Exception) {
            }
        }
    }

    private fun sendUplink(pcm: ByteArray) {
        if (pcm.isEmpty() || pcm.size > 4096) return
        val out = helperOut ?: return
        val packet = ByteArray(3 + pcm.size)
        packet[0] = 'U'.code.toByte()
        packet[1] = (pcm.size and 0xff).toByte()
        packet[2] = (pcm.size shr 8).toByte()
        System.arraycopy(pcm, 0, packet, 3, pcm.size)
        writer.execute {
            try {
                out.write(packet)
                out.flush()
            } catch (_: Exception) {
            }
        }
    }

    fun stop() {
        uplinkReady = false
        val out = helperOut
        val proc = rootProcess
        val conn = shizukuConnection
        val args = shizukuArgs
        helperOut = null
        helper = null
        streaming = false
        shizukuConnection = null
        shizukuArgs = null
        rootProcess = null
        restoreVoiceVolume()
        CallOverlayActivity.close()
        try { server?.close() } catch (_: Exception) {}
        server = null
        if (out != null) {
            writer.execute {
                try {
                    out.write('m'.code)
                    out.write('Q'.code)
                    out.flush()
                    out.close()
                } catch (_: Exception) {
                }
                if (proc != null) {
                    try {
                        if (!proc.waitFor(250, java.util.concurrent.TimeUnit.MILLISECONDS)) {
                            proc.destroy()
                        }
                    } catch (_: Exception) {
                        proc.destroy()
                    }
                }
                if (conn != null && args != null) {
                    main.post {
                        try { Shizuku.unbindUserService(args, conn, true) } catch (_: Exception) {}
                    }
                }
            }
        } else {
            if (conn != null && args != null) {
                try { Shizuku.unbindUserService(args, conn, true) } catch (_: Exception) {}
            }
            proc?.destroy()
        }
    }

    /**
     * Starts the dark "call is on your other phone" screen. Android blocks a
     * background app from starting activities, so the privileged side runs
     * `am start`; again a moment later in case the phone app came to front.
     */
    private fun showOverlay() {
        val command = arrayOf(
            "am", "start", "-n", "${context.packageName}/.CallOverlayActivity",
            "--es", "number", overlayNumber,
            "--el", "started", System.currentTimeMillis().toString(),
        )
        Thread({
            for (delay in longArrayOf(0, 2500)) {
                Thread.sleep(delay)
                if (!streaming) return@Thread
                try {
                    when (method) {
                        "shizuku" -> helper?.run(command)
                        "root" -> Runtime.getRuntime()
                            .exec(arrayOf("su", "-c", command.joinToString(" ") { "'$it'" })).waitFor()
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "call screen failed: $e")
                }
            }
        }, "trrn-call-screen").start()
    }

    /**
     * Safety net if the helper died while the phone was quiet: setting the
     * voice-call volume to its own value makes Android apply it again.
     */
    private fun restoreVoiceVolume() {
        try {
            val audio = context.getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
            val stream = android.media.AudioManager.STREAM_VOICE_CALL
            audio.setStreamVolume(stream, audio.getStreamVolume(stream), 0)
        } catch (e: Exception) {
            Log.w(TAG, "restore voice volume failed: $e")
        }
    }

    companion object {
        private const val TAG = "TrrnAudio"
    }
}
