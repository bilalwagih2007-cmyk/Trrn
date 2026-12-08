package app.trrn.trrn

import android.annotation.SuppressLint
import android.content.AttributionSource
import android.content.Context
import android.content.ContextWrapper
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Build
import android.os.Looper
import android.os.Process
import android.util.Log
import java.io.DataInputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.Socket
import java.util.concurrent.ArrayBlockingQueue
import kotlin.system.exitProcess

/**
 * The part of call audio that needs more than a normal app may do. It runs
 * in a separate process as the shell user (through Shizuku) or as root, never
 * in the app process:
 * it records the call downlink (the other person's voice) with
 * MediaRecorder.AudioSource.VOICE_DOWNLINK, which shell and root may use.
 *
 * It talks to the app over a localhost socket:
 *  app <- helper: 16 kHz mono PCM16 frames, 640 bytes each (20 ms);
 *  app -> helper: 'M' keep this phone quiet and its screen off for the call,
 *                 'm' back to normal, 'Q' quit (also back to normal).
 *
 * Quiet: see [setQuiet].
 */
object CallAudioCapture {
    const val SAMPLE_RATE = 16000
    const val FRAME_BYTES = 640

    private const val TAG = "TrrnAudio"

    @Volatile private var running = false
    private var thread: Thread? = null
    private var uplinkThread: Thread? = null
    private val uplinkQueue = ArrayBlockingQueue<ByteArray>(6)

    /** A context that names the package the process really runs as (shell or root). */
    private class PrivilegedContext(base: Context) : ContextWrapper(base) {
        private val pkg = if (Process.myUid() == 0) "root" else "com.android.shell"
        override fun getPackageName(): String = pkg
        override fun getOpPackageName(): String = pkg
        override fun getApplicationContext(): Context = this

        @SuppressLint("NewApi")
        override fun getAttributionSource(): AttributionSource =
            AttributionSource.Builder(Process.myUid()).setPackageName(pkg).build()
    }

    @SuppressLint("PrivateApi", "DiscouragedPrivateApi")
    private fun systemContext(): Context {
        if (Looper.getMainLooper() == null) {
            @Suppress("DEPRECATION")
            Looper.prepareMainLooper()
        }
        val activityThread = Class.forName("android.app.ActivityThread")
        val current = activityThread.getMethod("currentActivityThread").invoke(null)
            ?: activityThread.getMethod("systemMain").invoke(null)
        return activityThread.getMethod("getSystemContext").invoke(current) as Context
    }

    /** How the other phone's voice is put into the call: auto, direct or intercept. */
    @Volatile private var uplinkMode = "auto"

    /** [token] may carry the uplink mode after a semicolon: "token;direct". */
    fun start(port: Int, token: String) {
        stop()
        val parts = token.split(';')
        uplinkMode = parts.getOrNull(1)?.takeIf { it == "auto" || it == "direct" || it == "intercept" } ?: "auto"
        running = true
        uplinkQueue.clear()
        thread = Thread({ run(port, parts[0]) }, "trrn-call-audio").apply { start() }
    }

    fun stop() {
        running = false
        thread?.interrupt()
        thread = null
        uplinkThread?.interrupt()
        uplinkThread = null
        uplinkQueue.clear()
    }

    @SuppressLint("MissingPermission")
    private fun openDownlink(context: Context): AudioRecord {
        val format = AudioFormat.Builder()
            .setSampleRate(SAMPLE_RATE)
            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .build()
        val sources = intArrayOf(
            MediaRecorder.AudioSource.VOICE_DOWNLINK,
            MediaRecorder.AudioSource.VOICE_CALL,
        )
        var lastError: Exception? = null
        if (redirectSet) (recipeExtractionRecord(context) ?: extractionRecord(context))?.let { return it }
        for (source in sources) {
            try {
                val builder = AudioRecord.Builder()
                    .setAudioSource(source)
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(FRAME_BYTES * 10)
                if (Build.VERSION.SDK_INT >= 31) builder.setContext(context)
                val record = builder.build()
                if (record.state == AudioRecord.STATE_INITIALIZED) {
                    record.startRecording()
                    if (record.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
                        Log.i(TAG, "downlink source=$source ready")
                        return record
                    }
                }
                record.release()
            } catch (e: Exception) {
                lastError = e
                Log.w(TAG, "downlink source=$source failed: $e")
            }
        }
        if (!redirectSet && Process.myUid() == 2000) extractionRecord(context)?.let { return it }
        throw lastError ?: IllegalStateException("No call downlink audio source available")
    }

    @Volatile private var redirectSet = false

    /** An AudioManager bound to the shell-named context itself (hidden constructor), for setMode. */
    private var shellAudio: AudioManager? = null
    private fun makeShellAudio(context: Context): AudioManager? = try {
        AudioManager::class.java.getConstructor(Context::class.java).newInstance(context)
    } catch (e: Throwable) {
        Log.w(TAG, "UPLINKTEST shell AudioManager failed: ${errText(e)}")
        null
    }
    private var modeThread: Thread? = null

    /** UPLINKTEST: AudioManager.getCallDownlinkExtractionAudioRecord (SDK 33+), by reflection. */
    @SuppressLint("NewApi")
    private fun extractionRecord(context: Context): AudioRecord? {
        if (Build.VERSION.SDK_INT < 33) return null
        return try {
            val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val format = AudioFormat.Builder()
                .setSampleRate(SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .build()
            val m = AudioManager::class.java.getMethod("getCallDownlinkExtractionAudioRecord", AudioFormat::class.java)
            val record = m.invoke(audio, format) as AudioRecord
            if (record.state != AudioRecord.STATE_INITIALIZED) {
                Log.w(TAG, "UPLINKTEST downlink extraction record not initialized")
                record.release()
                return null
            }
            record.startRecording()
            Log.i(TAG, "UPLINKTEST downlink source=extraction recordingState=${record.recordingState} mode=${audio.mode}")
            if (record.recordingState == AudioRecord.RECORDSTATE_RECORDING) record else { record.release(); null }
        } catch (e: Throwable) {
            Log.w(TAG, "UPLINKTEST downlink extraction failed: ${errText(e)}")
            null
        }
    }

    /** UPLINKTEST: switch to MODE_CALL_REDIRECT (5) and log anything "Redirect" in AudioManager. */
    private fun enterCallRedirect(audio: AudioManager) {
        if (Build.VERSION.SDK_INT < 33) return
        try {
            val names = (AudioManager::class.java.methods + AudioManager::class.java.declaredMethods)
                .filter { it.name.contains("Redirect", true) || it.name.contains("CallRedirection", true) }
                .map { "${it.name}(${it.parameterTypes.joinToString { t -> t.simpleName }})" }
                .distinct()
            Log.i(TAG, "UPLINKTEST redirect methods: $names")
        } catch (e: Throwable) {
            Log.w(TAG, "UPLINKTEST method scan failed: ${errText(e)}")
        }
        val before = audio.mode
        try {
            audio.mode = 5 // AudioManager.MODE_CALL_REDIRECT
            Thread.sleep(200)
            redirectSet = audio.mode == 5
            Log.i(TAG, "UPLINKTEST setMode(CALL_REDIRECT): before=$before after=${audio.mode} ok=$redirectSet")
        } catch (e: Throwable) {
            Log.w(TAG, "UPLINKTEST setMode(CALL_REDIRECT) failed: ${errText(e)}")
        }
        if (!redirectSet && shellAudio != null && shellAudio !== audio) {
            try {
                shellAudio!!.mode = 5
                Thread.sleep(200)
                redirectSet = audio.mode == 5
                Log.i(TAG, "UPLINKTEST setMode(CALL_REDIRECT) via shell AudioManager: after=${audio.mode} ok=$redirectSet")
            } catch (e: Throwable) {
                Log.w(TAG, "UPLINKTEST setMode via shell AudioManager failed: ${errText(e)}")
            }
        }
        modeThread = Thread({
            try {
                while (running) {
                    Thread.sleep(5000)
                    Log.i(TAG, "UPLINKTEST mode check: mode=${audio.mode} micMuted=${audio.isMicrophoneMute}")
                }
            } catch (_: InterruptedException) {
            }
        }, "trrn-mode-check").apply { start() }
    }

    private fun leaveCallRedirect(context: Context) {
        modeThread?.interrupt()
        modeThread = null
        if (!redirectSet) return
        redirectSet = false
        try {
            val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            @Suppress("DEPRECATION")
            val inCall = (context.getSystemService(Context.TELEPHONY_SERVICE) as? android.telephony.TelephonyManager)
                ?.callState == android.telephony.TelephonyManager.CALL_STATE_OFFHOOK
            if (audio.mode == 5) audio.mode = if (inCall) AudioManager.MODE_IN_CALL else AudioManager.MODE_NORMAL
            Log.i(TAG, "UPLINKTEST mode restored: inCall=$inCall mode=${audio.mode}")
        } catch (e: Throwable) {
            Log.w(TAG, "UPLINKTEST mode restore failed: ${errText(e)}")
        }
    }

    private fun uplinkFormat(): AudioFormat = AudioFormat.Builder()
        .setSampleRate(SAMPLE_RATE)
        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
        .build()

    private fun errText(e: Throwable): String {
        val cause = if (e is java.lang.reflect.InvocationTargetException) e.targetException ?: e else e
        return "${cause.javaClass.simpleName}: ${cause.message}"
    }

    /**
     * UPLINKTEST (shell uid only): Android 13+ system API
     * AudioManager.getCallUplinkInjectionAudioTrack, called by reflection.
     */
    @SuppressLint("NewApi")
    private fun openInjectionUplink(audio: AudioManager): AudioTrack? {
        if (Build.VERSION.SDK_INT < 33) {
            Log.i(TAG, "UPLINKTEST injection: skipped, SDK_INT=${Build.VERSION.SDK_INT} < 33")
            return null
        }
        try {
            val m = AudioManager::class.java.getMethod("isPstnCallAudioInterceptable")
            val ok = m.invoke(audio)
            Log.i(TAG, "UPLINKTEST isPstnCallAudioInterceptable=$ok")
            if (ok != true) return null
        } catch (e: Throwable) {
            Log.w(TAG, "UPLINKTEST isPstnCallAudioInterceptable failed: ${errText(e)}")
            return null
        }
        return try {
            val m = AudioManager::class.java.getMethod("getCallUplinkInjectionAudioTrack", AudioFormat::class.java)
            val track = m.invoke(audio, uplinkFormat()) as AudioTrack
            Log.i(TAG, "UPLINKTEST injection track: state=${track.state} sampleRate=${track.sampleRate} buffer=${track.bufferSizeInFrames}")
            if (track.state != AudioTrack.STATE_INITIALIZED) {
                track.release()
                return null
            }
            track.play()
            Log.i(TAG, "UPLINKTEST injection track playing: playState=${track.playState} routed=${track.routedDevice?.type}")
            track
        } catch (e: Throwable) {
            Log.w(TAG, "UPLINKTEST getCallUplinkInjectionAudioTrack failed: ${errText(e)}")
            null
        }
    }

    /**
     * Third way into the call (the one SimBridge also uses): a track with the
     * call-assistant usage (17), which Android may send into the call when the
     * other two ways are not open on this phone.
     */
    private fun openCallAssistantUplink(context: Context): AudioTrack? {
        return try {
            val builder = AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(17) // AudioAttributes.USAGE_CALL_ASSISTANT
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                .setAudioFormat(uplinkFormat())
                .setBufferSizeInBytes(FRAME_BYTES * 6)
                .setTransferMode(AudioTrack.MODE_STREAM)
            if (Build.VERSION.SDK_INT >= 31) builder.setContext(context)
            val track = builder.build()
            if (track.state != AudioTrack.STATE_INITIALIZED) {
                Log.w(TAG, "call-assistant uplink init failed")
                track.release()
                return null
            }
            track.play()
            Log.i(TAG, "uplink path=call_assistant playState=${track.playState} routed=${track.routedDevice?.type}")
            track
        } catch (e: Throwable) {
            Log.w(TAG, "call-assistant uplink failed: ${errText(e)}")
            null
        }
    }

    // ---- call-redirection attributes (hidden API, used from the shell/root process) ----

    private fun invokeInt(target: Any, name: String, value: Int) {
        target.javaClass.getMethod(name, Int::class.javaPrimitiveType).invoke(target, value)
    }

    /** CALL_REDIRECT_PSTN, read from the framework when it is there (it is 1). */
    private fun pstnRedirectValue(): Int {
        for (c in listOf(AudioAttributes::class.java, AudioManager::class.java)) {
            try {
                return c.getField("CALL_REDIRECT_PSTN").getInt(null)
            } catch (_: Throwable) {
            }
        }
        return 1
    }

    /** Android 14+: setCallRedirectionMode(int); Android 13: setForCallRedirection(). */
    private fun applyCallRedirection(builder: AudioAttributes.Builder) {
        try {
            invokeInt(builder, "setCallRedirectionMode", pstnRedirectValue())
            return
        } catch (_: NoSuchMethodException) {
        } catch (e: Throwable) {
            Log.w(TAG, "setCallRedirectionMode failed: ${errText(e)}")
        }
        try {
            builder.javaClass.getMethod("setForCallRedirection").invoke(builder)
        } catch (e: Throwable) {
            Log.w(TAG, "setForCallRedirection failed: ${errText(e)}")
        }
    }

    /**
     * Attributes of the call-assistant uplink track (record = false) or of
     * the call downlink capture (record = true), both marked for call redirection.
     */
    private fun redirectAttributes(record: Boolean): AudioAttributes? = try {
        val b = AudioAttributes.Builder()
        if (record) {
            invokeInt(b, "setInternalCapturePreset", MediaRecorder.AudioSource.VOICE_DOWNLINK)
        } else {
            b.setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            invokeInt(b, "setSystemUsage", 17) // USAGE_CALL_ASSISTANT
        }
        applyCallRedirection(b)
        b.build()
    } catch (e: Throwable) {
        Log.w(TAG, "redirect attributes failed: ${errText(e)}")
        null
    }

    /** The other side's voice, captured with call-redirection attributes and the shell-named context. */
    @SuppressLint("MissingPermission")
    private fun recipeExtractionRecord(context: Context): AudioRecord? {
        if (Build.VERSION.SDK_INT < 33) return null
        return try {
            val attrs = redirectAttributes(true) ?: return null
            val format = AudioFormat.Builder()
                .setSampleRate(SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .build()
            val builder = AudioRecord.Builder()
                .setAudioFormat(format)
                .setBufferSizeInBytes(FRAME_BYTES * 10)
            AudioRecord.Builder::class.java
                .getMethod("setAudioAttributes", AudioAttributes::class.java)
                .invoke(builder, attrs)
            if (Build.VERSION.SDK_INT >= 31) builder.setContext(context)
            val record = builder.build()
            if (record.state != AudioRecord.STATE_INITIALIZED) {
                Log.w(TAG, "redirect downlink record not initialized")
                record.release()
                return null
            }
            record.startRecording()
            Log.i(TAG, "downlink source=redirect recordingState=${record.recordingState}")
            if (record.recordingState == AudioRecord.RECORDSTATE_RECORDING) record else { record.release(); null }
        } catch (e: Throwable) {
            Log.w(TAG, "redirect downlink failed: ${errText(e)}")
            null
        }
    }

    /** The voice into the call through a call-assistant track built by hand (Android 13+). */
    private fun recipeInjectionTrack(context: Context): AudioTrack? {
        if (Build.VERSION.SDK_INT < 33) return null
        return try {
            val attrs = redirectAttributes(false) ?: return null
            val builder = AudioTrack.Builder()
                .setAudioAttributes(attrs)
                .setAudioFormat(uplinkFormat())
                .setBufferSizeInBytes(FRAME_BYTES * 6)
                .setTransferMode(AudioTrack.MODE_STREAM)
            if (Build.VERSION.SDK_INT >= 31) builder.setContext(context)
            val track = builder.build()
            if (track.state != AudioTrack.STATE_INITIALIZED) {
                Log.w(TAG, "redirect uplink track not initialized")
                track.release()
                return null
            }
            track.play()
            Log.i(TAG, "uplink path=redirect_track playState=${track.playState} routed=${track.routedDevice?.type}")
            track
        } catch (e: Throwable) {
            Log.w(TAG, "redirect uplink track failed: ${errText(e)}")
            null
        }
    }

    /** "Direct": a voice track sent straight to the modem's TELEPHONY output device. */
    private fun openDirectTelephonyTrack(context: Context, audio: AudioManager): AudioTrack? {
        var telephonyOut: AudioDeviceInfo? = null
        for (attempt in 0 until 4) {
            telephonyOut = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                .firstOrNull { it.type == AudioDeviceInfo.TYPE_TELEPHONY }
            if (telephonyOut != null) break
            if (attempt < 3) Thread.sleep(150)
        }
        val types = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).map { "${it.type}:${it.productName}" }
        Log.i(TAG, "uplink direct: outputs=$types hasTelephony(18)=${telephonyOut != null}")
        if (telephonyOut == null) return null
        return try {
            val builder = AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                .setAudioFormat(uplinkFormat())
                .setBufferSizeInBytes(FRAME_BYTES * 6)
                .setTransferMode(AudioTrack.MODE_STREAM)
            if (Build.VERSION.SDK_INT >= 31) builder.setContext(context)
            val track = builder.build()
            if (track.state != AudioTrack.STATE_INITIALIZED) {
                Log.w(TAG, "uplink direct: track init failed")
                track.release()
                return null
            }
            val preferredOk = track.setPreferredDevice(telephonyOut)
            track.play()
            Log.i(TAG, "uplink direct: preferredOk=$preferredOk routed=${track.routedDevice?.type}")
            if (!preferredOk) {
                track.stop()
                track.release()
                null
            } else {
                track
            }
        } catch (e: Exception) {
            Log.w(TAG, "uplink direct failed: ${errText(e)}")
            null
        }
    }

    /** "Intercept": the call-redirection way (Android 13+). The mode is set once the track exists. */
    private fun openInterceptTrack(context: Context, audio: AudioManager): AudioTrack? {
        val track = recipeInjectionTrack(context) ?: openInjectionUplink(shellAudio ?: audio)
        if (track != null) enterCallRedirect(audio)
        return track
    }

    private fun openTelephonyUplink(context: Context): AudioTrack? {
        val uid = Process.myUid()
        if (uid != 0 && uid != 2000) return null
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return null
        if (uid == 0) {
            return openDirectTelephonyTrack(context, audio) ?: openCallAssistantUplink(context)
        }
        Log.i(TAG, "UPLINKTEST start: uid=$uid SDK_INT=${Build.VERSION.SDK_INT} mode=$uplinkMode audioMode=${audio.mode}")
        shellAudio = makeShellAudio(context)
        val order = when (uplinkMode) {
            "direct" -> listOf("direct")
            "intercept" -> listOf("intercept")
            else -> listOf("direct", "intercept")
        }
        for (step in order) {
            val track = if (step == "direct") openDirectTelephonyTrack(context, audio) else openInterceptTrack(context, audio)
            if (track != null) {
                Log.i(TAG, "UPLINKTEST path=$step")
                return track
            }
            Log.i(TAG, "UPLINKTEST path=$step: not available")
        }
        return null
    }

    @SuppressLint("MissingPermission")
    private fun run(port: Int, token: String) {
        var record: AudioRecord? = null
        var uplink: AudioTrack? = null
        var socket: Socket? = null
        try {
            val context = PrivilegedContext(systemContext())
            uplink = openTelephonyUplink(context)
            var uplinkTries = 0
            while (uplink == null && running && uplinkTries < 3) {
                // The call's audio may not be switched on yet: try again shortly.
                Thread.sleep(400)
                uplinkTries++
                uplink = openTelephonyUplink(context)
            }
            if (uplink != null) {
                val track = uplink
                uplinkThread = Thread({
                    var written = 0L
                    var errors = 0L
                    var lastError = 0
                    var lastLog = System.currentTimeMillis()
                    var maxPeak = 0
                    var silent = 0L
                    var beeped = true // test beeps off: they would be heard by the caller
                    try {
                        while (running) {
                            val pcm = uplinkQueue.take()
                            if (!beeped && Process.myUid() == 2000) {
                                // UPLINKTEST: first iPhone frame = call active. Inject a
                                // known pattern (3 x 0.5 s 1 kHz beeps) so the far end can
                                // say whether the injected track reaches the network at all.
                                beeped = true
                                val tone = testBeeps()
                                var off = 0
                                var bad = 0
                                while (off < tone.size && running) {
                                    val n = track.write(tone, off, minOf(FRAME_BYTES, tone.size - off), AudioTrack.WRITE_BLOCKING)
                                    if (n < 0) { bad++; break }
                                    off += n
                                }
                                Log.i(TAG, "UPLINKTEST beeps injected: bytes=$off/${tone.size} errors=$bad micMuted=${(systemContext().getSystemService(Context.AUDIO_SERVICE) as? AudioManager)?.isMicrophoneMute}")
                                uplinkQueue.clear()
                                continue
                            }
                            val p = peak(pcm)
                            if (p > maxPeak) maxPeak = p
                            if (p < 50) silent++
                            val n = track.write(pcm, 0, pcm.size, AudioTrack.WRITE_BLOCKING)
                            if (n < 0) { errors++; lastError = n } else written++
                            val now = System.currentTimeMillis()
                            if (now - lastLog >= 5000) {
                                lastLog = now
                                Log.i(TAG, "UPLINKTEST writer: framesWritten=$written writeErrors=$errors lastError=$lastError playState=${track.playState} iphoneMaxPeak=$maxPeak silentFrames=$silent")
                                maxPeak = 0
                                silent = 0
                            }
                        }
                    } catch (_: InterruptedException) {
                    } catch (e: Exception) {
                        Log.w(TAG, "uplink writer stopped: $e")
                    }
                    Log.i(TAG, "UPLINKTEST writer end: framesWritten=$written writeErrors=$errors lastError=$lastError")
                }, "trrn-call-uplink").apply { start() }
            } else if (Process.myUid() == 2000) {
                Log.i(TAG, "UPLINKTEST result: no uplink path (uplink=0)")
            }

            socket = Socket(InetAddress.getLoopbackAddress(), port)
            socket.tcpNoDelay = true
            val out: OutputStream = socket.getOutputStream()
            val uplinkFlag = if (uplink != null) 1 else 0
            out.write("$token|uplink=$uplinkFlag\n".toByteArray())
            out.flush()
            listenForCommands(DataInputStream(socket.getInputStream()))

            record = openDownlink(context)
            Log.i(TAG, "capturing call downlink, state=${record.recordingState}, uplink=$uplinkFlag")
            val frame = ByteArray(FRAME_BYTES)
            var sent = 0
            while (running) {
                var read = 0
                while (read < FRAME_BYTES && running) {
                    val n = record.read(frame, read, FRAME_BYTES - read)
                    if (n <= 0) break
                    read += n
                }
                if (read == FRAME_BYTES) {
                    out.write(frame)
                    if (++sent % 250 == 0) Log.i(TAG, "sent $sent frames, peak ${peak(frame)}")
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "call audio stopped: $e")
        } finally {
            running = false
            setQuiet(false)
            try { leaveCallRedirect(PrivilegedContext(systemContext())) } catch (_: Throwable) {}
            uplinkThread?.interrupt()
            uplinkThread = null
            try { uplink?.stop() } catch (_: Exception) {}
            uplink?.release()
            try { record?.stop() } catch (_: Exception) {}
            record?.release()
            try { socket?.close() } catch (_: Exception) {}
        }
    }

    /** UPLINKTEST: 3 x (0.5 s 1 kHz tone + 0.5 s silence), 16 kHz mono PCM16. */
    private fun testBeeps(): ByteArray {
        val samples = SAMPLE_RATE * 3
        val out = ByteArray(samples * 2)
        for (i in 0 until samples) {
            val inBeep = (i % SAMPLE_RATE) < SAMPLE_RATE / 2
            val v = if (inBeep) (12000 * kotlin.math.sin(2 * Math.PI * 1000 * i / SAMPLE_RATE)).toInt() else 0
            out[2 * i] = (v and 0xff).toByte()
            out[2 * i + 1] = ((v shr 8) and 0xff).toByte()
        }
        return out
    }

    private fun peak(frame: ByteArray): Int {
        var max = 0
        for (i in 0 until frame.size / 2) {
            val v = (frame[2 * i].toInt() and 0xff) or (frame[2 * i + 1].toInt() shl 8)
            max = maxOf(max, kotlin.math.abs(v.toShort().toInt()))
        }
        return max
    }

    private fun listenForCommands(input: DataInputStream) {
        Thread({
            try {
                while (running) {
                    when (input.read()) {
                        -1, 'Q'.code -> {
                            running = false
                            return@Thread
                        }
                        'M'.code -> setQuiet(true)
                        'm'.code -> setQuiet(false)
                        'U'.code -> {
                            val lo = input.read()
                            val hi = input.read()
                            if (lo < 0 || hi < 0) {
                                running = false
                                return@Thread
                            }
                            val len = lo or (hi shl 8)
                            if (len <= 0 || len > 4096) {
                                running = false
                                return@Thread
                            }
                            val pcm = ByteArray(len)
                            input.readFully(pcm)
                            while (!uplinkQueue.offer(pcm)) {
                                uplinkQueue.poll()
                            }
                        }
                    }
                }
            } catch (_: Exception) {
                running = false
            }
        }, "trrn-call-audio-commands").start()
    }

    // MARK: quiet phone

    @Volatile private var quiet = false
    private var quietThread: Thread? = null
    private var savedIndex = -1
    private var rangeMin = 1
    private var rangeMax = 8

    private fun shell(command: String): String = try {
        val p = Runtime.getRuntime().exec(arrayOf("sh", "-c", command))
        val out = p.inputStream.bufferedReader().readText()
        p.waitFor()
        out
    } catch (e: Exception) {
        ""
    }

    /**
     * Quiet: Samsung's call audio ignores the audio-policy volume (index 0
     * there still played at full level: the HAL kept "voice volume index 8"),
     * and only follows the voice-call volume set through Android's audio
     * service, whose lowest step is 1. So the call volume is held at that
     * lowest step for the call (re-applied if something raises it), and the
     * user's own volume is put back afterwards. VOICE_DOWNLINK is captured
     * before that volume, so the other phone still gets full level.
     */
    @Synchronized
    private fun setQuiet(on: Boolean) {
        if (on == quiet) return
        quiet = on
        if (on) {
            val info = shell("cmd media_session volume --stream 0 --get")
            Regex("volume is (\\d+) in range \\[(\\d+)\\.\\.(\\d+)\\]").find(info)?.groupValues?.let {
                savedIndex = it[1].toInt()
                rangeMin = it[2].toInt()
                rangeMax = it[3].toInt()
            }
            Log.i(TAG, "quiet on (voice-call index $savedIndex in $rangeMin..$rangeMax)")
            quietThread = Thread({
                while (quiet) {
                    val now = Regex("volume is (\\d+)").find(shell("cmd media_session volume --stream 0 --get"))
                        ?.groupValues?.get(1)?.toIntOrNull()
                    if (now != rangeMin) shell("cmd media_session volume --stream 0 --set $rangeMin")
                    try { Thread.sleep(1000) } catch (_: InterruptedException) { break }
                }
            }, "trrn-quiet").apply { start() }
        } else {
            quietThread?.interrupt()
            quietThread = null
            if (savedIndex > 0) shell("cmd media_session volume --stream 0 --set $savedIndex")
            Log.i(TAG, "quiet off (voice-call index $savedIndex)")
        }
    }

    /** Entry point when started as root: `su -c "CLASSPATH=<apk> app_process /system/bin app.trrn.trrn.CallAudioMain <port> <token>"`. */
    @JvmStatic
    fun main(args: Array<String>) {
        if (args.size < 2) exitProcess(2)
        start(args[0].toInt(), if (args.size > 2) args[1] + ";" + args[2] else args[1])
        thread?.join()
        exitProcess(0)
    }

    /** Probes root permissions, call companion setup, and Telephony TX availability. */
    @JvmStatic
    fun probe(pkg: String) {
        val uid = Process.myUid()
        if (uid == 0 && pkg.isNotEmpty()) {
            shell(
                "appops set $pkg MANAGE_ONGOING_CALLS allow && " +
                    "cmd telecom add-or-remove-call-companion-app $pkg 1 && " +
                    "appops set $pkg SYSTEM_ALERT_WINDOW allow"
            )
        }
        val context = PrivilegedContext(systemContext())
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        val outs = audio?.getDevices(AudioManager.GET_DEVICES_OUTPUTS)?.toList().orEmpty()
        val hasTx = outs.any { it.type == AudioDeviceInfo.TYPE_TELEPHONY }
        val outList = outs.joinToString(",") { "${it.type}:${it.productName}" }
        val pcm = shell("grep -iE 'incall|voice|call|modem|mm' /proc/asound/pcm 2>/dev/null | head -n 6 | tr '\\n' ';'")
        println("uid=$uid")
        println("telephony_tx=${if (hasTx) 1 else 0}")
        println("outputs=$outList")
        if (pcm.isNotBlank()) println("pcm=$pcm")
    }
}

/** Root entry point (a class with a static main for app_process). */
object CallAudioMain {
    @JvmStatic
    fun main(args: Array<String>) = CallAudioCapture.main(args)
}

/** Root diagnostic probe entry point. */
object CallAudioProbe {
    @JvmStatic
    fun main(args: Array<String>) {
        CallAudioCapture.probe(args.firstOrNull() ?: "")
        exitProcess(0)
    }
}

/** Shizuku user service: Shizuku starts it in a process running as the shell user. */
class CallAudioHelperService() : ICallAudioHelper.Stub() {
    @Suppress("unused")
    constructor(context: Context) : this()

    override fun destroy() {
        CallAudioCapture.stop()
        exitProcess(0)
    }

    override fun start(port: Int, token: String) = CallAudioCapture.start(port, token)

    override fun stop() = CallAudioCapture.stop()

    override fun run(command: Array<String>): Int = try {
        Runtime.getRuntime().exec(command).waitFor()
    } catch (e: Exception) {
        Log.w("TrrnAudio", "run failed: $e")
        -1
    }
}
