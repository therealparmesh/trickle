package com.parmscript.trickle

import android.app.PictureInPictureParams
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.util.Rational
import androidx.annotation.RequiresApi
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MainActivity : AudioServiceActivity() {
    private var videoChannel: MethodChannel? = null
    private var incomingShareChannel: MethodChannel? = null
    private val incomingShares by lazy {
        IncomingShareInbox(getSharedPreferences("incoming-shares", MODE_PRIVATE))
    }
    private var pictureInPictureRequest: Int? = null
    private enum class PipState { IDLE, ACTIVE, SCREEN_OFF }
    private var pipState = PipState.IDLE

    override fun onCreate(savedInstanceState: Bundle?) {
        if (savedInstanceState == null && intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0) {
            captureSharedText(intent)
        }
        super.onCreate(savedInstanceState)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        incomingShareChannel = MethodChannel(messenger, "com.parmscript.trickle/incoming-share")
        incomingShareChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "takePendingText" -> result.success(incomingShares.takeNext())
                else -> result.notImplemented()
            }
        }
        videoChannel = MethodChannel(messenger, "com.parmscript.trickle/video")
        videoChannel?.setMethodCallHandler(::handleVideoCall)
    }

    private fun handleVideoCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "enterPictureInPicture") return result.notImplemented()
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return result.success(false)
        val request = call.arguments as? Int
            ?: return result.error("invalid_request", "Missing video session.", null)
        if (isPictureInPictureActive() || pictureInPictureRequest != null) return result.success(false)

        pictureInPictureRequest = request
        val entered = try {
            enterPictureInPictureMode(pictureInPictureParams())
        } catch (_: RuntimeException) {
            false
        }
        if (!entered) pictureInPictureRequest = null
        result.success(entered)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        clearPictureInPictureState()
        videoChannel?.setMethodCallHandler(null)
        videoChannel = null
        incomingShareChannel?.setMethodCallHandler(null)
        incomingShareChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (captureSharedText(intent)) {
            incomingShareChannel?.invokeMethod("shareAvailable", null)
        }
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        if (isInPictureInPictureMode) {
            pipState = PipState.ACTIVE
        } else if (pipState != PipState.IDLE && !isDeviceInteractive()) {
            // Locking the device can temporarily remove the PiP window. Keep
            // the video session alive so its audio continues on the lock screen.
            pipState = PipState.SCREEN_OFF
            return
        }
        notifyPictureInPictureChanged(isInPictureInPictureMode)
    }

    private fun notifyPictureInPictureChanged(active: Boolean) {
        notifyFlutter(
            "pictureInPictureChanged",
            mapOf("active" to active, "request" to pictureInPictureRequest),
        )
    }

    override fun onResume() {
        super.onResume()
        if (isPictureInPictureActive()) return
        if (pipState == PipState.SCREEN_OFF) notifyPictureInPictureChanged(false)
        clearPictureInPictureState()
    }

    override fun onStop() {
        val pictureInPictureEnded =
            pipState != PipState.IDLE && !isPictureInPictureActive()
        when {
            isFinishing || isChangingConfigurations ->
                clearPictureInPictureState()
            !pictureInPictureEnded -> Unit
            isDeviceInteractive() -> closeDismissedPictureInPicture()
            else -> pipState = PipState.SCREEN_OFF
        }
        super.onStop()
    }

    override fun onDestroy() {
        clearPictureInPictureState()
        super.onDestroy()
    }

    private fun closeDismissedPictureInPicture() {
        notifyFlutter(
            "pictureInPictureClosed",
            pictureInPictureRequest,
        )
        clearPictureInPictureState()
    }

    private fun clearPictureInPictureState() {
        pipState = PipState.IDLE
        pictureInPictureRequest = null
    }

    private fun isPictureInPictureActive(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && isInPictureInPictureMode

    private fun isDeviceInteractive(): Boolean =
        (getSystemService(Context.POWER_SERVICE) as? PowerManager)
            ?.isInteractive != false

    private fun notifyFlutter(method: String, arguments: Any?) {
        try {
            videoChannel?.invokeMethod(method, arguments)
        } catch (_: RuntimeException) {
            // Engine teardown already stops and discards the platform view.
        }
    }

    private fun captureSharedText(intent: Intent?): Boolean {
        if (intent?.action != Intent.ACTION_SEND || intent.type != "text/plain") {
            return false
        }
        val shared = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.trim()
            ?.takeIf { it.isNotEmpty() } ?: return false
        incomingShares.enqueue(shared)
        intent.removeExtra(Intent.EXTRA_TEXT)
        return true
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun pictureInPictureParams(): PictureInPictureParams {
        val builder = PictureInPictureParams.Builder()
            .setAspectRatio(Rational(16, 9))
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setAutoEnterEnabled(false)
            builder.setSeamlessResizeEnabled(true)
            val sourceRect = Rect()
            if (window.decorView.getGlobalVisibleRect(sourceRect)) {
                builder.setSourceRectHint(sourceRect)
            }
        }
        return builder.build()
    }
}
