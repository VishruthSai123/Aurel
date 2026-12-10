package ai.aurel.aurel

import android.Manifest
import android.app.Activity
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.ToneGenerator
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import kotlin.math.max
import kotlin.math.sqrt

/**
 * The real Android audio/Bluetooth adapter used by the AUREL device screens.
 *
 * This deliberately avoids claims that Android cannot back up:
 * - It reports the active AudioManager route and input devices.
 * - Mic routing is verified only after a real AudioRecord probe.
 * - Battery is best-effort via BluetoothDevice.getBatteryLevel().
 * - ANC, gestures and firmware are not exposed for generic TWS.
 */
class AurelAudioPlugin(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    private val context: Context = activity.applicationContext
    private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val bluetoothManager = context.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
    private val handler = Handler(Looper.getMainLooper())

    private val methodChannel = MethodChannel(messenger, METHOD_CHANNEL)
    private val eventChannel = EventChannel(messenger, EVENT_CHANNEL)

    private var eventSink: EventChannel.EventSink? = null
    private var deviceCallback: AudioDeviceCallback? = null
    private var routeReceiver: BroadcastReceiver? = null
    private var focusRequest: AudioFocusRequest? = null

    @Volatile private var micRunning = false
    private var micThread: Thread? = null
    private var micRecord: AudioRecord? = null
    private var previousMode = AudioManager.MODE_NORMAL
    private var previousSpeaker = false
    private var previousSco = false

    @Volatile private var noteRecording = false
    private var noteThread: Thread? = null
    private var noteRecord: AudioRecord? = null
    private var noteFile: File? = null
    private var noteStartedAt = 0L
    @Volatile private var noteDurationSeconds = 0
    @Volatile private var noteError: String? = null

    fun register() {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getSnapshot" -> result.success(snapshot())
            "startMicTest" -> startMicTest(result)
            "stopMicTest" -> {
                stopMicTest()
                result.success(true)
            }
            "startRecording" -> startNoteRecording(call, result)
            "stopRecording" -> stopNoteRecording(result)
            "isCallActive" -> result.success(isTelephonyCallActive())
            "deleteRecording" -> {
                val path = call.argument<String>("path")
                val file = path?.let { File(it) }
                if (file != null &&
                    file.exists() &&
                    file.absolutePath.startsWith(context.cacheDir.absolutePath)
                ) {
                    file.delete()
                }
                result.success(true)
            }
            "playTestTone" -> {
                playTestTone()
                result.success(true)
            }
            "requestAudioFocus" -> result.success(requestVoiceFocus())
            "abandonAudioFocus" -> {
                abandonVoiceFocus()
                result.success(true)
            }
            "openBluetoothSettings" -> {
                try {
                    val intent = Intent(Settings.ACTION_BLUETOOTH_SETTINGS)
                    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    context.startActivity(intent)
                    result.success(true)
                } catch (error: Exception) {
                    result.error("OPEN_SETTINGS_FAILED", error.message, null)
                }
            }
            else -> result.notImplemented()
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        registerRouteObservers()
        emit(mapOf("type" to "routeChanged", "snapshot" to snapshot()))
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
        unregisterRouteObservers()
        stopMicTest()
        noteRecording = false
        abandonVoiceFocus()
    }

    // ---------------------------------------------------------------------
    // Route observation
    // ---------------------------------------------------------------------

    private fun registerRouteObservers() {
        if (deviceCallback == null) {
            val callback = object : AudioDeviceCallback() {
                override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
                    emitRouteChanged()
                }

                override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
                    emitRouteChanged()
                }
            }
            deviceCallback = callback
            audioManager.registerAudioDeviceCallback(callback, handler)
        }

        if (routeReceiver == null) {
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    emitRouteChanged()
                    if (intent?.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) {
                        emit(mapOf("type" to "audioBecomingNoisy"))
                    }
                }
            }
            routeReceiver = receiver
            val filter = IntentFilter().apply {
                addAction(android.bluetooth.BluetoothHeadset.ACTION_CONNECTION_STATE_CHANGED)
                addAction(android.bluetooth.BluetoothA2dp.ACTION_CONNECTION_STATE_CHANGED)
                addAction(AudioManager.ACTION_SCO_AUDIO_STATE_UPDATED)
                addAction(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
                addAction(Intent.ACTION_HEADSET_PLUG)
            }
            ContextCompat.registerReceiver(
                context,
                receiver,
                filter,
                ContextCompat.RECEIVER_NOT_EXPORTED,
            )
        }
    }

    private fun unregisterRouteObservers() {
        deviceCallback?.let {
            try {
                audioManager.unregisterAudioDeviceCallback(it)
            } catch (_: Exception) {
            }
        }
        deviceCallback = null
        routeReceiver?.let {
            try {
                context.unregisterReceiver(it)
            } catch (_: Exception) {
            }
        }
        routeReceiver = null
    }

    private fun emitRouteChanged() {
        emit(mapOf("type" to "routeChanged", "snapshot" to snapshot()))
    }

    private fun emit(event: Map<String, Any?>) {
        activity.runOnUiThread {
            try {
                eventSink?.success(event)
            } catch (_: Exception) {
            }
        }
    }

    // ---------------------------------------------------------------------
    // Snapshot
    // ---------------------------------------------------------------------

    private fun snapshot(): Map<String, Any?> {
        val outputs = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        val inputs = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)

        val bluetoothOutput = outputs.firstOrNull { isBluetoothType(it.type) }
        val wiredOutput = outputs.firstOrNull {
            it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES
        }
        val usbOutput = outputs.firstOrNull {
            it.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
                it.type == AudioDeviceInfo.TYPE_USB_DEVICE ||
                (Build.VERSION.SDK_INT >= 31 && it.type == AudioDeviceInfo.TYPE_USB_ACCESSORY)
        }
        val speakerOutput = outputs.firstOrNull {
            it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
        }

        val bluetoothInput = inputs.firstOrNull { isBluetoothInputType(it.type) }
        val wiredInput = inputs.firstOrNull {
            it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET
        }
        val usbInput = inputs.firstOrNull {
            it.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
                it.type == AudioDeviceInfo.TYPE_USB_DEVICE
        }

        val route = when {
            bluetoothOutput != null -> "bluetooth"
            wiredOutput != null -> "wired"
            usbOutput != null -> "usb"
            speakerOutput != null -> "speaker"
            else -> "none"
        }
        val connected = route == "bluetooth" || route == "wired" || route == "usb"
        val activeName = when (route) {
            "bluetooth" -> safeName(bluetoothOutput, "Bluetooth audio")
            "wired" -> safeName(wiredOutput, "Wired headset")
            "usb" -> safeName(usbOutput, "USB audio")
            else -> "Phone speaker"
        }
        val inputName = when {
            bluetoothInput != null -> safeName(bluetoothInput, "Bluetooth mic")
            wiredInput != null -> safeName(wiredInput, "Wired mic")
            usbInput != null -> safeName(usbInput, "USB mic")
            else -> "Phone mic"
        }
        val inputRoute = when {
            bluetoothInput != null -> "Bluetooth mic"
            wiredInput != null -> "Wired mic"
            usbInput != null -> "USB mic"
            else -> "Phone mic"
        }
        val link = when (route) {
            "bluetooth" -> bluetoothProfileSummary() ?: if (audioManager.isBluetoothScoOn) {
                "Bluetooth · HFP"
            } else {
                "Bluetooth · A2DP"
            }
            "wired" -> "Wired"
            "usb" -> "USB audio"
            else -> "Built-in"
        }

        return mapOf(
            "route" to route,
            "connected" to connected,
            "name" to activeName,
            "link" to link,
            "battery" to bluetoothBattery(),
            "inputName" to inputName,
            "inputRoute" to inputRoute,
            "bluetoothPermissionDenied" to !hasBluetoothConnectPermission(),
            "isScoOn" to audioManager.isBluetoothScoOn,
            "isSpeakerphoneOn" to audioManager.isSpeakerphoneOn,
            "audioMode" to audioModeName(audioManager.mode),
            "source" to "android",
            "timestamp" to System.currentTimeMillis(),
            "outputs" to outputs.map { deviceMap(it) },
            "inputs" to inputs.map { deviceMap(it) },
        )
    }

    private fun deviceMap(device: AudioDeviceInfo): Map<String, Any?> = mapOf(
        "id" to device.id,
        "name" to (device.productName?.toString() ?: "Unknown"),
        "type" to deviceTypeName(device.type),
        "isSource" to device.isSource,
    )

    private fun safeName(device: AudioDeviceInfo?, fallback: String): String {
        val name = device?.productName?.toString()?.trim().orEmpty()
        return if (name.isEmpty()) fallback else name
    }

    private fun isBluetoothType(type: Int): Boolean {
        return type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
            type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
            (Build.VERSION.SDK_INT >= 31 && type == AudioDeviceInfo.TYPE_BLE_HEADSET) ||
            (Build.VERSION.SDK_INT >= 31 && type == AudioDeviceInfo.TYPE_BLE_SPEAKER)
    }

    private fun isBluetoothInputType(type: Int): Boolean {
        return type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
            (Build.VERSION.SDK_INT >= 31 && type == AudioDeviceInfo.TYPE_BLE_HEADSET)
    }

    private fun deviceTypeName(type: Int): String = when (type) {
        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
        AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "earpiece"
        AudioDeviceInfo.TYPE_BUILTIN_MIC -> "phone_mic"
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "bluetooth_a2dp"
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "bluetooth_sco"
        AudioDeviceInfo.TYPE_WIRED_HEADSET -> "wired_headset"
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "wired_headphones"
        AudioDeviceInfo.TYPE_USB_HEADSET -> "usb_headset"
        AudioDeviceInfo.TYPE_USB_DEVICE -> "usb"
        else -> "type_$type"
    }

    private fun audioModeName(mode: Int): String = when (mode) {
        AudioManager.MODE_IN_COMMUNICATION -> "communication"
        AudioManager.MODE_IN_CALL -> "call"
        AudioManager.MODE_RINGTONE -> "ringtone"
        AudioManager.MODE_NORMAL -> "normal"
        else -> "mode_$mode"
    }

    private fun hasBluetoothConnectPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        return ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.BLUETOOTH_CONNECT,
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun bluetoothProfileSummary(): String? {
        if (!hasBluetoothConnectPermission()) return null
        return try {
            val adapter = bluetoothManager.adapter ?: return null
            val a2dp = adapter.getProfileConnectionState(BluetoothProfile.A2DP) ==
                BluetoothProfile.STATE_CONNECTED
            val hfp = adapter.getProfileConnectionState(BluetoothProfile.HEADSET) ==
                BluetoothProfile.STATE_CONNECTED
            when {
                a2dp && hfp -> "A2DP + HFP"
                a2dp -> "A2DP"
                hfp -> "HFP"
                else -> null
            }
        } catch (_: SecurityException) {
            null
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Android does not expose a universal TWS battery API. Most headsets
     * expose it over a proprietary GATT service. Show "not reported" rather
     * than inventing a number.
     */
    private fun bluetoothBattery(): Int? {
        return null
    }

    // ---------------------------------------------------------------------
    // Real microphone probe
    // ---------------------------------------------------------------------

    private fun startMicTest(result: MethodChannel.Result) {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO)
            != PackageManager.PERMISSION_GRANTED
        ) {
            result.error("PERMISSION_DENIED", "Microphone permission is required.", null)
            return
        }
        if (isTelephonyCallActive()) {
            result.error(
                "CALL_ACTIVE",
                "A phone call is active. End it before testing the microphone.",
                null,
            )
            return
        }
        if (micRunning) {
            result.success(true)
            return
        }
        requestVoiceFocus()
        previousMode = audioManager.mode
        previousSpeaker = audioManager.isSpeakerphoneOn
        previousSco = audioManager.isBluetoothScoOn

        micThread = Thread {
            var record: AudioRecord? = null
            try {
                audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
                @Suppress("DEPRECATION")
                run {
                    audioManager.isSpeakerphoneOn = false
                }
                val hasScoDevice = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)
                    .any { isBluetoothInputType(it.type) }
                if (hasScoDevice) {
                    @Suppress("DEPRECATION")
                    try {
                        audioManager.startBluetoothSco()
                        @Suppress("DEPRECATION")
                        audioManager.isBluetoothScoOn = true
                    } catch (_: Exception) {
                    }
                    Thread.sleep(280)
                }

                val minBuffer = AudioRecord.getMinBufferSize(
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                )
                val bufferSize = max(minBuffer, 4096)

                record = createRecord(bufferSize, MediaRecorder.AudioSource.VOICE_COMMUNICATION)
                    ?: createRecord(bufferSize, MediaRecorder.AudioSource.MIC)
                if (record == null || record.state != AudioRecord.STATE_INITIALIZED) {
                    emit(mapOf("type" to "micError", "message" to "Could not initialise the microphone."))
                    cleanupMic(record, restore = true)
                    return@Thread
                }

                micRecord = record
                micRunning = true
                record.startRecording()
                val routeDevice = routedInput(record)
                emit(mapOf("type" to "micStarted", "route" to routeDevice))

                val samples = ShortArray(bufferSize)
                var lastEmit = 0L
                while (micRunning) {
                    val read = record.read(samples, 0, samples.size)
                    if (read > 0) {
                        var sumSquares = 0.0
                        var peak = 0
                        for (index in 0 until read) {
                            val value = samples[index].toInt()
                            sumSquares += value.toDouble() * value
                            peak = max(peak, kotlin.math.abs(value))
                        }
                        val rms = sqrt(sumSquares / read)
                        val level = (sqrt(rms) / 90.0).coerceIn(0.0, 1.0)
                        val now = System.currentTimeMillis()
                        if (now - lastEmit > 80) {
                            lastEmit = now
                            emit(
                                mapOf(
                                    "type" to "micLevel",
                                    "level" to level,
                                    "peak" to (peak / 32767.0),
                                    "route" to routeDevice,
                                ),
                            )
                        }
                    } else if (read < 0) {
                        emit(mapOf("type" to "micError", "message" to "Microphone read failed ($read)."))
                        break
                    }
                }
            } catch (error: SecurityException) {
                emit(mapOf("type" to "micError", "message" to "Microphone permission was revoked."))
            } catch (error: Exception) {
                emit(mapOf("type" to "micError", "message" to (error.message ?: "Microphone test failed.")))
            } finally {
                cleanupMic(record, restore = true)
            }
        }.also { it.start() }
        result.success(true)
    }

    private fun createRecord(bufferSize: Int, source: Int): AudioRecord? {
        return try {
            val record = AudioRecord(
                source,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                bufferSize,
            )
            if (record.state == AudioRecord.STATE_INITIALIZED) record else {
                record.release()
                null
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun routedInput(record: AudioRecord): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return "Unknown input"
        return try {
            record.routedDevice?.let { route ->
                val name = route.productName?.toString()?.trim().orEmpty()
                when {
                    isBluetoothInputType(route.type) -> if (name.isEmpty()) "Bluetooth mic" else name
                    route.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ->
                        if (name.isEmpty()) "Wired mic" else name
                    route.type == AudioDeviceInfo.TYPE_BUILTIN_MIC -> "Phone mic"
                    name.isEmpty() -> "Unknown input"
                    else -> name
                }
            } ?: "Unknown input"
        } catch (_: Exception) {
            "Unknown input"
        }
    }

    private fun stopMicTest() {
        micRunning = false
        val record = micRecord
        micRecord = null
        try {
            record?.stop()
        } catch (_: Exception) {
        }
        try {
            record?.release()
        } catch (_: Exception) {
        }
        restoreAudioRoute()
        abandonVoiceFocus()
        emit(mapOf("type" to "micStopped"))
    }

    private fun cleanupMic(record: AudioRecord?, restore: Boolean) {
        micRunning = false
        try {
            record?.stop()
        } catch (_: Exception) {
        }
        try {
            record?.release()
        } catch (_: Exception) {
        }
        micRecord = null
        if (restore) {
            restoreAudioRoute()
            abandonVoiceFocus()
        }
        emit(mapOf("type" to "micStopped"))
    }

    // ---------------------------------------------------------------------
    // Real voice-note recording (16 kHz mono WAV in the app cache)
    // ---------------------------------------------------------------------

    private fun startNoteRecording(call: MethodCall, result: MethodChannel.Result) {
        val fastStart = call.argument<Boolean>("fastStart") ?: false
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO)
            != PackageManager.PERMISSION_GRANTED
        ) {
            result.error("PERMISSION_DENIED", "Microphone permission is required.", null)
            return
        }
        if (isTelephonyCallActive()) {
            result.error(
                "CALL_ACTIVE",
                "A phone call is active. End it before recording a voice note.",
                null,
            )
            return
        }
        if (noteRecording) {
            result.success(true)
            return
        }
        if (noteThread?.isAlive == true) {
            result.error("RECORDING_BUSY", "The previous recording is still finishing.", null)
            return
        }
        if (micRunning) stopMicTest()

        requestVoiceFocus()
        previousMode = audioManager.mode
        previousSpeaker = audioManager.isSpeakerphoneOn
        previousSco = audioManager.isBluetoothScoOn
        noteError = null
        noteStartedAt = 0L
        noteDurationSeconds = 0
        val file = File(context.cacheDir, "aurel_note_${System.currentTimeMillis()}.wav")
        noteFile = file
        noteRecording = true

        noteThread = Thread {
            var record: AudioRecord? = null
            var output: FileOutputStream? = null
            try {
                audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
                @Suppress("DEPRECATION")
                audioManager.isSpeakerphoneOn = false
                val hasScoDevice = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)
                    .any { isBluetoothInputType(it.type) }
                if (hasScoDevice) {
                    @Suppress("DEPRECATION")
                    try {
                        audioManager.startBluetoothSco()
                        @Suppress("DEPRECATION")
                        audioManager.isBluetoothScoOn = true
                    } catch (_: Exception) {
                    }
                    // Push-to-talk needs the first word. Eyes asks for a fast
                    // start and accepts a shorter SCO settle window; voice
                    // notes keep the longer route-stabilisation delay.
                    Thread.sleep(if (fastStart) 80 else 280)
                }

                val minBuffer = AudioRecord.getMinBufferSize(
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                )
                val bufferSize = max(minBuffer, 4096)
                record = createRecord(bufferSize, MediaRecorder.AudioSource.VOICE_COMMUNICATION)
                    ?: createRecord(bufferSize, MediaRecorder.AudioSource.MIC)
                if (record == null || record.state != AudioRecord.STATE_INITIALIZED) {
                    noteError = "Could not initialise the microphone."
                    return@Thread
                }

                noteRecord = record
                noteStartedAt = System.currentTimeMillis()
                output = FileOutputStream(file)
                output.write(wavHeader(0))
                record.startRecording()
                emit(mapOf("type" to "recordingStarted"))

                val samples = ShortArray(bufferSize)
                val bytes = ByteArray(bufferSize * 2)
                var lastCallCheck = 0L
                while (noteRecording) {
                    val read = record.read(samples, 0, samples.size)
                    if (read > 0) {
                        for (index in 0 until read) {
                            val value = samples[index].toInt()
                            bytes[index * 2] = (value and 0xff).toByte()
                            bytes[index * 2 + 1] = ((value shr 8) and 0xff).toByte()
                        }
                        output.write(bytes, 0, read * 2)
                    } else if (read < 0) {
                        noteError = "Microphone read failed ($read)."
                        break
                    }
                    val now = System.currentTimeMillis()
                    if (now - lastCallCheck > 500) {
                        lastCallCheck = now
                        if (isTelephonyCallActive()) {
                            noteError = "A phone call interrupted the recording."
                            break
                        }
                    }
                    if (now - noteStartedAt > 5 * 60 * 1000) {
                        noteRecording = false
                    }
                }
            } catch (error: SecurityException) {
                noteError = "Microphone permission was revoked."
            } catch (error: Exception) {
                noteError = error.message ?: "Voice-note recording failed."
            } finally {
                noteRecording = false
                try {
                    record?.stop()
                } catch (_: Exception) {
                }
                try {
                    record?.release()
                } catch (_: Exception) {
                }
                noteRecord = null
                try {
                    output?.flush()
                    output?.close()
                } catch (_: Exception) {
                }
                if (noteError == null) {
                    val dataBytes = (file.length() - 44).coerceAtLeast(0).toInt()
                    if (dataBytes > 0) {
                        noteDurationSeconds = (dataBytes / 32000).coerceAtLeast(1)
                        try {
                            RandomAccessFile(file, "rw").use { raf ->
                                raf.seek(0)
                                raf.write(wavHeader(dataBytes))
                            }
                        } catch (error: Exception) {
                            noteError = error.message ?: "Could not finalise the recording."
                        }
                    } else {
                        noteError = "No audio was recorded."
                    }
                }
                if (noteError != null) {
                    file.delete()
                }
                restoreAudioRoute()
                abandonVoiceFocus()
                emit(mapOf("type" to "recordingStopped", "error" to noteError))
                noteThread = null
            }
        }.also { it.start() }
        result.success(true)
    }

    private fun stopNoteRecording(result: MethodChannel.Result) {
        val thread = noteThread
        if (!noteRecording && thread == null) {
            val existing = noteFile
            if (existing != null && existing.exists() && existing.length() > 44) {
                result.success(
                    mapOf(
                        "path" to existing.absolutePath,
                        "duration_seconds" to noteDurationSeconds.coerceAtLeast(1),
                        "bytes" to existing.length(),
                    ),
                )
            } else {
                result.error("NOT_RECORDING", "No voice-note recording is active.", null)
            }
            return
        }
        noteRecording = false
        Thread {
            try {
                thread?.join(3000)
            } catch (_: Exception) {
            }
            val file = noteFile
            val error = noteError
            val duration = noteDurationSeconds.coerceAtLeast(1)
            activity.runOnUiThread {
                if (file != null && file.exists() && file.length() > 44 && error == null) {
                    result.success(
                        mapOf(
                            "path" to file.absolutePath,
                            "duration_seconds" to duration,
                            "bytes" to file.length(),
                        ),
                    )
                } else {
                    result.error(
                        "RECORDING_FAILED",
                        error ?: "No audio was recorded.",
                        null,
                    )
                }
            }
        }.start()
    }

    private fun isTelephonyCallActive(): Boolean {
        val mode = audioManager.mode
        return mode == AudioManager.MODE_IN_CALL || mode == AudioManager.MODE_RINGTONE
    }

    private fun wavHeader(dataSize: Int): ByteArray {
        val header = ByteArray(44)
        fun putShort(offset: Int, value: Int) {
            header[offset] = (value and 0xff).toByte()
            header[offset + 1] = ((value shr 8) and 0xff).toByte()
        }
        fun putInt(offset: Int, value: Int) {
            putShort(offset, value and 0xffff)
            putShort(offset + 2, (value shr 16) and 0xffff)
        }
        "RIFF".toByteArray().copyInto(header, 0)
        putInt(4, 36 + dataSize)
        "WAVE".toByteArray().copyInto(header, 8)
        "fmt ".toByteArray().copyInto(header, 12)
        putInt(16, 16)
        putShort(20, 1)
        putShort(22, 1)
        putInt(24, SAMPLE_RATE)
        putInt(28, SAMPLE_RATE * 2)
        putShort(32, 2)
        putShort(34, 16)
        "data".toByteArray().copyInto(header, 36)
        putInt(40, dataSize)
        return header
    }

    private fun restoreAudioRoute() {
        try {
            audioManager.mode = previousMode
            @Suppress("DEPRECATION")
            audioManager.isSpeakerphoneOn = previousSpeaker
            if (previousSco) {
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = true
            } else {
                @Suppress("DEPRECATION")
                try {
                    audioManager.stopBluetoothSco()
                } catch (_: Exception) {
                }
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = false
            }
        } catch (_: Exception) {
        }
    }

    // ---------------------------------------------------------------------
    // Playback and focus
    // ---------------------------------------------------------------------

    private fun playTestTone() {
        val tone = ToneGenerator(AudioManager.STREAM_MUSIC, 90)
        try {
            tone.startTone(ToneGenerator.TONE_PROP_BEEP2, 900)
        } catch (_: Exception) {
            tone.release()
            return
        }
        handler.postDelayed({ tone.release() }, 1600)
    }

    private fun requestVoiceFocus(): Boolean {
        if (focusRequest != null) return true
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val attributes = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
                val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
                    .setAudioAttributes(attributes)
                    .setOnAudioFocusChangeListener { change ->
                        emit(mapOf("type" to "audioFocusChanged", "change" to change))
                    }
                    .build()
                val result = audioManager.requestAudioFocus(request)
                if (result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                    focusRequest = request
                    true
                } else {
                    false
                }
            } else {
                @Suppress("DEPRECATION")
                val result = audioManager.requestAudioFocus(
                    { change -> emit(mapOf("type" to "audioFocusChanged", "change" to change)) },
                    AudioManager.STREAM_VOICE_CALL,
                    AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE,
                )
                result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
            }
        } catch (_: Exception) {
            false
        }
    }

    private fun abandonVoiceFocus() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                focusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
            } else {
                @Suppress("DEPRECATION")
                audioManager.abandonAudioFocus(null)
            }
        } catch (_: Exception) {
        }
        focusRequest = null
    }

    companion object {
        private const val METHOD_CHANNEL = "ai.aurel/audio"
        private const val EVENT_CHANNEL = "ai.aurel/audio_events"
        private const val SAMPLE_RATE = 16000
    }
}
