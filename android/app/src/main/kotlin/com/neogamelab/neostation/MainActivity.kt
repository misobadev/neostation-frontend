package com.neogamelab.neostation

import android.hardware.input.InputManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.view.InputDevice
import android.view.KeyEvent
import android.os.Environment
import android.view.MotionEvent
import android.view.View
import android.content.ComponentName
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import android.content.pm.PackageManager
import android.provider.Settings
import androidx.core.view.WindowCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.flame_engine.gamepads_android.EventListener
import org.flame_engine.gamepads_android.GamepadsCompatibleActivity
import android.os.Looper
import java.lang.Runnable
import android.content.pm.ApplicationInfo
import java.io.File
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import java.io.ByteArrayOutputStream
import android.view.Display
import com.hcoderlee.subscreen.sub_screen.MultiDisplayFlutterActivity
import com.hcoderlee.subscreen.sub_screen.FlutterPresentation
import com.hcoderlee.subscreen.sub_screen.SharedStateManager
import androidx.core.content.FileProvider

class MainActivity: MultiDisplayFlutterActivity(), GamepadsCompatibleActivity {
    companion object {
        @Volatile
        private var current: java.lang.ref.WeakReference<MainActivity>? = null

        /** The live instance, for [SecondaryDisplayActivity] and [BottomScreenEngine]. */
        val instance: MainActivity?
            get() = current?.get()?.takeUnless { it.isFinishing || it.isDestroyed }
    }

    private val CHANNEL = "com.neogamelab.neostation/game"
    // Max size the dock/picker renders an app icon at; icons are rasterized to
    // this (in px) before encoding so we don't ship/decode full-res drawables.
    private val ICON_TARGET_DP = 56f
    private val LAUNCHER_CHANNEL = "com.neogamelab.neostation/launcher"
    // Focus/resume edges this soon after a game launch on the other screen are
    // the handoff, not the user returning (same 5 s as onGameReturned uses).
    private val OTHER_DISPLAY_HANDOFF_MS = 5_000L
    // onUserLeaveHint runs while the activity pauses for a launch it just
    // made, well inside this window.
    private val OUTBOUND_LAUNCH_GRACE_MS = 2_000L
    // When focusMainUi checks again that the main UI got focus (see there).
    private val FOCUS_RETRY_DELAYS_MS = longArrayOf(200L, 600L, 1_500L)
    var keyListener: ((KeyEvent) -> Boolean)? = null
    var motionListener: ((MotionEvent) -> Boolean)? = null
    // A launched game still owns the foreground: set when Flutter starts a
    // session and cleared only when the user actually comes back (onResume) or
    // Flutter ends the session. Drives the session bookkeeping below — it must
    // NOT expire on its own, or a session outlives the flag that describes it.
    private var isGameActive = false
    // The running game was launched on the screen this activity is not on, so
    // this activity stays resumed under it and onPause/onResume never bracket
    // the session. See startGameOnOtherDisplay.
    private var gameOnOtherDisplay = false
    // That game covers the bottom-screen activity, whose return to the front is
    // then the exact "game closed" signal. False when the bottom screen is a
    // Presentation (Android 9 and older) or hidden, which fall back to this
    // activity regaining focus.
    private var bottomScreenTracksGame = false
    // The bottom screen was sent behind the device's own bottom launcher because
    // the user left NeoStation with Home; brought back on resume.
    private var bottomScreenHiddenForHome = false
    // The main UI is drawn on the bottom screen and the secondary UI on the top
    // one (General settings > Swap screens). Read from the database before the
    // bottom screen starts, then driven by Flutter.
    var screensSwapped = false
        private set
    // Gamepad input is swallowed so a stray press during the handoff to the
    // emulator can't leak into the UI behind it. Unlike [isGameActive] this is
    // deliberately short-lived and self-expiring, so a launch that never hands
    // off can't strand the pad.
    private var gamepadBlocked = false
    private var gamepadBlockTimeout: Handler? = null // Timeout para desbloquear automáticamente
    private var methodChannel: MethodChannel? = null // Canal para comunicación con Flutter
    private var launcherMethodChannel: MethodChannel? = null // Canal para launcher
    private var secondaryDisplayChannel: MethodChannel? = null // Canal para pantalla secundaria
    private var gameLaunchTimestamp: Long = 0 // Timestamp del lanzamiento del juego
    private var displayListener: android.hardware.display.DisplayManager.DisplayListener? = null
    // Bridges the device's real screen on/off state to the secondary engine, which
    // never receives Android lifecycle callbacks, so its live SESSION timer can
    // freeze while the device sleeps instead of counting phantom play time.
    private var screenStateReceiver: android.content.BroadcastReceiver? = null
    // Android 9 and older: true while the Now Playing presentation is hidden to
    // reveal an app or game launched on the secondary display.
    private var presentationHiddenForApp = false
    // True while the bottom-screen presentation is hidden because the user left
    // NeoStation with Home/Recents. A Presentation is a window of its own and
    // outlives the activity going to the background, so without this the
    // panel stays drawn over the device launcher's bottom screen.
    private var presentationHiddenForHome = false
    // Uptime of the last activity this one started (games, apps, settings,
    // pickers). onUserLeaveHint also fires for those, and they must keep the
    // bottom screen (Now Playing) instead of being mistaken for Home.
    private var lastOutboundLaunchAt = 0L

    // Usar directorio por defecto para cores; no verificar existencia por permisos
    private fun getDefaultLibretroDirectory(retroArchPackage: String): String {
        return "/data/user/0/$retroArchPackage/cores/"
    }

    override fun getSubScreenEntryPoint(): String {
        return "subDisplay"
    }

    override fun createSubScreenPresentation(display: Display): FlutterPresentation? {
        // Custom presentation that registers a secondary-engine-only MethodChannel
        // so the bottom-screen app dock can list/launch Android apps directly
        // (the secondary engine can't reach the main "/game" channel).
        return SecondaryAppsPresentation(this, display, getSubScreenEntryPoint())
    }

    /**
     * Android 10+ puts the bottom screen in [SecondaryDisplayActivity]; older
     * versions keep the plugin's Presentation. See that class for why.
     */
    override fun launchSubScreen(display: Display) {
        if (!SecondaryDisplayActivity.isSupported) {
            super.launchSubScreen(display)
            return
        }
        if (isSecondaryDisplayHiddenInDb()) {
            setSecondaryHomeEnabled(false)
            return
        }
        startBottomScreen(display)
    }

    /** Starts (or brings back) the bottom-screen activity on [display]. */
    private fun startBottomScreen(display: Display) {
        setSecondaryHomeEnabled(true)
        val existing = SecondaryDisplayActivity.instance
        if (existing != null && existing.displayId == display.displayId) return
        try {
            val intent = Intent(this, SecondaryDisplayActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            val options = android.app.ActivityOptions.makeBasic()
                .setLaunchDisplayId(display.displayId)
            startActivity(intent, options.toBundle())
        } catch (e: Exception) {
            android.util.Log.e("MainActivity", "Cannot start the bottom screen: ${e.message}")
        }
    }

    /**
     * Turns the bottom screen's SECONDARY_HOME entry on or off. With NeoStation
     * as the default launcher Android then shows the bottom screen as that
     * display's home (at boot, and on Home pressed there) instead of the
     * device's own bottom launcher. Off while the user hides the bottom screen,
     * so Android does not bring it back on its own.
     */
    private fun setSecondaryHomeEnabled(enabled: Boolean) {
        if (!SecondaryDisplayActivity.isSupported) return
        try {
            // Class names keep the namespace while flavors suffix the package.
            val component = ComponentName(this, "${SecondaryDisplayActivity::class.java.`package`!!.name}.SecondaryHome")
            val state = if (enabled) PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
            else PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            if (packageManager.getComponentEnabledSetting(component) == state) return
            packageManager.setComponentEnabledSetting(component, state, PackageManager.DONT_KILL_APP)
        } catch (e: Exception) {
            android.util.Log.w("MainActivity", "SECONDARY_HOME toggle failed: ${e.message}")
        }
    }

    override fun onLaunchSubScreen(display: Display) {
        if (isSecondaryDisplayHiddenInDb()) {
            // The sub_screen package may have already auto-created and shown the
            // presentation when a display reconnects. Actively close it here to
            // enforce the user's persisted preference.
            onCloseSubScreen()
            return
        }
        super.onLaunchSubScreen(display)
    }

    private fun getUserDataDir(): File {
        val prefs = getSharedPreferences("FlutterSharedPreferences", android.content.Context.MODE_PRIVATE)
        val customPath = prefs.getString("flutter.custom_user_data_path", null)
        return if (!customPath.isNullOrEmpty()) {
            File(customPath)
        } else {
            File(getExternalFilesDir(null), "user-data")
        }
    }

    /** `user_config.swap_screens`; false when the column or database is missing. */
    private fun areScreensSwappedInDb(): Boolean {
        return try {
            val dbFile = File(getUserDataDir(), "data.sqlite")
            if (!dbFile.exists()) return false
            val db = android.database.sqlite.SQLiteDatabase.openDatabase(
                dbFile.absolutePath, null, android.database.sqlite.SQLiteDatabase.OPEN_READONLY
            )
            try {
                db.rawQuery("SELECT swap_screens FROM user_config WHERE id = 1", null).use {
                    it.moveToFirst() && it.getInt(0) == 1
                }
            } finally {
                db.close()
            }
        } catch (e: Exception) {
            false
        }
    }

    private fun isSecondaryDisplayHiddenInDb(): Boolean {
        return try {
            val dbPath = File(getUserDataDir(), "data.sqlite").absolutePath
            val dbFile = File(dbPath)
            if (!dbFile.exists()) return false

            val db = android.database.sqlite.SQLiteDatabase.openDatabase(dbPath, null, android.database.sqlite.SQLiteDatabase.OPEN_READONLY)
            val cursor = db.rawQuery("SELECT hide_bottom_screen FROM user_config WHERE id = 1", null)
            var hidden = false
            if (cursor.moveToFirst()) {
                hidden = cursor.getInt(0) == 1
            }
            cursor.close()
            db.close()
            hidden
        } catch (e: Exception) {
            false
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // The secondary engine can survive a main-engine restart (cached engine
        // group), so its retained shared state may still say a game is "now
        // playing" from before the quit. Clear it before super.onCreate launches
        // the sub screen, so the stale Now Playing panel never renders.
        clearStaleSecondaryNowPlaying()
        current = java.lang.ref.WeakReference(this)
        screensSwapped = SecondaryDisplayActivity.isSupported && areScreensSwappedInDb()
        super.onCreate(savedInstanceState)

        // Keep Android's soft-input resize contract intact.  With decor fitting
        // disabled, some handheld firmwares (including the AYN Odin 3) overlay
        // the IME on Flutter instead of reducing its viewport, leaving focused
        // metadata fields behind the keyboard despite `adjustResize` in the
        // manifest. System bars remain hidden below, so this does not change
        // the immersive presentation.
        WindowCompat.setDecorFitsSystemWindows(window, true)
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.R) {
            window.insetsController?.let { controller ->
                controller.hide(android.view.WindowInsets.Type.systemBars())
                controller.systemBarsBehavior = android.view.WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O) {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = (
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or
                View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
                View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_FULLSCREEN
            )
        }

        registerScreenStateReceiver()
    }

    /// Listens for the device screen turning on/off and mirrors it into the
    /// secondary display's shared state as [deviceScreenOn]. A play session runs
    /// the game in a separate app, so this Activity is paused the whole time and
    /// its lifecycle can't tell "playing" from "sleeping" — only the screen state
    /// can, and it's the signal the secondary engine's SESSION timer needs.
    private fun registerScreenStateReceiver() {
        if (screenStateReceiver != null) return
        val receiver = object : android.content.BroadcastReceiver() {
            override fun onReceive(context: android.content.Context?, intent: android.content.Intent?) {
                when (intent?.action) {
                    android.content.Intent.ACTION_SCREEN_OFF -> {
                        pushDeviceScreenOn(false)
                        notifySecondaryScreenState(false)
                        notifyFlutterScreenState(false)
                    }
                    android.content.Intent.ACTION_SCREEN_ON -> {
                        pushDeviceScreenOn(true)
                        notifySecondaryScreenState(true)
                        notifyFlutterScreenState(true)
                    }
                }
            }
        }
        val filter = android.content.IntentFilter().apply {
            addAction(android.content.Intent.ACTION_SCREEN_ON)
            addAction(android.content.Intent.ACTION_SCREEN_OFF)
        }
        registerReceiver(receiver, filter)
        screenStateReceiver = receiver
    }

    /// Merges the screen-on flag into the retained secondary display state,
    /// preserving every other field (same read-modify-write pattern as
    /// [clearStaleSecondaryNowPlaying]).
    private fun pushDeviceScreenOn(on: Boolean) {
        try {
            val type = "SecondaryDisplayState"
            val current = SharedStateManager.getState(type)?.toMutableMap() ?: return
            if (current["deviceScreenOn"] == on) return
            current["deviceScreenOn"] = on
            SharedStateManager.updateState(type, current)
        } catch (e: Exception) {
            android.util.Log.e("MainActivity", "pushDeviceScreenOn: ${e.message}")
        }
    }

    /// Delivers the screen on/off edge straight to the secondary engine, on its
    /// own channel. [pushDeviceScreenOn] mirrors the same fact into the shared
    /// state, but that transport ships whole snapshots between two engines with
    /// no ordering guarantee: a snapshot another producer built moments before
    /// the screen went off can land after this write and resurrect
    /// `deviceScreenOn: true`, leaving the bottom screen convinced the device is
    /// awake — which is how a preview video's audio kept playing with the lid
    /// shut. This edge cannot be clobbered, so the secondary engine treats it as
    /// the authority and only ever plays when BOTH agree the screen is on.
    private fun notifySecondaryScreenState(on: Boolean) {
        try {
            (subScreenPresentation as? SecondaryAppsPresentation)?.notifyScreenState(on)
            BottomScreenEngine.notifyScreenState(on)
        } catch (e: Exception) {
            android.util.Log.e("MainActivity", "notifySecondaryScreenState: ${e.message}")
        }
    }

    // As a HOME launcher, this Activity is NOT paused when the device screen
    // turns off, so Flutter never sees AppLifecycleState.paused on lock. Bridge
    // the raw screen on/off state to Dart so it can release the shared audio
    // engine while locked (its output device otherwise keeps the SoC awake and
    // drains the battery). Independent of pushDeviceScreenOn(), which no-ops on
    // single-screen devices.
    private fun notifyFlutterScreenState(on: Boolean) {
        runOnUiThread {
            try {
                methodChannel?.invokeMethod(
                    if (on) "onDeviceScreenOn" else "onDeviceScreenOff",
                    null
                )
            } catch (e: Exception) {
                android.util.Log.e("MainActivity", "notifyFlutterScreenState: ${e.message}")
            }
        }
    }

    override fun onDestroy() {
        // Give the main engine back to this activity's view before it goes, so
        // a swapped bottom screen never keeps drawing a destroyed engine.
        SecondaryDisplayActivity.instance?.screenView()?.let { onBottomScreenClosing(SecondaryDisplayActivity.instance!!, it) }
        super.onDestroy()
        if (current?.get() === this) current = null
        displayListener?.let {
            val dm = getSystemService(android.content.Context.DISPLAY_SERVICE) as android.hardware.display.DisplayManager
            dm.unregisterDisplayListener(it)
        }
        screenStateReceiver?.let {
            try {
                unregisterReceiver(it)
            } catch (e: IllegalArgumentException) {
                // Already unregistered; ignore.
            }
        }
        screenStateReceiver = null
    }

    /**
     * Why the previous process of this app ended, as Android recorded it
     * (API 30+), or null when it can't say.
     *
     * A native crash or a low-memory kill leaves nothing in app.log, so the
     * Dart side logs this on startup. Only an ANR trace is text; a native
     * crash's trace is a binary tombstone and is left out.
     */
    private fun lastExitInfo(): Map<String, Any?>? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return null
        return try {
            val am = getSystemService(android.content.Context.ACTIVITY_SERVICE) as android.app.ActivityManager
            val info = am.getHistoricalProcessExitReasons(packageName, 0, 1).firstOrNull()
                ?: return null
            val reason = when (info.reason) {
                android.app.ApplicationExitInfo.REASON_ANR -> "ANR"
                android.app.ApplicationExitInfo.REASON_CRASH -> "CRASH"
                android.app.ApplicationExitInfo.REASON_CRASH_NATIVE -> "CRASH_NATIVE"
                android.app.ApplicationExitInfo.REASON_DEPENDENCY_DIED -> "DEPENDENCY_DIED"
                android.app.ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "EXCESSIVE_RESOURCE_USAGE"
                android.app.ApplicationExitInfo.REASON_EXIT_SELF -> "EXIT_SELF"
                android.app.ApplicationExitInfo.REASON_INITIALIZATION_FAILURE -> "INITIALIZATION_FAILURE"
                android.app.ApplicationExitInfo.REASON_LOW_MEMORY -> "LOW_MEMORY"
                android.app.ApplicationExitInfo.REASON_OTHER -> "OTHER"
                android.app.ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "PERMISSION_CHANGE"
                android.app.ApplicationExitInfo.REASON_SIGNALED -> "SIGNALED"
                android.app.ApplicationExitInfo.REASON_USER_REQUESTED -> "USER_REQUESTED"
                android.app.ApplicationExitInfo.REASON_USER_STOPPED -> "USER_STOPPED"
                else -> "UNKNOWN(${info.reason})"
            }
            var trace: String? = null
            if (info.reason == android.app.ApplicationExitInfo.REASON_ANR) {
                trace = info.traceInputStream?.bufferedReader()?.use { reader ->
                    reader.lineSequence().take(60).joinToString("\n")
                }
            }
            mapOf(
                "reason" to reason,
                "timestamp" to info.timestamp,
                "description" to info.description,
                "status" to info.status,
                "pssKb" to info.pss,
                "trace" to trace,
            )
        } catch (e: Exception) {
            null
        }
    }

    /// Something that changes with every boot, for Dart's record of the games
    /// that may still be open in an emulator (cleared by a reboot):
    /// `count:<n>` from Settings.Global.BOOT_COUNT, or `time:<ms>` (when the
    /// device started, worked out from the clock) where that can't be read.
    private fun bootMarker(): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            try {
                return "count:" + Settings.Global.getInt(contentResolver, Settings.Global.BOOT_COUNT)
            } catch (e: Exception) {
                // Not set on this device: fall back to the boot time.
            }
        }
        return "time:" + (System.currentTimeMillis() - android.os.SystemClock.elapsedRealtime())
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        methodChannel?.setMethodCallHandler {
            call, result ->
            when (call.method) {
                "syncDeviceScreenState" -> {
                    val power = getSystemService(android.content.Context.POWER_SERVICE) as android.os.PowerManager
                    notifyFlutterScreenState(power.isInteractive)
                    result.success(null)
                }
                "launchGenericIntent" -> {
                    val packageName = call.argument<String>("package")
                    val activityName = call.argument<String>("activity")
                    val action = call.argument<String>("action")
                    val category = call.argument<String>("category")
                    val data = call.argument<String>("data")
                    val type = call.argument<String>("type")
                    val extras = call.argument<List<Map<String, Any>>>("extras")
                    val activityFlags = call.argument<List<String>>("activity_flags") ?: emptyList()
                    val keepSafUri = call.argument<Boolean>("keep_saf_uri") ?: false
                    // "primary", "secondary" or null (no preference: Android's
                    // default, which is the screen NeoStation is on).
                    val launchDisplay = call.argument<String>("launch_display")

                    if (packageName != null) {
                        launchGenericIntent(packageName, activityName, action, category, data, type, extras, activityFlags, keepSafUri, launchDisplay, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "Package name is required", null)
                    }
                }
                "launchGame" -> {
                    result.error("DEPRECATED", "Use launchGenericIntent instead", null)
                }
                "setGamepadBlock" -> {
                    val block = call.argument<Boolean>("block") ?: false
                    setGamepadBlock(block, result)
                }
                "getGamepadBlockStatus" -> {
                    // Reports the pad block, as the name says — not whether a
                    // game session is open (the two now expire independently).
                    result.success(gamepadBlocked)
                }
                "getGameLaunchTimestamp" -> {
                    result.success(gameLaunchTimestamp)
                }
                "getBootMarker" -> {
                    result.success(bootMarker())
                }

                "isPackageInstalled" -> {
                    val packageName = call.argument<String>("packageName")
                    if (packageName != null) {
                        isPackageInstalled(packageName, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "Package name is required", null)
                    }
                }

                "isCoreInstalled" -> {
                    val packageName = call.argument<String>("packageName")
                    val coreFilename = call.argument<String>("coreFilename")
                    val forceRefresh = call.argument<Boolean>("forceRefresh") ?: false
                    if (packageName != null && coreFilename != null) {
                        isCoreInstalled(packageName, coreFilename, forceRefresh, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "packageName and coreFilename are required", null)
                    }
                }

                "getInstalledApps" -> {
                    val includeSystemApps = call.argument<Boolean>("includeSystemApps") ?: false
                    getInstalledApps(includeSystemApps, result)
                }
                "launchPackage" -> {
                    val packageName = call.argument<String>("packageName")
                    if (packageName != null) {
                        launchPackage(packageName, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "Package name is required", null)
                    }
                }
                "getAppIcon" -> {
                    val packageName = call.argument<String>("packageName")
                    if (packageName != null) {
                        getAppIcon(packageName, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "Package name is required", null)
                    }
                }
                "getLastExitInfo" -> {
                    result.success(lastExitInfo())
                }
                "isTelevision" -> {
                    val uiModeManager = getSystemService(android.content.Context.UI_MODE_SERVICE) as android.app.UiModeManager
                    result.success(uiModeManager.currentModeType == android.content.res.Configuration.UI_MODE_TYPE_TELEVISION)
                }
                "getExternalStorageVolumes" -> {
                    getExternalStorageVolumes(result)
                }
                "openSafDirectoryPicker" -> {
                    openSafDirectoryPicker(
                        call.argument<String>("initialUri"),
                        result
                    )
                }
                "hasPermission" -> {
                    val uriString = call.argument<String>("uri")
                    if (uriString != null) {
                        hasSafPermission(uriString, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "URI is required", null)
                    }
                }
                "releasePermission" -> {
                    val uriString = call.argument<String>("uri")
                    if (uriString != null) {
                        releaseSafPermission(uriString, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "URI is required", null)
                    }
                }
                "openAllFilesAccessSettings" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        // Narrowest to broadest. The general All-Files list used
                        // to be the last resort but was itself launched outside
                        // any try/catch, so a ROM shipping neither All-Files
                        // activity threw out of the method channel and left the
                        // caller with no route to the grant. App details is a
                        // poorer landing spot but always resolves.
                        // skipAppPage drops the per-app page when Dart has
                        // already seen it come back without showing.
                        val skipAppPage = call.argument<Boolean>("skipAppPage") == true
                        val intents = listOfNotNull(
                            if (skipAppPage) null else
                                Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION)
                                    .setData(Uri.parse("package:${packageName}")),
                            Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION),
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                                .setData(Uri.parse("package:${packageName}"))
                        )
                        var opened = false
                        for (intent in intents) {
                            try {
                                intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
                                startActivity(intent)
                                opened = true
                                break
                            } catch (e: Exception) {
                                android.util.Log.w(
                                    "MainActivity",
                                    "Cannot open ${intent.action}: ${e.message}"
                                )
                            }
                        }
                        if (!opened) {
                            android.util.Log.e(
                                "MainActivity",
                                "No activity could handle any All-Files settings intent"
                            )
                        }
                        result.success(opened)
                    } else {
                        result.success(false)
                    }
                }
                "listSafDirectory" -> {
                    val uriString = call.argument<String>("uri")
                    if (uriString != null) {
                        listSafDirectory(uriString, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "URI is required", null)
                    }
                }
                "fastWalkSafTree" -> {
                    val uriString = call.argument<String>("uri")
                    if (uriString != null) {
                        fastWalkSafTree(
                            uriString,
                            call.argument<Boolean>("recursive") ?: true,
                            call.argument<List<String>>("extensions") ?: emptyList(),
                            call.argument<Boolean>("ignoreHiddenFiles") ?: true,
                            result
                        )
                    } else {
                        result.error("INVALID_ARGUMENTS", "URI is required", null)
                    }
                }
                "createSafDirectory" -> {
                    val uriString = call.argument<String>("uri")
                    val name = call.argument<String>("name")
                    if (uriString != null && name != null) {
                        createSafDirectory(uriString, name, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "URI and name are required", null)
                    }
                }
                "moveSafFile" -> {
                    val sourceUri = call.argument<String>("sourceUri")
                    val targetUri = call.argument<String>("targetUri")
                    val name = call.argument<String>("name")
                    if (sourceUri != null && targetUri != null && name != null) {
                        moveSafFile(sourceUri, targetUri, name, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "Source, target, and name are required", null)
                    }
                }
                "writeSafFile" -> {
                    val uriString = call.argument<String>("uri")
                    val name = call.argument<String>("name")
                    val contents = call.argument<ByteArray>("contents")
                    if (uriString != null && name != null && contents != null) {
                        writeSafFile(uriString, name, contents, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "URI, name, and contents are required", null)
                    }
                }
                "readSafFileRange" -> {
                    val uriString = call.argument<String>("uri")
                    val offset = call.argument<Number>("offset")?.toLong() ?: 0L
                    val length = call.argument<Int>("length") ?: 0
                    if (uriString != null) {
                        readSafFileRange(uriString, offset, length, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "URI is required", null)
                    }
                }
                "readSafFile" -> {
                    val uriString = call.argument<String>("uri")
                    if (uriString != null) {
                        readSafFile(uriString, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "URI is required", null)
                    }
                }
                "prepareHakuXSafMirror" -> {
                    val treeUri = call.argument<String>("treeUri")
                    if (treeUri != null) {
                        Thread {
                            try {
                                val path = HakuXSafBridge(this).prepare(treeUri)
                                runOnUiThread { result.success(path) }
                            } catch (e: Exception) {
                                runOnUiThread {
                                    result.error("HAKUX_SAF_FAILED", e.message, null)
                                }
                            }
                        }.start()
                    } else {
                        result.error("INVALID_ARGUMENTS", "hakuX tree URI is required", null)
                    }
                }
                "syncHakuXSafMirror" -> {
                    val treeUri = call.argument<String>("treeUri")
                    val mirrorPath = call.argument<String>("mirrorPath")
                    val toProvider = call.argument<Boolean>("toProvider") ?: false
                    val operationId = call.argument<String>("operationId")
                    if (treeUri != null && mirrorPath != null && operationId != null) {
                        Thread {
                            try {
                                HakuXSafBridge(this).sync(
                                    treeUri,
                                    mirrorPath,
                                    toProvider,
                                    operationId
                                )
                                runOnUiThread { result.success(null) }
                            } catch (e: Exception) {
                                runOnUiThread {
                                    result.error("HAKUX_SAF_FAILED", e.message, null)
                                }
                            }
                        }.start()
                    } else {
                        result.error(
                            "INVALID_ARGUMENTS",
                            "hakuX tree URI, mirror path and operation ID are required",
                            null
                        )
                    }
                }
                "cancelHakuXSafSync" -> {
                    val operationId = call.argument<String>("operationId")
                    if (operationId != null) {
                        HakuXSafBridge.cancel(operationId)
                        result.success(null)
                    } else {
                        result.error(
                            "INVALID_ARGUMENTS",
                            "hakuX operation ID is required",
                            null
                        )
                    }
                }
                "removeHakuXSafMirror" -> {
                    val mirrorPath = call.argument<String>("mirrorPath")
                    if (mirrorPath != null) {
                        Thread {
                            try {
                                HakuXSafBridge(this).removeMirror(mirrorPath)
                                runOnUiThread { result.success(null) }
                            } catch (e: Exception) {
                                runOnUiThread {
                                    result.error("HAKUX_MIRROR_FAILED", e.message, null)
                                }
                            }
                        }.start()
                    } else {
                        result.error(
                            "INVALID_ARGUMENTS",
                            "hakuX mirror path is required",
                            null
                        )
                    }
                }
                "extractXboxTitleInfo" -> {
                    val uri = call.argument<String>("uri")
                    if (uri != null) {
                        Thread {
                            try {
                                val info = HakuXSafBridge(this).extractXboxTitleInfo(uri)
                                runOnUiThread { result.success(info) }
                            } catch (e: Exception) {
                                runOnUiThread {
                                    result.error("XBOX_TITLE_FAILED", e.message, null)
                                }
                            }
                        }.start()
                    } else {
                        result.error("INVALID_ARGUMENTS", "Xbox ROM URI is required", null)
                    }
                }
                "openSafFileDescriptor" -> {
                    val uriString = call.argument<String>("uri")
                    if (uriString != null) {
                        openSafFileDescriptor(uriString, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "URI is required", null)
                    }
                }
                "getSafFileSize" -> {
                    val uriString = call.argument<String>("uri")
                    if (uriString != null) {
                        getSafFileSize(uriString, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "URI is required", null)
                    }
                }
                "getFreeSpace" -> {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        getFreeSpace(path, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "Path is required", null)
                    }
                }
                "findEmulatorDocumentProvider" -> {
                    val packageName = call.argument<String>("packageName")
                    if (packageName != null) {
                        findEmulatorDocumentProvider(packageName, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "Package name is required", null)
                    }
                }
                "mirrorEmulatorNand" -> {
                    val packageName = call.argument<String>("packageName")
                    val emulatorName = call.argument<String>("emulatorName")
                    if (packageName != null && emulatorName != null) {
                        mirrorEmulatorNand(packageName, emulatorName, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "Package name and emulator name are required", null)
                    }
                }
                "startSecondaryDisplay" -> {
                    result.success(true)
                }
                "installApk" -> {
                    val filePath = call.argument<String>("filePath")
                    if (filePath != null) {
                        installApk(filePath, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "File path is required", null)
                    }
                }
                "shareFile" -> {
                    val filePath = call.argument<String>("filePath")
                    val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                    val title = call.argument<String>("title")
                    if (filePath != null) {
                        shareFile(filePath, mimeType, title, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "File path is required", null)
                    }
                }
                "deleteSafFile" -> {
                    val uriString = call.argument<String>("uri")
                    if (uriString != null) {
                        deleteSafFile(uriString, result)
                    } else {
                        result.error("INVALID_ARGUMENTS", "URI is required", null)
                    }
                }
                else -> {
                    result.notImplemented()
                }
            }
        }

        // Secondary display channel
        secondaryDisplayChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.neogamelab.neostation/secondary_display")
        secondaryDisplayChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "setSecondaryDisplayVisible" -> {
                    val visible = call.argument<Boolean>("visible") ?: true
                    setSecondaryDisplayVisible(visible)
                    result.success(true)
                }
                "setScreensSwapped" -> {
                    setScreensSwapped(call.argument<Boolean>("swapped") ?: false)
                    result.success(SecondaryDisplayActivity.isSupported)
                }
                "isScreenSwapSupported" -> {
                    result.success(SecondaryDisplayActivity.isSupported)
                }
                else -> result.notImplemented()
            }
        }

        // Launcher channel
        launcherMethodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, LAUNCHER_CHANNEL)
        launcherMethodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "isDefaultLauncher" -> {
                    result.success(isDefaultLauncher())
                }
                "openDefaultAppsSettings" -> {
                    openDefaultAppsSettings()
                    result.success(true)
                }
                "openLauncherSettings" -> {
                    openLauncherSettings(result)
                }
                "openSystemSettings" -> {
                    openSystemSettings()
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        // Register display listener to notify Flutter when secondary display connects/disconnects
        displayListener = object : android.hardware.display.DisplayManager.DisplayListener {
            override fun onDisplayAdded(displayId: Int) {
                val dm = getSystemService(android.content.Context.DISPLAY_SERVICE) as android.hardware.display.DisplayManager
                val display = dm.getDisplay(displayId)
                if (display != null && displayId != Display.DEFAULT_DISPLAY && !isSecondaryDisplayHiddenInDb()) {
                    Handler(Looper.getMainLooper()).post {
                        secondaryDisplayChannel?.invokeMethod("onSecondaryDisplayConnected", null)
                    }
                }
            }

            override fun onDisplayRemoved(displayId: Int) {
                if (displayId != Display.DEFAULT_DISPLAY) {
                    Handler(Looper.getMainLooper()).post {
                        secondaryDisplayChannel?.invokeMethod("onSecondaryDisplayDisconnected", null)
                    }
                }
            }

            override fun onDisplayChanged(displayId: Int) {
                // No action needed for display changes
            }
        }
        val dm = getSystemService(android.content.Context.DISPLAY_SERVICE) as android.hardware.display.DisplayManager
        dm.registerDisplayListener(displayListener!!, Handler(Looper.getMainLooper()))
    }

    private fun setSecondaryDisplayVisible(visible: Boolean) {
        if (SecondaryDisplayActivity.isSupported) {
            if (visible) {
                val dm = getSystemService(android.content.Context.DISPLAY_SERVICE) as android.hardware.display.DisplayManager
                dm.displays.firstOrNull { it.displayId != Display.DEFAULT_DISPLAY }?.let { startBottomScreen(it) }
            } else {
                setSecondaryHomeEnabled(false)
                SecondaryDisplayActivity.instance?.close()
            }
            return
        }
        if (visible) {
            // A presentation that was dismissed behind our back (its engine is
            // already destroyed) still sits in subScreenPresentation, and a
            // non-null reference would block the recreate below — leaving the
            // bottom screen dead until the whole app is restarted. Anything
            // that is no longer showing, and isn't merely hidden to reveal a
            // dock-launched app, is dead: drop it so the branch below rebuilds.
            if (subScreenPresentation?.isShowing == false && !presentationHiddenForApp && !presentationHiddenForHome) {
                onCloseSubScreen()
            }
            if (subScreenPresentation == null) {
                val dm = getSystemService(android.content.Context.DISPLAY_SERVICE) as android.hardware.display.DisplayManager
                val displays = dm.displays
                val secondaryDisplay = displays.firstOrNull { it.displayId != android.view.Display.DEFAULT_DISPLAY }
                if (secondaryDisplay != null) {
                    try {                        val presentation = createSubScreenPresentation(secondaryDisplay) ?: FlutterPresentation(
                            this,
                            secondaryDisplay,
                            getSubScreenEntryPoint()
                        )
                        subScreenPresentation = presentation
                        presentation.show()
                        
                        onLaunchSubScreen(secondaryDisplay)

                    } catch (e: Exception) {
                        android.util.Log.e("MainActivity", "Error showing subscreen: ${e.message}")
                    }
                }
            }
        } else {
            onCloseSubScreen()
        }
    }

    /**
     * Clears the in-game flags in the retained secondary-display shared state so
     * a Now Playing panel left over from a quit-mid-game session doesn't render
     * when the main engine restarts. No-op on a cold start (no retained state).
     */
    private fun clearStaleSecondaryNowPlaying() {
        try {
            val type = "SecondaryDisplayState"
            val current = SharedStateManager.getState(type)?.toMutableMap() ?: return
            current["nowPlayingActive"] = false
            current["showAchievementPanel"] = false
            SharedStateManager.updateState(type, current)
        } catch (e: Exception) {
            android.util.Log.e("MainActivity", "clearStaleSecondaryNowPlaying: ${e.message}")
        }
    }

    private fun isPackageInstalled(packageName: String, result: MethodChannel.Result) {
        try {
            // Try to get package info
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) {
                packageManager.getPackageInfo(packageName, android.content.pm.PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                packageManager.getPackageInfo(packageName, 0)
            }
            
            result.success(true)
        } catch (e: android.content.pm.PackageManager.NameNotFoundException) {
            result.success(false)
        } catch (e: Exception) {
            result.success(false)
        }
    }

    /**
     * Tri-state core check used by the Ready badge and by the pre-launch guard:
     *   true  = core positively confirmed present
     *   false = core positively confirmed absent
     *   null  = could not determine → callers must fail open
     *
     * The filesystem probe only works when RetroArch's private cores directory
     * is readable; otherwise [RetroArchCoreChecker] queries RetroArch's exported
     * InstalledCoresReceiver. Versions without that receiver (1.22.x releases)
     * answer null, preserving the old behaviour.
     */
    private fun isCoreInstalled(
        retroArchPackage: String,
        coreFilename: String,
        forceRefresh: Boolean,
        result: MethodChannel.Result
    ) {
        RetroArchCoreChecker.check(
            context = this,
            packageName = retroArchPackage,
            coreFilename = coreFilename,
            forceRefresh = forceRefresh
        ) { installed ->
            result.success(installed)
        }
    }

    private fun openLauncherSettings(result: MethodChannel.Result) {
        try {
            // Opción 1: Intentar abrir la configuración de apps predeterminadas
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                // Android 7+ (API 24+): Abrir configuración de apps predeterminadas
                Intent(android.provider.Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS)
            } else {
                // Android 6 y anteriores: Abrir configuración de aplicaciones
                Intent(android.provider.Settings.ACTION_SETTINGS)
            }
            
            intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
            startActivity(intent)
            result.success(true)
        } catch (e: Exception) {
            println("Error opening launcher settings: ${e.message}")
            
            // Fallback: Intentar abrir configuración general
            try {
                val fallbackIntent = Intent(android.provider.Settings.ACTION_SETTINGS)
                fallbackIntent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
                startActivity(fallbackIntent)
                result.success(true)
            } catch (fallbackException: Exception) {
                result.error("OPEN_FAILED", fallbackException.message, null)
            }
        }
    }

    private fun openSystemSettings() {
        try {
            val intent = Intent(android.provider.Settings.ACTION_SETTINGS)
            intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
            startActivity(intent)
        } catch (e: Exception) {
            println("Error opening system settings: ${e.message}")
        }
    }

    private fun launchGenericIntent(
        packageName: String,
        activityName: String?,
        action: String?,
        category: String?,
        data: String?,
        type: String?,
        extras: List<Map<String, Any>>?,
        activityFlags: List<String>,
        keepSafUri: Boolean,
        launchDisplay: String?,
        result: MethodChannel.Result
    ) {
        val targetDisplayId = resolveGameLaunchDisplay(launchDisplay)
        val ownDisplayId = window?.decorView?.display?.displayId ?: Display.DEFAULT_DISPLAY
        val onOtherScreen = targetDisplayId != null && targetDisplayId != ownDisplayId

        // Wraps the result so the other-screen bookkeeping only starts once the
        // launch actually went through; a failed launch leaves nothing armed.
        val wrapped = if (!onOtherScreen) result else object : MethodChannel.Result {
            override fun success(value: Any?) {
                if (value == true) startGameOnOtherDisplay(targetDisplayId)
                result.success(value)
            }
            override fun error(code: String, message: String?, details: Any?) =
                result.error(code, message, details)
            override fun notImplemented() = result.notImplemented()
        }

        EmulatorLauncher.launchGenericIntent(
            context = this,
            packageName = packageName,
            activityName = activityName,
            action = action,
            category = category,
            data = data,
            type = type,
            extras = extras,
            activityFlags = activityFlags,
            keepSafUri = keepSafUri,
            result = wrapped,
            launchDisplayId = targetDisplayId
        )
    }

    /**
     * Maps the per-system/per-game screen setting to a display id.
     *
     * "primary" is the default display (the top screen on the AYN Thor) and
     * "secondary" the first other display, the same rule the app dock uses.
     *
     * With no preference, a game opens where the main UI is: with Swap screens
     * on that is the bottom screen, so the game takes the main UI's place, as
     * it does without the swap, instead of covering Now Playing and the dock
     * on the top one. Otherwise null: launch where Android would, as before
     * the setting existed, so single-screen handhelds never get a launch
     * display forced on them.
     */
    private fun resolveGameLaunchDisplay(launchDisplay: String?): Int? {
        if (launchDisplay == null) {
            if (!mainUiOnBottom()) return null
            return SecondaryDisplayActivity.instance?.displayId?.takeIf { it >= 0 }
        }
        val dm = getSystemService(android.content.Context.DISPLAY_SERVICE) as android.hardware.display.DisplayManager
        val secondary = dm.displays.firstOrNull { it.displayId != Display.DEFAULT_DISPLAY } ?: return null
        return when (launchDisplay) {
            "primary" -> Display.DEFAULT_DISPLAY
            "secondary" -> secondary.displayId
            else -> null
        }
    }

    /**
     * Session bookkeeping for a game launched on the screen this activity is
     * not on. That game never covers this activity, so Android does not pause
     * it and the usual onPause/onResume pair never brackets the session.
     *
     * When the bottom-screen activity is on that display the game covers it
     * instead, and its coming back to the front ([onBottomScreenResumed]) ends
     * the session: exact, and the user tapping NeoStation mid-game no longer
     * ends it. Flutter is told so it ignores its own focus edges meanwhile.
     * Without that activity (Android 9 and older, or the bottom screen hidden)
     * the session ends when this activity gets focus back.
     */
    private fun startGameOnOtherDisplay(displayId: Int) {
        gameOnOtherDisplay = true
        gameLaunchTimestamp = System.currentTimeMillis()
        bottomScreenTracksGame = SecondaryDisplayActivity.instance?.displayId == displayId
        if (bottomScreenTracksGame) {
            methodChannel?.invokeMethod("onGameOnOtherScreen", null)
        } else if (subScreenPresentation?.isShowing == true &&
            subScreenPresentation?.display?.displayId == displayId
        ) {
            // Android 9 and older: the Presentation layers above the game.
            hideSecondaryForApp()
        }
    }

    /**
     * Ends a session started by [startGameOnOtherDisplay]. Idempotent.
     *
     * Focus and resume edges in the first seconds after a launch are the
     * handoff itself (an emulator's splash or a permission prompt can bounce
     * focus), not the user coming back, so they are ignored unless [exact]: the
     * bottom screen only comes back once the game has actually closed.
     */
    private fun finishGameOnOtherDisplay(exact: Boolean = false) {
        if (!gameOnOtherDisplay) return
        if (!exact && gameLaunchTimestamp > 0L &&
            System.currentTimeMillis() - gameLaunchTimestamp < OTHER_DISPLAY_HANDOFF_MS
        ) return
        gameOnOtherDisplay = false
        bottomScreenTracksGame = false
        restoreSecondaryAfterApp()
        reportGameReturned()
    }

    override fun onTopResumedActivityChanged(isTopResumedActivity: Boolean) {
        super.onTopResumedActivityChanged(isTopResumedActivity)
        isTopResumed = isTopResumedActivity
        applyOwnFocusRole()
        if (!isTopResumedActivity) return
        // Swapped, this window shows the secondary UI: same stranded case as
        // the bottom screen's in onBottomScreenTopResumed.
        if (mainUiOnBottom() && isMainUiCovered()) {
            android.util.Log.i("MainActivity", "focus on the secondary UI while the main UI is covered")
            BottomScreenEngine.showControllerHint()
        }
        // Focus coming back while a game runs on the other screen means the
        // user is back in NeoStation (or the game closed) — unless the bottom
        // screen tracks that game, which reports the close exactly.
        if (gameOnOtherDisplay && !bottomScreenTracksGame) {
            finishGameOnOtherDisplay()
        }
        // Swapped, the main UI and so the gamepad live on the bottom screen.
        if (screensSwapped) focusMainUi("top resumed while swapped")
    }

    // --- Bottom-screen activity (Android 10+) ---

    /** The bottom screen just created its view: apply the swap and focus roles. */
    internal fun onBottomScreenReady(bottom: SecondaryDisplayActivity) {
        applyScreenSwap()
        if (!screensSwapped) focusMainUi("bottom screen ready")
    }

    /**
     * The bottom screen is in front again. If something covered it, that app or
     * game has just closed: end a game session it was tracking.
     */
    internal fun onBottomScreenResumed(bottom: SecondaryDisplayActivity, wasCovered: Boolean) {
        if (wasCovered && gameOnOtherDisplay && bottomScreenTracksGame) {
            finishGameOnOtherDisplay(exact = true)
        }
    }

    /**
     * Android made the bottom screen the focused one (it started, or an app
     * on it closed). Hand focus back to this activity unless the screens are
     * swapped, or the gamepad would stay on the bottom screen.
     */
    internal fun onBottomScreenTopResumed(bottom: SecondaryDisplayActivity) {
        if (!mainUiOnBottom() && isMainUiCovered()) {
            // A dock app closed while a game covers the top screen: Android
            // left focus here, and NeoStation cannot give it to the game.
            android.util.Log.i("MainActivity", "focus on the secondary UI while the main UI is covered")
            BottomScreenEngine.showControllerHint()
            return
        }
        if (!screensSwapped && !isTopCovered) focusMainUi("bottom screen top resumed")
    }

    /** The bottom screen is going away: take the main engine back if it had it. */
    internal fun onBottomScreenClosing(bottom: SecondaryDisplayActivity, bottomView: io.flutter.embedding.android.FlutterView) {
        val mainEngine = flutterEngine ?: return
        if (bottomView.attachedFlutterEngine !== mainEngine) return
        val topView = findFlutterView(window.decorView) ?: return
        bottomView.detachFromFlutterEngine()
        topView.detachFromFlutterEngine()
        topView.attachToFlutterEngine(mainEngine)
        applyOwnFocusRole()
    }

    /** The bottom screen was covered or uncovered (a game or app on its display). */
    internal fun onBottomScreenCoveredChanged() {
        applyOwnFocusRole()
    }

    // This activity is behind another app on its own display (a game, a
    // dock app or Settings), so it must not pull itself to the front.
    private var isTopCovered = false

    // This activity is Android's top resumed one, which means its display is
    // the focused one and gets the gamepad's keys.
    private var isTopResumed = false

    /** The main UI's engine, for the bottom screen's focus role. */
    internal val mainEngine: io.flutter.embedding.engine.FlutterEngine?
        get() = flutterEngine

    /** Whether the main UI is drawn on the bottom screen (screens swapped). */
    private fun mainUiOnBottom(): Boolean {
        val engine = flutterEngine ?: return false
        return SecondaryDisplayActivity.instance?.screenView()?.attachedFlutterEngine === engine
    }

    /** A game or app covers the screen showing the main UI: the gamepad is its. */
    internal fun isMainUiCovered(): Boolean =
        if (mainUiOnBottom()) SecondaryDisplayActivity.instance?.isCovered == true else isTopCovered

    /**
     * A key reached the window showing the secondary UI, because Android made
     * its display the focused one (it started, an app on it closed, or it was
     * tapped). It drives the main UI exactly as if it had reached that window,
     * and focus is handed back. True when consumed.
     *
     * This is what keeps a gamepad press from hanging NeoStation: a window
     * that cannot take focus on the focused display leaves the key with no
     * target, and Android reports the app as not responding after 5 s.
     */
    internal fun dispatchKeyFromSecondaryUi(event: KeyEvent): Boolean {
        if (isMainUiCovered()) {
            // The main UI is behind a game or app: driving it would move a
            // screen nobody sees. Drop the key and point at the game's screen.
            if (EventListener.isSystemKey(event.keyCode)) return false
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
                BottomScreenEngine.showControllerHint()
            }
            return true
        }
        if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
            handBackFocus("key on the secondary UI")
        }
        if (handleGamepadKey(event)) return true
        // Volume keys: the window that got them applies them.
        if (EventListener.isSystemKey(event.keyCode)) return false
        return mainUiWindow()?.superDispatchKeyEvent(event) ?: false
    }

    /** Motion counterpart of [dispatchKeyFromSecondaryUi]. */
    internal fun dispatchMotionFromSecondaryUi(event: MotionEvent): Boolean {
        if (isMainUiCovered()) return true
        if (handleGamepadMotion(event)) return true
        return mainUiWindow()?.superDispatchGenericMotionEvent(event) ?: false
    }

    private fun mainUiWindow(): android.view.Window? =
        if (mainUiOnBottom()) SecondaryDisplayActivity.instance?.window else window

    /** The secondary UI's window got focus: give it back to the main UI's screen. */
    internal fun onSecondaryUiFocused() {
        handBackFocus("secondary UI focused")
    }

    private fun handBackFocus(reason: String) {
        val mainUiTopResumed =
            if (mainUiOnBottom()) SecondaryDisplayActivity.instance?.isTopResumed == true else isTopResumed
        if (!mainUiTopResumed) focusMainUi(reason)
    }

    private val focusRetryHandler = Handler(Looper.getMainLooper())
    private var focusRetry: Runnable? = null

    /**
     * Gives the focused display back to the screen showing the main UI (the
     * top one, or the bottom one while swapped), so the gamepad's keys and the
     * keyboard go there.
     *
     * Best effort: the window showing the secondary UI forwards keys to the
     * main UI anyway ([dispatchKeyFromSecondaryUi]), so a missed handoff no
     * longer hangs the app. Some firmware (seen on the AYN Thor) keeps focus
     * on the bottom display after the first [focusTaskOf], so it is checked
     * again shortly after and retried. The check is whether the main UI's
     * activity is the top resumed one: [hasWindowFocus] is per display and
     * stays true on a display that is not the focused one. Nothing runs while
     * a game or app covers either screen, since it owns the gamepad then.
     */
    private fun focusMainUi(reason: String) {
        if (gameOnOtherDisplay || isMainUiCovered()) return
        focusTaskOf(mainUiActivity() ?: return)
        focusRetry?.let { focusRetryHandler.removeCallbacks(it) }
        var attempt = 0
        val retry = object : Runnable {
            override fun run() {
                val bottom = SecondaryDisplayActivity.instance
                val onBottom = mainUiOnBottom()
                val wanted = mainUiActivity() ?: return
                if (if (onBottom) bottom?.isTopResumed == true else isTopResumed) return
                if (isTopCovered || bottom?.isCovered == true || gameOnOtherDisplay) return
                attempt++
                android.util.Log.i(
                    "MainActivity",
                    "focus not on the main UI after $reason, retry $attempt"
                )
                focusTaskOf(wanted)
                if (attempt < FOCUS_RETRY_DELAYS_MS.size) {
                    focusRetryHandler.postDelayed(this, FOCUS_RETRY_DELAYS_MS[attempt])
                }
            }
        }
        focusRetry = retry
        focusRetryHandler.postDelayed(retry, FOCUS_RETRY_DELAYS_MS[0])
    }

    private fun mainUiActivity(): android.app.Activity? =
        if (mainUiOnBottom()) SecondaryDisplayActivity.instance else this

    /**
     * Brings [activity]'s task to the front of its display, which also makes
     * that display the focused one. moveTaskToFront does not deliver a new
     * intent, so the activity is not paused and resumed on the way.
     */
    private fun focusTaskOf(activity: android.app.Activity) {
        try {
            val am = getSystemService(android.content.Context.ACTIVITY_SERVICE) as android.app.ActivityManager
            am.moveTaskToFront(activity.taskId, 0)
        } catch (e: Exception) {
            android.util.Log.w("MainActivity", "moveTaskToFront failed: ${e.message}")
        }
    }

    // --- Screen swap ---

    private fun setScreensSwapped(swapped: Boolean) {
        if (!SecondaryDisplayActivity.isSupported) return
        if (screensSwapped == swapped) return
        screensSwapped = swapped
        applyScreenSwap()
        val bottom = SecondaryDisplayActivity.instance
        if (bottom != null) focusMainUi(if (swapped) "swap on" else "swap off")
    }

    /**
     * Shows the main UI on the bottom screen and the secondary UI on the top one
     * (or back), by trading the two Flutter engines between the two views. The
     * engines, and so all their state, keep running: only where they draw
     * changes. Focus follows the main UI, since that is what the gamepad drives
     * and where text fields need the keyboard.
     */
    private fun applyScreenSwap() {
        val bottom = SecondaryDisplayActivity.instance ?: return
        val bottomView = bottom.screenView() ?: return
        val topView = findFlutterView(window.decorView) ?: return
        val mainEngine = flutterEngine ?: return
        val subEngine = BottomScreenEngine.current ?: return
        val wantBottom = if (screensSwapped) mainEngine else subEngine
        val wantTop = if (screensSwapped) subEngine else mainEngine
        if (bottomView.attachedFlutterEngine !== wantBottom || topView.attachedFlutterEngine !== wantTop) {
            bottomView.detachFromFlutterEngine()
            topView.detachFromFlutterEngine()
            topView.attachToFlutterEngine(wantTop)
            bottomView.attachToFlutterEngine(wantBottom)
            subEngine.lifecycleChannel.appIsResumed()
            android.util.Log.i("MainActivity", "Screens ${if (screensSwapped) "swapped" else "restored"}")
        }
        applyOwnFocusRole()
        bottom.applyFocusRole()
    }

    /** This window's side of the focus rule in [focusFlagsFor]. */
    private fun applyOwnFocusRole() {
        val showsMainUi = !mainUiOnBottom()
        val flags = focusFlagsFor(showsMainUi, mainUiCovered = isMainUiCovered(), focusedHere = isTopResumed)
        val all = android.view.WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            android.view.WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM
        window.setFlags(flags, all)
    }

    private fun findFlutterView(v: View): io.flutter.embedding.android.FlutterView? {
        if (v is io.flutter.embedding.android.FlutterView) return v
        if (v is android.view.ViewGroup) {
            for (i in 0 until v.childCount) findFlutterView(v.getChildAt(i))?.let { return it }
        }
        return null
    }

    private fun setGamepadBlock(block: Boolean, result: MethodChannel.Result) {
        setGamepadBlockInternal(block)
        result.success(true)
    }

    /**
     * Blocks or releases gamepad input, and — for a real game launch
     * ([markGameActive]) — opens or closes the session the bookkeeping in
     * [onPause]/[onResume] hangs off.
     *
     * The two are separate on purpose. The pad block auto-expires after
     * [autoUnlockDelay] so a launch that never hands off to an emulator can't
     * leave the pad dead, but a session routinely outlasts that timeout by
     * hours — expiring both together left every session longer than the timeout
     * with no "game active" flag, so the return path below silently did
     * nothing (including never clearing [gameLaunchTimestamp], which then
     * inflated the next session's elapsed time).
     *
     * App launches that only want the pad quiet during the handoff — the dock
     * and [launchPackage] — pass `markGameActive = false`.
     */
    private fun setGamepadBlockInternal(
        block: Boolean,
        autoUnlockDelay: Long = 30000,
        markGameActive: Boolean = true
    ) {
        gamepadBlocked = block
        if (markGameActive) isGameActive = block
        if (block && autoUnlockDelay > 0) {
            gamepadBlockTimeout?.removeCallbacksAndMessages(null)
            gamepadBlockTimeout = Handler(Looper.getMainLooper()).apply {
                postDelayed(Runnable {
                    // Release the pad only: the game is still running, and the
                    // session ends when the user returns, not on a timer.
                    gamepadBlocked = false
                }, autoUnlockDelay)
            }
        } else {
            gamepadBlockTimeout?.removeCallbacksAndMessages(null)
            gamepadBlockTimeout = null
        }
    }

    override fun startActivityForResult(intent: Intent, requestCode: Int, options: Bundle?) {
        // Every startActivity overload (ours and the plugins') ends up here.
        lastOutboundLaunchAt = android.os.SystemClock.uptimeMillis()
        super.startActivityForResult(intent, requestCode, options)
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        // Reaching here without a launch of ours means the user pressed Home
        // (or Recents): the bottom screen belongs to the device launcher now.
        if (isGameActive || gamepadBlocked || presentationHiddenForApp) return
        if (android.os.SystemClock.uptimeMillis() - lastOutboundLaunchAt < OUTBOUND_LAUNCH_GRACE_MS) return
        SecondaryDisplayActivity.instance?.let { bottom ->
            // Its own task on its own display: step it behind the device's
            // bottom launcher, which the system keeps there.
            if (bottom.moveTaskToBack(true)) bottomScreenHiddenForHome = true
            return
        }
        try {
            subScreenPresentation?.let {
                if (it.isShowing) {
                    it.hide()
                    presentationHiddenForHome = true
                }
            }
        } catch (e: Exception) {
            android.util.Log.w("MainActivity", "Hiding secondary on leave failed: ${e.message}")
        }
    }

    override fun onCloseSubScreen() {
        // A closed presentation has nothing left to restore on return.
        presentationHiddenForHome = false
        super.onCloseSubScreen()
        // The plugin calls this when the display goes away, or when this
        // activity is destroyed: the bottom-screen activity goes with it.
        if (isFinishing || isDestroyed) return
        SecondaryDisplayActivity.instance?.close()
    }

    /** Brings back the bottom screen hidden when the user left with Home. */
    private fun restoreSecondaryAfterHome() {
        if (bottomScreenHiddenForHome) {
            bottomScreenHiddenForHome = false
            SecondaryDisplayActivity.instance?.let { bottom ->
                focusTaskOf(bottom)
                focusMainUi("back from Home")
            }
        }
        if (!presentationHiddenForHome) return
        presentationHiddenForHome = false
        try {
            subScreenPresentation?.show()
        } catch (e: Exception) {
            android.util.Log.w("MainActivity", "Restoring secondary after Home failed: ${e.message}")
        }
    }

    override fun onPause() {
        super.onPause()
        isTopCovered = true
        SecondaryDisplayActivity.instance?.applyFocusRole()
        // Cuando la app va a segundo plano (RetroArch se abre), registrar el timestamp si no existe
        if (isGameActive && gameLaunchTimestamp == 0L) {
            gameLaunchTimestamp = System.currentTimeMillis()
        }
    }

    override fun onResume() {
        super.onResume()
        isTopCovered = false
        SecondaryDisplayActivity.instance?.applyFocusRole()

        restoreSecondaryAfterHome()

        // Android 9 and older only: bring back the Presentation hidden for a
        // dock app. Without a signal from the bottom display, resuming is the
        // best available sign the user is done with it.
        restoreSecondaryAfterApp()

        if (gameOnOtherDisplay) {
            // The bottom screen reports that game's close exactly. Resuming
            // here (screen back on, a tap on this screen) is not a close.
            if (!bottomScreenTracksGame) finishGameOnOtherDisplay()
        } else {
            reportGameReturned()
        }
    }

    /**
     * Tells Flutter the launched game is over and releases the pad. No-op when
     * no game session is open.
     */
    private fun reportGameReturned() {
        if (isGameActive) {
            // Calcular tiempo transcurrido desde el lanzamiento (si tenemos timestamp)
            var elapsedSeconds = 0
            if (gameLaunchTimestamp > 0L) {
                val currentTime = System.currentTimeMillis()
                elapsedSeconds = ((currentTime - gameLaunchTimestamp) / 1000).toInt()
            }
            
            // Notificar a Flutter que el juego terminó si estuvimos en segundo plano lo suficiente
            // (o si simplemente volvimos y el block estaba activo)
            if (elapsedSeconds >= 5 || gameLaunchTimestamp == 0L) {
                 methodChannel?.invokeMethod("onGameReturned", mapOf(
                    "elapsedSeconds" to elapsedSeconds
                ))
            }
            
            // SIEMPRE desbloquear gamepad al volver, para evitar quedar bloqueado
            setGamepadBlockInternal(false, 0)
            
            // Resetear timestamp
            gameLaunchTimestamp = 0
        }
    }

    // Gamepad event forwarding / blocking
    override fun dispatchGenericMotionEvent(motionEvent: MotionEvent): Boolean {
        // Swapped, this window shows the secondary UI: see dispatchKeyEvent.
        if (mainUiOnBottom()) return dispatchMotionFromSecondaryUi(motionEvent)
        if (handleGamepadMotion(motionEvent)) return true
        return super.dispatchGenericMotionEvent(motionEvent)
    }

    /**
     * Gamepad motion handling shared with the bottom screen, which forwards its
     * events here while it holds focus (screens swapped). True when consumed.
     */
    internal fun handleGamepadMotion(motionEvent: MotionEvent): Boolean {
        if (gamepadBlocked) return true
        return motionListener?.invoke(motionEvent) ?: false
    }

    /**
     * Gamepad key handling shared with the bottom screen (see
     * [handleGamepadMotion]). True when consumed; false lets the window's own
     * view, the one drawing the main UI, take it.
     */
    internal fun handleGamepadKey(keyEvent: KeyEvent): Boolean {
        if (keyEvent.keyCode == KeyEvent.KEYCODE_BACK) return true
        // Volume keys skip the gamepad plugin and the launch block (up to
        // 30 s) and go straight to Android, so the volume can always change.
        if (EventListener.isSystemKey(keyEvent.keyCode)) return false
        if (gamepadBlocked) return true
        return keyListener?.invoke(keyEvent) ?: false
    }

    override fun dispatchKeyEvent(keyEvent: KeyEvent): Boolean {
        // Swapped, this window shows the secondary UI; a key that reaches it
        // still drives the main UI on the bottom screen. Only volume keys
        // apply here, the secondary UI being touch-only.
        if (mainUiOnBottom()) {
            if (dispatchKeyFromSecondaryUi(keyEvent)) return true
            return EventListener.isSystemKey(keyEvent.keyCode) && super.dispatchKeyEvent(keyEvent)
        }
        // BACK is swallowed entirely (system and gamepad) inside handleGamepadKey.
        if (handleGamepadKey(keyEvent)) return true
        return super.dispatchKeyEvent(keyEvent)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && mainUiOnBottom()) onSecondaryUiFocused()
    }

    // Launcher methods
    private fun isDefaultLauncher(): Boolean {
        try {
            val intent = Intent(Intent.ACTION_MAIN)
            intent.addCategory(Intent.CATEGORY_HOME)
            val resolveInfo = packageManager.resolveActivity(intent, 0)
            val currentHomePackage = resolveInfo?.activityInfo?.packageName
            return currentHomePackage == packageName
        } catch (e: Exception) {
            println("Error checking default launcher: ${e.message}")
            return false
        }
    }

    private fun openDefaultAppsSettings() {
        try {
            val intent = Intent(android.provider.Settings.ACTION_HOME_SETTINGS)
            startActivity(intent)
        } catch (e: Exception) {
            // If HOME_SETTINGS is not available, try SETTINGS
            try {
                val intent = Intent(android.provider.Settings.ACTION_SETTINGS)
                startActivity(intent)
            } catch (e2: Exception) {
                println("Error opening settings: ${e2.message}")
            }
        }
    }

    override fun registerInputDeviceListener(
        listener: InputManager.InputDeviceListener,
        handler: Handler?
    ) {
        val inputManager = getSystemService(INPUT_SERVICE) as InputManager
        inputManager.registerInputDeviceListener(listener, null)
    }

    override fun registerKeyEventHandler(handler: (KeyEvent) -> Boolean) {
        keyListener = handler
    }

    override fun registerMotionEventHandler(handler: (MotionEvent) -> Boolean) {
        motionListener = handler
    }

    // BLOQUEAR COMPLETAMENTE el botón BACK del sistema
    override fun onBackPressed() {
        // NO hacer nada - bloquear completamente la navegación hacia atrás
        // Esto previene que el botón Back de consolas como Retroid Pocket
        // tenga cualquier efecto en la aplicación
    }

    // --- NEW ANDROID APPS/GAMES LOGIC (SCAN EVERYTHING) ---

    internal fun getInstalledApps(includeSystemApps: Boolean, result: MethodChannel.Result) {
        Thread {
            try {
                val pm = packageManager
                
                // Use queryIntentActivities to find ALL launchable apps (Main + Launcher)
                // This guarantees we see "everything" in the app drawer (Chrome, YouTube, etc.)
                val mainIntent = Intent(Intent.ACTION_MAIN, null)
                mainIntent.addCategory(Intent.CATEGORY_LAUNCHER)
                
                // Retrieve all activities that can be launched
                val resolveInfos = pm.queryIntentActivities(mainIntent, 0)
                
                val processedPackages = mutableSetOf<String>()
                val apps = mutableListOf<Map<String, Any>>()

                for (resolveInfo in resolveInfos) {
                    val activityInfo = resolveInfo.activityInfo
                    val packageName = activityInfo.packageName
                    
                    // Deduplicate
                    if (processedPackages.contains(packageName)) continue
                    processedPackages.add(packageName)

                    // Filter out our own app
                    if (packageName == this.packageName) continue

                    val appInfo = activityInfo.applicationInfo 
                    val isSystemApp = (appInfo.flags and ApplicationInfo.FLAG_SYSTEM) != 0
                    
                    // All Android apps are now treated the same
                    val isGame = false

                    val label = resolveInfo.loadLabel(pm).toString()

                    // Only name+package are consumed by the dock/picker on the
                    // Dart side, so we deliberately skip the extra per-app
                    // pm.getPackageInfo() round-trip that used to fetch
                    // firstInstallTime/versionName here — on a device with many
                    // installed apps that second PackageManager hit per app was
                    // the bulk of the "app drawer takes seconds to wake up" lag.
                    apps.add(mapOf(
                        "name" to label,
                        "package" to packageName,
                        "isSystemApp" to isSystemApp,
                        "isGame" to isGame
                    ))
                }
                
                // Sort by name
                apps.sortBy { (it["name"].toString()).lowercase() }
                
                runOnUiThread {
                    result.success(apps)
                }
            } catch (e: Exception) {
                runOnUiThread {
                    result.error("FETCH_FAILED", e.message, null)
                }
            }
        }.start()
    }






    private fun launchPackage(packageName: String, result: MethodChannel.Result) {
        try {
            val intent = packageManager.getLaunchIntentForPackage(packageName)
            if (intent != null) {
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                // Block gamepad for a short duration to prevent accidental inputs on return.
                // Not a game session: the caller owns that state, so leave isGameActive alone.
                setGamepadBlockInternal(true, 2000, markGameActive = false)

                startActivity(intent)
                result.success(true)
            } else {
                result.error("LAUNCH_FAILED", "Could not find launch intent for package", null)
            }
        } catch (e: Exception) {
            result.error("LAUNCH_FAILED", e.message, null)
        }
    }

    /**
     * Launches [packageName] preferring the secondary (bottom) display, falling
     * back to the default display if the OS rejects the targeted launch. Used by
     * the bottom-screen app dock.
     */
    internal fun launchPackageOnSecondaryDisplay(packageName: String, result: MethodChannel.Result) {
        try {
            val intent = packageManager.getLaunchIntentForPackage(packageName)
            if (intent == null) {
                result.error("LAUNCH_FAILED", "Could not find launch intent for package", null)
                return
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            // Block gamepad briefly to avoid accidental inputs on return. A dock
            // app is not a game session, so this must not set isGameActive.
            setGamepadBlockInternal(true, 2000, markGameActive = false)

            val dm = getSystemService(android.content.Context.DISPLAY_SERVICE) as android.hardware.display.DisplayManager
            val secondaryDisplay = dm.displays.firstOrNull { it.displayId != Display.DEFAULT_DISPLAY }
            // Apps open where the dock is: on the top screen while swapped.
            val dockDisplayId = if (screensSwapped) Display.DEFAULT_DISPLAY else secondaryDisplay?.displayId

            if (dockDisplayId != null) {
                try {
                    val options = android.app.ActivityOptions.makeBasic()
                        .setLaunchDisplayId(dockDisplayId)
                    startActivity(intent, options.toBundle())
                    // Android 10+: the app simply covers the bottom-screen
                    // activity, which comes back when it closes. Android 9 and
                    // older: the Presentation layers above it, so hide it.
                    if (!SecondaryDisplayActivity.isSupported) hideSecondaryForApp()
                    result.success(true)
                    return
                } catch (e: Exception) {
                    android.util.Log.w("MainActivity", "Secondary-display launch failed, falling back: ${e.message}")
                }
            }

            // Fallback: launch on the default (top) display.
            startActivity(intent)
            result.success(true)
        } catch (e: Exception) {
            result.error("LAUNCH_FAILED", e.message, null)
        }
    }

    /**
     * Android 9 and older: hides the Now Playing Presentation so an app or
     * game launched on its display is visible. It is a TYPE_PRESENTATION window
     * layered above every activity there. Restored by [restoreSecondaryAfterApp].
     */
    private fun hideSecondaryForApp() {
        try {
            subScreenPresentation?.let {
                if (it.isShowing) {
                    it.hide()
                    presentationHiddenForApp = true
                }
            }
        } catch (e: Exception) {
            android.util.Log.w("MainActivity", "Hiding secondary for app failed: ${e.message}")
        }
    }

    /** Restores the Now Playing Presentation hidden by [hideSecondaryForApp]. */
    private fun restoreSecondaryAfterApp() {
        if (!presentationHiddenForApp) return
        presentationHiddenForApp = false
        try {
            subScreenPresentation?.show()
        } catch (e: Exception) {
            android.util.Log.w("MainActivity", "Restoring secondary after app failed: ${e.message}")
        }
    }

    internal fun getAppIcon(packageName: String, result: MethodChannel.Result) {
        Thread {
            try {
                val iconDrawable = packageManager.getApplicationIcon(packageName)
                // The dock/picker never renders an icon larger than ~56dp, so
                // rasterize straight into a small target bitmap instead of
                // encoding the source drawable at its native resolution
                // (adaptive icons are often 192-432px). This shrinks both the
                // PNG encode here and the Image.memory decode on the Dart side,
                // which was making the dock feel sluggish while icons loaded.
                val targetPx = (ICON_TARGET_DP * resources.displayMetrics.density).toInt()
                val bitmap = android.graphics.Bitmap.createBitmap(
                    targetPx,
                    targetPx,
                    android.graphics.Bitmap.Config.ARGB_8888
                )
                val canvas = android.graphics.Canvas(bitmap)
                iconDrawable.setBounds(0, 0, targetPx, targetPx)
                iconDrawable.draw(canvas)

                val stream = ByteArrayOutputStream()
                bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, stream)
                val byteArray = stream.toByteArray()
                
                runOnUiThread {
                    result.success(byteArray)
                }
            } catch (e: Exception) {
                 runOnUiThread {
                    result.error("ICON_ERROR", e.message, null)
                }
            }
        }.start()
    }

    // --- SAF IMPLEMENTATION (Play Store Compliant) ---
    private var safResult: MethodChannel.Result? = null
    private val SAF_PICKER_REQUEST_CODE = 9999

    private fun openSafDirectoryPicker(initialUri: String?, result: MethodChannel.Result) {
        safResult = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            intent.addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            intent.addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
            if (!initialUri.isNullOrEmpty()) {
                intent.putExtra(
                    android.provider.DocumentsContract.EXTRA_INITIAL_URI,
                    Uri.parse(initialUri)
                )
            }
            startActivityForResult(intent, SAF_PICKER_REQUEST_CODE)
        } catch (e: Exception) {
            result.error("PICKER_FAILED", e.message, null)
            safResult = null
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == SAF_PICKER_REQUEST_CODE) {
            if (resultCode == android.app.Activity.RESULT_OK && data != null && data.data != null) {
                val uri = data.data!!
                try {
                    // Take persistable permission is CRITICAL for long-term access
                    val takeFlags: Int = Intent.FLAG_GRANT_READ_URI_PERMISSION or
                            Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                    contentResolver.takePersistableUriPermission(uri, takeFlags)
                    
                    // VALIDATION: Verify we can actually list the folder contents
                    val docId = android.provider.DocumentsContract.getTreeDocumentId(uri)
                    val childrenUri = android.provider.DocumentsContract.buildChildDocumentsUriUsingTree(uri, docId)
                    
                    val cursor = contentResolver.query(
                        childrenUri,
                        arrayOf(android.provider.DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                        null, null, null
                    )
                    
                    val canList = cursor != null && cursor.count >= 0
                    cursor?.close()
                    
                    if (!canList) {
                        println("SAF: Selected folder appears empty or inaccessible")
                    }
                    
                    safResult?.success(uri.toString())
                } catch (e: Exception) {
                    safResult?.error("PERMISSION_FAILED", "Failed to take persistable permission: ${e.message}", null)
                }
            } else {
                safResult?.success(null) // Cancelled
            }
            safResult = null
        }
    }

    /**
     * Walks a SAF tree with direct filesystem I/O instead of per-directory
     * DocumentsProvider queries, returning the same document URIs the SAF walk
     * would have produced.
     *
     * The SAF walk costs one `ContentResolver.query` per directory — a binder round
     * trip into ExternalStorageProvider that does the real directory read anyway.
     * Measured on a 98-directory / 9.3k-file library that is ~994 ms against ~266 ms
     * for the equivalent `java.io.File` walk. When the tree lives on primary external
     * storage and the app holds MANAGE_EXTERNAL_STORAGE, the provider buys nothing.
     *
     * URIs are built with [DocumentsContract.buildDocumentUriUsingTree] rather than
     * assembled by hand, so the strings are byte-identical to the SAF walk's. That
     * matters: `rom_path` is the identity of a ROM row, and re-encoding it even
     * slightly differently would orphan every row along with its favourite flag,
     * play time and per-game settings.
     *
     * Returns null — meaning "caller should use the SAF walk" — whenever the fast
     * path is not provably equivalent: non-primary volume (SD, USB OTG), permission
     * not held, the path not resolving to a readable directory, or any directory
     * failing to list mid-walk. It never reports a directory it could not read as
     * an empty one.
     */
    private fun fastWalkSafTree(
        uriString: String,
        recursive: Boolean,
        extensions: List<String>,
        ignoreHiddenFiles: Boolean,
        result: MethodChannel.Result
    ) {
        Thread {
            try {
                val uri = Uri.parse(uriString)

                // isExternalStorageManager() is API 30. minSdk is 24, and an
                // unguarded call throws NoSuchMethodError on anything older -- an
                // Error, not an Exception, so a `catch (Exception)` would miss it and
                // it would reach Android's default uncaught-exception handler, which
                // kills the whole process. Verified on a real API 28 device: removing
                // this clause and narrowing the catch below crashes the app on first
                // scan.
                // Below API 30 there is no manager permission to hold, so decline and
                // let the SAF walk run.
                val eligible = uri.authority == "com.android.externalstorage.documents" &&
                    android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.R &&
                    android.os.Environment.isExternalStorageManager()
                if (!eligible) {
                    runOnUiThread { result.success(null) }
                    return@Thread
                }

                val docId = if (android.provider.DocumentsContract.isDocumentUri(this, uri)) {
                    android.provider.DocumentsContract.getDocumentId(uri)
                } else {
                    android.provider.DocumentsContract.getTreeDocumentId(uri)
                }

                // Only the primary volume has a stable, derivable filesystem path.
                // "primary:emu/roms" -> "<external storage>/emu/roms"
                if (!docId.startsWith("primary:")) {
                    runOnUiThread { result.success(null) }
                    return@Thread
                }
                val relativeRoot = docId.removePrefix("primary:")
                val root = java.io.File(
                    android.os.Environment.getExternalStorageDirectory(),
                    relativeRoot
                )
                if (!root.isDirectory || !root.canRead()) {
                    runOnUiThread { result.success(null) }
                    return@Thread
                }

                val exts = extensions.map { it.lowercase() }.toSet()
                val out = mutableListOf<Map<String, Any>>()

                // Iterative walk; the directory stack holds (file, documentId) pairs so
                // each child's document id is built by simple concatenation.
                val stack = ArrayDeque<Pair<java.io.File, String>>()
                stack.addLast(root to docId)

                // File.isDirectory follows symlinks, so a symlinked cycle would loop
                // here forever. The DocumentsProvider never exposed one; direct I/O
                // can. Canonical paths already-descended are skipped.
                val visited = HashSet<String>()

                while (stack.isNotEmpty()) {
                    val (dir, dirDocId) = stack.removeLast()
                    if (!visited.add(dir.canonicalPath)) continue
                    // listFiles() returns null on an I/O or permission failure,
                    // which at this level is indistinguishable from an empty
                    // directory. Skipping it would report every file it holds as
                    // deleted, so decline the whole walk instead and let the SAF
                    // walk -- which reaches the tree through the
                    // DocumentsProvider rather than direct I/O -- answer. This is
                    // the contract the Dart side documents: null means "cannot
                    // serve this", never "no files".
                    val children = dir.listFiles()
                    if (children == null) {
                        android.util.Log.w(
                            "MainActivity",
                            "fastWalkSafTree: listFiles() failed for ${dir.path}, falling back"
                        )
                        runOnUiThread { result.success(null) }
                        return@Thread
                    }
                    // Sorted so the result order does not depend on filesystem order.
                    children.sortBy { it.name }

                    for (child in children) {
                        val name = child.name
                        if (ignoreHiddenFiles && name.trim().startsWith(".")) continue

                        val childDocId = "$dirDocId/$name"
                        if (child.isDirectory) {
                            if (recursive) stack.addLast(child to childDocId)
                            continue
                        }

                        if (exts.isNotEmpty()) {
                            // `dot > 0`, not `>= 0`: package:path treats a leading dot as
                            // part of the basename, so ".nes" has no extension there. With
                            // >= 0 the two walks would disagree on dotfiles whenever
                            // hidden files are shown.
                            val dot = name.lastIndexOf('.')
                            val ext = if (dot > 0) name.substring(dot + 1).lowercase() else ""
                            if (!exts.contains(ext)) continue
                        }

                        val fileUri = android.provider.DocumentsContract
                            .buildDocumentUriUsingTree(uri, childDocId)
                        out.add(
                            mapOf(
                                "uri" to fileUri.toString(),
                                "name" to name,
                                "size" to child.length()
                            )
                        )
                    }
                }

                runOnUiThread { result.success(out) }
            } catch (t: Throwable) {
                // Throwable, not Exception: an Error escaping this thread reaches
                // Android's default uncaught-exception handler, which kills the process
                // rather than leaving `result` merely uncompleted. Measured on API 28:
                // this catch alone recovers the pre-API-30
                // NoSuchMethodError and the scan finishes normally, so it is a genuine
                // second line of defence behind the SDK_INT guard, not decoration.
                // Falling back also avoids reporting an empty system, which would be
                // read as "every ROM for it was deleted".
                android.util.Log.w("MainActivity", "fastWalkSafTree failed, falling back: $t")
                runOnUiThread { result.success(null) }
            }
        }.start()
    }

    private fun listSafDirectory(uriString: String, result: MethodChannel.Result) {
        Thread {
            try {
                // Parsing URI and building doc children URI
                val uri = Uri.parse(uriString)
                
                // CRITICAL FIX: Use getDocumentId for document URIs (subdirectories)
                // getTreeDocumentId only works for tree roots, not subdirectories
                val docId = if (android.provider.DocumentsContract.isDocumentUri(this, uri)) {
                    android.provider.DocumentsContract.getDocumentId(uri)
                } else {
                    android.provider.DocumentsContract.getTreeDocumentId(uri)
                }
                
                val childrenUri = android.provider.DocumentsContract.buildChildDocumentsUriUsingTree(uri, docId)
                
                val children = mutableListOf<Map<String, Any>>()
                
                val cursor = contentResolver.query(
                    childrenUri,
                    arrayOf(
                        android.provider.DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                        android.provider.DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                        android.provider.DocumentsContract.Document.COLUMN_MIME_TYPE,
                        android.provider.DocumentsContract.Document.COLUMN_SIZE,
                        android.provider.DocumentsContract.Document.COLUMN_LAST_MODIFIED
                    ),
                    null,
                    null,
                    null
                )
                
                cursor?.use {
                    while (it.moveToNext()) {
                        val id = it.getString(0)
                        val name = it.getString(1)
                        val mimeType = it.getString(2)
                        val size = it.getLong(3)
                        val lastModified = it.getLong(4)
                        val isDir = mimeType == android.provider.DocumentsContract.Document.MIME_TYPE_DIR
                        
                        // Build individual URI for the file (needed for opening)
                        val fileUri = android.provider.DocumentsContract.buildDocumentUriUsingTree(uri, id)
                        
                        children.add(mapOf(
                            "uri" to fileUri.toString(), // Fix: Dart expects "uri"
                            "path" to fileUri.toString(), // Keep "path" for backward compatibility
                            "name" to name,
                            "isDirectory" to isDir,
                            "size" to size,
                            "lastModified" to lastModified
                        ))
                    }
                }
                
                runOnUiThread {
                    result.success(children)
                }
                
            } catch (e: Exception) {
                runOnUiThread {
                    result.error("LIST_FAILED", e.message, null)
                }
            }
        }.start()
    }

    private fun hasSafPermission(uriString: String, result: MethodChannel.Result) {
        try {
            val uri = Uri.parse(uriString)
            val hasPermission = contentResolver.persistedUriPermissions.any { permission ->
                permission.uri == uri && permission.isReadPermission && permission.isWritePermission
            }
            result.success(hasPermission)
        } catch (e: Exception) {
            result.success(false)
        }
    }

    /**
     * Releases the persisted grant of the folder tree [uriString] names, and only that
     * folder's: a folder inside it or around it, picked on its own, holds a grant of its own.
     * The held grant is matched by provider and decoded folder id, so `primary%3AROMs` and
     * `primary:ROMs` are the same folder. Answers whether a grant was released; never fails.
     */
    private fun releaseSafPermission(uriString: String, result: MethodChannel.Result) {
        try {
            val uri = Uri.parse(uriString)
            if (!android.provider.DocumentsContract.isTreeUri(uri)) {
                result.success(false)
                return
            }
            val treeId = android.provider.DocumentsContract.getTreeDocumentId(uri)
            var released = false
            for (permission in contentResolver.persistedUriPermissions) {
                val held = permission.uri
                if (held.authority != uri.authority ||
                    !android.provider.DocumentsContract.isTreeUri(held) ||
                    android.provider.DocumentsContract.getTreeDocumentId(held) != treeId
                ) {
                    continue
                }
                var flags = 0
                if (permission.isReadPermission) flags = flags or Intent.FLAG_GRANT_READ_URI_PERMISSION
                if (permission.isWritePermission) flags = flags or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                try {
                    contentResolver.releasePersistableUriPermission(held, flags)
                    released = true
                } catch (e: Exception) {
                    android.util.Log.w("MainActivity", "Could not release a SAF permission: ${e.message}")
                }
            }
            result.success(released)
        } catch (e: Exception) {
            android.util.Log.w("MainActivity", "Could not release a SAF permission: ${e.message}")
            result.success(false)
        }
    }

    private fun deleteSafFile(uriString: String, result: MethodChannel.Result) {
        Thread {
            try {
                val uri = Uri.parse(uriString)

                // Determine the document ID: supports both tree URIs and document URIs
                val docId = if (android.provider.DocumentsContract.isDocumentUri(this, uri)) {
                    android.provider.DocumentsContract.getDocumentId(uri)
                } else {
                    android.provider.DocumentsContract.getTreeDocumentId(uri)
                }

                // Build the child document URI if needed
                val deleteUri = if (android.provider.DocumentsContract.isTreeUri(uri)) {
                    android.provider.DocumentsContract.buildDocumentUriUsingTree(uri, docId)
                } else {
                    uri
                }

                val deleted = android.provider.DocumentsContract.deleteDocument(contentResolver, deleteUri)
                runOnUiThread { result.success(deleted) }
            } catch (e: Exception) {
                android.util.Log.e("MainActivity", "deleteSafFile error: ${e.message}")
                runOnUiThread { result.error("DELETE_FAILED", e.message, null) }
            }
        }.start()
    }

    private fun safDocumentUri(uriString: String): Uri {
        val uri = Uri.parse(uriString)
        val documentId = if (android.provider.DocumentsContract.isDocumentUri(this, uri)) {
            android.provider.DocumentsContract.getDocumentId(uri)
        } else {
            android.provider.DocumentsContract.getTreeDocumentId(uri)
        }
        return if (android.provider.DocumentsContract.isTreeUri(uri)) {
            android.provider.DocumentsContract.buildDocumentUriUsingTree(uri, documentId)
        } else {
            uri
        }
    }

    private fun createSafDirectory(uriString: String, name: String, result: MethodChannel.Result) {
        Thread {
            try {
                val created = android.provider.DocumentsContract.createDocument(
                    contentResolver,
                    safDocumentUri(uriString),
                    android.provider.DocumentsContract.Document.MIME_TYPE_DIR,
                    name
                )
                runOnUiThread { result.success(created?.toString()) }
            } catch (e: Exception) {
                runOnUiThread { result.error("CREATE_DIRECTORY_FAILED", e.message, null) }
            }
        }.start()
    }

    private fun moveSafFile(
        sourceUriString: String,
        targetUriString: String,
        name: String,
        result: MethodChannel.Result
    ) {
        Thread {
            var created: Uri? = null
            try {
                val sourceUri = Uri.parse(sourceUriString)
                val targetUri = safDocumentUri(targetUriString)
                val createdFile = android.provider.DocumentsContract.createDocument(
                    contentResolver,
                    targetUri,
                    "application/octet-stream",
                    name
                ) ?: throw java.io.IOException("Could not create target file")
                created = createdFile

                contentResolver.openInputStream(sourceUri)?.use { input ->
                    contentResolver.openOutputStream(createdFile, "w")?.use { output ->
                        input.copyTo(output)
                    } ?: throw java.io.IOException("Could not open target file")
                } ?: throw java.io.IOException("Could not open source file")

                if (!android.provider.DocumentsContract.deleteDocument(contentResolver, sourceUri)) {
                    throw java.io.IOException("Could not remove source file")
                }
                created = null
                runOnUiThread { result.success(true) }
            } catch (e: Exception) {
                // A move is copy-then-delete for SAF. Remove only the file we
                // created if either step fails, so a retry cannot leave duplicates.
                created?.let { destinationUri ->
                    runCatching {
                        android.provider.DocumentsContract.deleteDocument(
                            contentResolver,
                            destinationUri
                        )
                    }
                }
                runOnUiThread { result.error("MOVE_FILE_FAILED", e.message, null) }
            }
        }.start()
    }

    private fun writeSafFile(
        uriString: String,
        name: String,
        contents: ByteArray,
        result: MethodChannel.Result
    ) {
        Thread {
            try {
                val parentUri = Uri.parse(uriString)
                val parentDocumentUri = safDocumentUri(uriString)
                val treeUri = if (android.provider.DocumentsContract.isTreeUri(parentUri)) {
                    parentUri
                } else {
                    android.provider.DocumentsContract.buildTreeDocumentUri(
                        parentUri.authority!!,
                        android.provider.DocumentsContract.getDocumentId(parentUri)
                    )
                }
                val parentId = android.provider.DocumentsContract.getDocumentId(parentDocumentUri)
                val childrenUri = android.provider.DocumentsContract.buildChildDocumentsUriUsingTree(
                    treeUri,
                    parentId
                )
                var fileUri: Uri? = null
                contentResolver.query(
                    childrenUri,
                    arrayOf(
                        android.provider.DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                        android.provider.DocumentsContract.Document.COLUMN_DISPLAY_NAME
                    ),
                    null,
                    null,
                    null
                )?.use { cursor ->
                    while (cursor.moveToNext()) {
                        if (cursor.getString(1) == name) {
                            fileUri = android.provider.DocumentsContract.buildDocumentUriUsingTree(
                                treeUri,
                                cursor.getString(0)
                            )
                            break
                        }
                    }
                }
                if (fileUri == null) {
                    fileUri = android.provider.DocumentsContract.createDocument(
                        contentResolver,
                        parentDocumentUri,
                        "audio/x-mpegurl",
                        name
                    )
                }
                val outputUri = fileUri ?: throw java.io.IOException("Could not create playlist")
                contentResolver.openOutputStream(outputUri, "w")?.use { output ->
                    output.write(contents)
                } ?: throw java.io.IOException("Could not open playlist")
                runOnUiThread { result.success(true) }
            } catch (e: Exception) {
                runOnUiThread { result.error("WRITE_FILE_FAILED", e.message, null) }
            }
        }.start()
    }

    /**
     * Bytes still writable by this app on the volume holding [path], or null
     * when that can't be answered.
     *
     * Backs the RomM bulk sync's pre-flight check ("does this platform fit?").
     * usableSpace — rather than freeSpace — is the honest number: it accounts
     * for the reserve the OS keeps back, so it matches what a download can
     * actually claim.
     *
     * Returns null rather than 0 for an unknown or missing volume: the Dart
     * side treats null as "no opinion" and lets the sync proceed, and a 0
     * would read as a full disk and warn about a problem that isn't there.
     * The caller passes a path that exists (it walks up to the nearest
     * existing ancestor first), so 0 here really does mean "not on a volume
     * this app can see".
     */
    private fun getFreeSpace(path: String, result: MethodChannel.Result) {
        Thread {
            val bytes = try {
                java.io.File(path).usableSpace.takeIf { it > 0L }
            } catch (e: Exception) {
                android.util.Log.w("MainActivity", "Free space for $path unavailable: ${e.message}")
                null
            }
            runOnUiThread { result.success(bytes) }
        }.start()
    }

    private fun getSafFileSize(uriString: String, result: MethodChannel.Result) {
        Thread {
            try {
                val uri = Uri.parse(uriString)
                var size: Long = 0
                val cursor = contentResolver.query(
                    uri,
                    arrayOf(android.provider.DocumentsContract.Document.COLUMN_SIZE),
                    null, null, null
                )
                cursor?.use {
                    if (it.moveToFirst()) {
                        size = it.getLong(0)
                    }
                }
                runOnUiThread { result.success(size) }
            } catch (e: Exception) {
                runOnUiThread { result.error("SIZE_FAILED", e.message, null) }
            }
        }.start()
    }

    private fun readSafFileRange(uriString: String, offset: Long, length: Int, result: MethodChannel.Result) {
        Thread {
            try {
                val uri = Uri.parse(uriString)
                val pfd = contentResolver.openFileDescriptor(uri, "r")
                
                if (pfd == null) {
                    runOnUiThread { result.error("READ_FAILED", "Could not open file descriptor", null) }
                    return@Thread
                }

                pfd.use { descriptor ->
                    val fileDescriptor = descriptor.fileDescriptor
                    val inputStream = java.io.FileInputStream(fileDescriptor)
                    
                    inputStream.use { stream ->
                        // Skip to the offset
                        if (offset > 0) {
                            stream.skip(offset)
                        }

                        val buffer = ByteArray(length)
                        var totalRead = 0
                        while (totalRead < length) {
                            val read = stream.read(buffer, totalRead, length - totalRead)
                            if (read == -1) break
                            totalRead += read
                        }

                        // Adjust buffer if we read less than requested
                        val finalBuffer = if (totalRead < length) {
                            buffer.copyOf(totalRead)
                        } else {
                            buffer
                        }

                        runOnUiThread {
                            result.success(finalBuffer)
                        }
                    }
                }
            } catch (e: Exception) {
                runOnUiThread {
                    result.error("READ_FAILED", e.message, null)
                }
            }
        }.start()
    }

    /**
     * Opens a SAF document and detaches its file descriptor for native code.
     *
     * The CHD reader seeks all over a multi-gigabyte disc image, so going back
     * through this channel per read would cost thousands of round trips. The
     * descriptor is detached rather than closed here: whoever asked for it owns
     * it, and the native reader closes it when it closes the disc.
     */
    private fun openSafFileDescriptor(uriString: String, result: MethodChannel.Result) {
        Thread {
            try {
                val uri = Uri.parse(uriString)
                val pfd = contentResolver.openFileDescriptor(uri, "r")

                if (pfd == null) {
                    runOnUiThread { result.error("OPEN_FAILED", "Could not open file descriptor", null) }
                    return@Thread
                }

                val fd = pfd.detachFd()
                runOnUiThread { result.success(fd) }
            } catch (e: Exception) {
                runOnUiThread {
                    result.error("OPEN_FAILED", e.message, null)
                }
            }
        }.start()
    }

    private fun readSafFile(uriString: String, result: MethodChannel.Result) {
        Thread {
            try {
                val uri = Uri.parse(uriString)
                val pfd = contentResolver.openFileDescriptor(uri, "r")
                
                if (pfd == null) {
                    runOnUiThread { result.error("READ_FAILED", "Could not open file descriptor", null) }
                    return@Thread
                }

                pfd.use { descriptor ->
                    val fileDescriptor = descriptor.fileDescriptor
                    val inputStream = java.io.FileInputStream(fileDescriptor)
                    
                    inputStream.use { stream ->
                        val outputStream = java.io.ByteArrayOutputStream()
                        val buffer = ByteArray(8192)
                        var read: Int
                        while (stream.read(buffer).also { read = it } != -1) {
                            outputStream.write(buffer, 0, read)
                        }
                        
                        runOnUiThread {
                            result.success(outputStream.toByteArray())
                        }
                    }
                }
            } catch (e: Exception) {
                runOnUiThread {
                    result.error("READ_FAILED", e.message, null)
                }
            }
        }.start()
    }

    private fun findEmulatorDocumentProvider(packageName: String, result: MethodChannel.Result) {
        Thread {
            try {
                val pm = packageManager
                
                val packageInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    pm.getPackageInfo(packageName, PackageManager.GET_PROVIDERS)
                } else {
                    @Suppress("DEPRECATION")
                    pm.getPackageInfo(packageName, PackageManager.GET_PROVIDERS)
                }
                
                val providers = packageInfo.providers ?: emptyArray()
                
                for (provider in providers) {
                    val authority = provider.authority ?: continue
                    
                    try {
                        val rootsUri = android.provider.DocumentsContract.buildRootsUri(authority)
                        val cursor = contentResolver.query(
                            rootsUri,
                            arrayOf(
                                android.provider.DocumentsContract.Root.COLUMN_ROOT_ID,
                                android.provider.DocumentsContract.Root.COLUMN_DOCUMENT_ID,
                                android.provider.DocumentsContract.Root.COLUMN_TITLE,
                                android.provider.DocumentsContract.Root.COLUMN_SUMMARY
                            ),
                            null, null, null
                        )
                        
                        cursor?.use {
                            while (it.moveToNext()) {
                                val rootId = it.getString(0)
                                val documentId = it.getString(1)
                                val title = it.getString(2)
                                val summary = it.getString(3)
                                
                                val treeUri = android.provider.DocumentsContract.buildTreeDocumentUri(authority, documentId)
                                
                                // Verify we can actually list children
                                val childrenUri = android.provider.DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, documentId)
                                val childCursor = contentResolver.query(
                                    childrenUri,
                                    arrayOf(android.provider.DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                                    null, null, null
                                )
                                
                                val hasAccess = childCursor != null
                                childCursor?.close()
                                
                                if (hasAccess) {
                                    runOnUiThread {
                                        result.success(mapOf(
                                            "authority" to authority,
                                            "rootId" to rootId,
                                            "documentId" to documentId,
                                            "title" to title,
                                            "summary" to summary,
                                            "treeUri" to treeUri.toString()
                                        ))
                                    }
                                    return@Thread
                                }
                            }
                        }
                    } catch (e: Exception) {
                        continue
                    }
                }
                
                runOnUiThread {
                    result.success(null)
                }
            } catch (e: Exception) {
                runOnUiThread {
                    result.error("PROVIDER_ERROR", e.message, null)
                }
            }
        }.start()
    }

    private fun mirrorEmulatorNand(packageName: String, emulatorName: String, result: MethodChannel.Result) {
        Thread {
            try {
                val externalDir = getExternalFilesDir(null) ?: run {
                    runOnUiThread { result.success(null) }
                    return@Thread
                }
                val mirrorRoot = File(externalDir, "switch_mirrors/$emulatorName/nand")
                mirrorRoot.mkdirs()

                val normalPath = "/storage/emulated/0/Android/data/$packageName/files"
                val bypassPath = "/storage/emulated/0/Android/\u200bdata/$packageName/files"

                var sourceDir: File? = null

                // 1. Try normal path first
                val normalFile = File(normalPath)
                if (normalFile.exists() && normalFile.canRead()) {
                    sourceDir = normalFile
                }

                // 2. Try SAF ExternalStorageProvider trick (Android 11-12)
                if (sourceDir == null) {
                    try {
                        val treeUri = android.provider.DocumentsContract.buildTreeDocumentUri(
                            "com.android.externalstorage.documents",
                            "primary:Android/data/$packageName/files"
                        )
                        val docId = android.provider.DocumentsContract.getTreeDocumentId(treeUri)
                        val childrenUri = android.provider.DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, docId)
                        val cursor = contentResolver.query(
                            childrenUri,
                            arrayOf(android.provider.DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                            null, null, null
                        )
                        if (cursor != null) {
                            cursor.close()
                            // If we can list, mirror via SAF
                            mirrorViaSaf(treeUri, mirrorRoot)
                            runOnUiThread { result.success(mirrorRoot.absolutePath) }
                            return@Thread
                        }
                    } catch (e: Exception) {
                        // SAF trick failed
                    }
                }

                // 3. Try zero-width bypass (Android 14+)
                if (sourceDir == null) {
                    try {
                        val bypassFile = File(bypassPath)
                        if (bypassFile.exists() && bypassFile.canRead()) {
                            sourceDir = bypassFile
                        }
                    } catch (e: Exception) {
                        // Bypass failed
                    }
                }

                if (sourceDir == null) {
                    runOnUiThread { result.success(null) }
                    return@Thread
                }

                // Mirror from filesystem source
                mirrorDirectory(sourceDir, mirrorRoot)
                runOnUiThread { result.success(mirrorRoot.absolutePath) }
            } catch (e: Exception) {
                runOnUiThread {
                    result.error("MIRROR_ERROR", e.message, null)
                }
            }
        }.start()
    }

    private fun mirrorDirectory(source: File, dest: File) {
        if (!source.exists()) return
        if (source.isDirectory) {
            dest.mkdirs()
            source.listFiles()?.forEach { child ->
                mirrorDirectory(child, File(dest, child.name))
            }
        } else {
            if (!dest.exists() || dest.length() != source.length()) {
                source.copyTo(dest, overwrite = true)
            }
            // Preserve timestamp
            try {
                dest.setLastModified(source.lastModified())
            } catch (_: Exception) {}
        }
    }

    private fun mirrorViaSaf(treeUri: android.net.Uri, destRoot: File) {
        val docId = android.provider.DocumentsContract.getTreeDocumentId(treeUri)
        mirrorSafRecursive(treeUri, docId, destRoot)
    }

    private fun mirrorSafRecursive(treeUri: android.net.Uri, documentId: String, destDir: File) {
        val childrenUri = android.provider.DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, documentId)
        val cursor = contentResolver.query(
            childrenUri,
            arrayOf(
                android.provider.DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                android.provider.DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                android.provider.DocumentsContract.Document.COLUMN_MIME_TYPE,
                android.provider.DocumentsContract.Document.COLUMN_SIZE
            ),
            null, null, null
        )
        
        cursor?.use {
            while (it.moveToNext()) {
                val id = it.getString(0)
                val name = it.getString(1)
                val mimeType = it.getString(2)
                val size = it.getLong(3)
                val isDir = mimeType == android.provider.DocumentsContract.Document.MIME_TYPE_DIR
                val destFile = File(destDir, name)
                
                if (isDir) {
                    destFile.mkdirs()
                    mirrorSafRecursive(treeUri, id, destFile)
                } else {
                    if (!destFile.exists() || destFile.length() != size) {
                        val fileUri = android.provider.DocumentsContract.buildDocumentUriUsingTree(treeUri, id)
                        contentResolver.openInputStream(fileUri)?.use { input ->
                            destFile.outputStream().use { output ->
                                input.copyTo(output)
                            }
                        }
                    }
                }
            }
        }
    }

    private fun getExternalStorageVolumes(result: MethodChannel.Result) {
        try {
            val volumes = mutableListOf<Map<String, Any>>()
            val storageManager = getSystemService(android.content.Context.STORAGE_SERVICE) as android.os.storage.StorageManager

            // getExternalFilesDirs returns one entry per available storage volume.
            val externalDirs = getExternalFilesDirs(null)

            for (dir in externalDirs) {
                if (dir == null) continue

                // Strip /Android/data/<package>/files to get volume root
                var rootPath = dir.absolutePath
                val androidIdx = rootPath.indexOf("/Android/data/")
                if (androidIdx >= 0) rootPath = rootPath.substring(0, androidIdx)

                var description = "External Storage"
                var isRemovable = true
                val isPrimary = rootPath.contains("/emulated/0") ||
                        rootPath == android.os.Environment.getExternalStorageDirectory()?.absolutePath

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    try {
                        val volume = storageManager.getStorageVolume(dir)
                        if (volume != null) {
                            description = volume.getDescription(this) ?: description
                            isRemovable = volume.isRemovable
                        }
                    } catch (_: Exception) {}
                }

                if (isPrimary) description = "Internal Storage"

                volumes.add(mapOf(
                    "path" to rootPath,
                    "description" to description,
                    "isInternal" to isPrimary,
                    "isRemovable" to isRemovable
                ))
            }

            result.success(volumes)
        } catch (e: Exception) {
            result.error("STORAGE_ERROR", e.message, null)
        }
    }

    private fun installApk(filePath: String, result: MethodChannel.Result) {
        val file = File(filePath)
        if (!file.exists()) {
            result.error("FILE_NOT_FOUND", "APK file not found at $filePath", null)
            return
        }

        // Check if we have permission to install packages (Android 8.0+)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (!packageManager.canRequestPackageInstalls()) {
                try {
                    val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES)
                    intent.data = Uri.parse("package:$packageName")
                    intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
                    startActivity(intent)
                    result.error("PERMISSION_DENIED", "Install unknown apps permission required", null)
                    return
                } catch (e: Exception) {
                    result.error("INTENT_ERROR", "Could not open install settings: ${e.message}", null)
                    return
                }
            }
        }

        try {
            val contentUri = FileProvider.getUriForFile(
                this,
                "$packageName.fileprovider",
                file
            )

            val intent = Intent(Intent.ACTION_VIEW)
            intent.setDataAndType(contentUri, "application/vnd.android.package-archive")
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(intent)
            result.success(true)
        } catch (e: Exception) {
            result.error("INSTALL_ERROR", "Failed to launch installer: ${e.message}", null)
        }
    }

    /// Opens the system share sheet with [filePath] attached, e.g. so a user
    /// can send their log zip straight to Discord. The file must sit under a
    /// path covered by file_provider_paths.xml (the cache dir is).
    private fun shareFile(filePath: String, mimeType: String, title: String?, result: MethodChannel.Result) {
        try {
            val file = File(filePath)
            if (!file.exists()) {
                result.error("FILE_NOT_FOUND", "File not found: $filePath", null)
                return
            }
            val contentUri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
            val send = Intent(Intent.ACTION_SEND).apply {
                type = mimeType
                putExtra(Intent.EXTRA_STREAM, contentUri)
                clipData = android.content.ClipData.newRawUri(file.name, contentUri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(Intent.createChooser(send, title))
            result.success(true)
        } catch (e: Exception) {
            result.error("SHARE_ERROR", "Failed to share file: ${e.message}", null)
        }
    }
}
