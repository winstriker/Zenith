package it.winstriker.zenith

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.location.LocationManager
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject

/**
 * Automatic flight detection, Android side. Platform APIs only, so that it
 * works the same in the build without Google Play Services:
 * - LocationManager proximity alerts around the watched airports
 *   (FlightDetectionReceiver);
 * - at one, a foreground service (FlightDetectionService) running
 *   `flightDetectionMain` in its own Flutter engine, which does the rest.
 * Or, with "tap to start", a notification that starts the service when
 * tapped: for phones that don't let it start from the background.
 */
object FlightDetection {
    private const val TAG = "FlightDetection"
    private const val PREFS = "flight_detection"
    private const val ACTION_PROXIMITY = "it.winstriker.zenith.PROXIMITY"
    private const val RADIUS_METRES = 3000f

    // iOS monitors at most 20 regions; the Dart side keeps to it.
    private const val MAX_AIRPORTS = 20

    const val EXTRA_AIRPORT = "airport"
    const val CHANNEL_RUNNING = "flight_detection"
    private const val CHANNEL_PROMPT = "flight_detection_prompt"
    private const val CHANNEL_RECORDED = "flight_detection_recorded"
    const val PROMPT_ID = 4302
    private const val RECORDED_ID = 4303

    /** `zenith/flight_detection`, from MainActivity. */
    fun handle(context: Context, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "watch" -> {
                val airports = JSONArray()
                call.argument<List<Map<String, Any?>>>("airports")?.forEach {
                    airports.put(JSONObject(it))
                }
                val prefs = prefs(context)
                // Setting an alert up again where the phone already is
                // fires it: only when the airports changed, or the alerts
                // went with a force stop.
                val unchanged = prefs.getString("airports", null) == airports.toString() &&
                    (airports.length() == 0 ||
                        proximityIntent(context, 0, null, PendingIntent.FLAG_NO_CREATE) != null)
                prefs.edit()
                    .putString("airports", airports.toString())
                    .putBoolean("tapToArm", call.argument<Boolean>("tapToArm") ?: false)
                    .apply()
                if (!unchanged) register(context)
                result.success(null)
            }
            "isRunning" -> result.success(FlightDetectionService.running)
            "start" -> {
                // From the app in the foreground: always allowed.
                ContextCompat.startForegroundService(context, serviceIntent(context, null))
                result.success(null)
            }
            "stop" -> {
                if (FlightDetectionService.running) {
                    context.startService(FlightDetectionService.stopIntent(context))
                }
                result.success(null)
            }
            "batteryUnrestricted" -> result.success(
                context.getSystemService(PowerManager::class.java)
                    .isIgnoringBatteryOptimizations(context.packageName),
            )
            "requestBatteryExemption" -> {
                @SuppressLint("BatteryLife")
                val intent = Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:${context.packageName}"),
                )
                context.startActivity(intent)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun prefs(context: Context) =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /**
     * Replaces the proximity alerts with the saved airports. Alerts don't
     * survive a reboot, an update or the app being force-stopped: this runs
     * again after the first two, and whenever the app starts.
     */
    @SuppressLint("MissingPermission")
    fun register(context: Context) {
        val manager = context.getSystemService(LocationManager::class.java)
        for (i in 0 until MAX_AIRPORTS) {
            val old = proximityIntent(context, i, null, PendingIntent.FLAG_NO_CREATE) ?: continue
            manager.removeProximityAlert(old)
            old.cancel()
        }
        val airports = JSONArray(prefs(context).getString("airports", "[]"))
        try {
            for (i in 0 until minOf(airports.length(), MAX_AIRPORTS)) {
                val airport = airports.getJSONObject(i)
                manager.addProximityAlert(
                    airport.getDouble("latitude"),
                    airport.getDouble("longitude"),
                    RADIUS_METRES,
                    -1,
                    proximityIntent(
                        context,
                        i,
                        airport.optString("name"),
                        PendingIntent.FLAG_UPDATE_CURRENT,
                    )!!,
                )
            }
        } catch (e: SecurityException) {
            // Location not allowed (all the time): the settings page says so.
            Log.w(TAG, "Airports not watched", e)
        }
    }

    private fun proximityIntent(context: Context, index: Int, airport: String?, flags: Int): PendingIntent? {
        val intent = Intent(context, FlightDetectionReceiver::class.java)
            .setAction(ACTION_PROXIMITY)
            .putExtra(EXTRA_AIRPORT, airport)
        // Mutable: LocationManager adds whether it is entering or leaving.
        val mutable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
        return PendingIntent.getBroadcast(context, index, intent, flags or mutable)
    }

    fun serviceIntent(context: Context, airport: String?): Intent =
        Intent(context, FlightDetectionService::class.java).putExtra(EXTRA_AIRPORT, airport)

    /** At a watched airport. */
    fun onEnter(context: Context, airport: String?) {
        if (FlightDetectionService.running) return
        if (!prefs(context).getBoolean("tapToArm", false)) {
            try {
                ContextCompat.startForegroundService(context, serviceIntent(context, airport))
                return
            } catch (e: IllegalStateException) {
                // ForegroundServiceStartNotAllowedException: battery
                // optimisation is on, or the phone doesn't allow it.
                Log.w(TAG, "Detection can't start from the background", e)
            }
        }
        prompt(context, airport)
    }

    /** Asks the pilot to start detection: tapping starts it. */
    fun prompt(context: Context, airport: String?) {
        val intent = serviceIntent(context, airport)
        val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        // A tap lets an app start a foreground service from the background.
        val start = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            PendingIntent.getForegroundService(context, 0, intent, flags)
        } else {
            PendingIntent.getService(context, 0, intent, flags)
        }
        post(
            context,
            PROMPT_ID,
            NotificationCompat.Builder(context, CHANNEL_PROMPT)
                .setContentTitle("At ${airport ?: "an airfield"}")
                .setContentText("Tap to watch for your take-off")
                .setContentIntent(start)
                .setAutoCancel(true),
        )
    }

    /** A detected flight was saved as a temporary flight. */
    fun recorded(context: Context) = post(
        context,
        RECORDED_ID,
        NotificationCompat.Builder(context, CHANNEL_RECORDED)
            .setContentTitle("Flight recorded")
            .setContentText("Tap to complete it and add it to your logbook")
            .setContentIntent(openApp(context))
            .setAutoCancel(true),
    )

    fun openApp(context: Context): PendingIntent = PendingIntent.getActivity(
        context,
        0,
        context.packageManager.getLaunchIntentForPackage(context.packageName),
        PendingIntent.FLAG_IMMUTABLE,
    )

    @SuppressLint("MissingPermission")
    private fun post(context: Context, id: Int, builder: NotificationCompat.Builder) {
        createChannels(context)
        try {
            NotificationManagerCompat.from(context)
                .notify(id, builder.setSmallIcon(R.drawable.ic_notification_location).build())
        } catch (e: SecurityException) {
            Log.w(TAG, "Notifications not allowed", e)
        }
    }

    fun createChannels(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        context.getSystemService(NotificationManager::class.java).createNotificationChannels(
            listOf(
                NotificationChannel(
                    CHANNEL_RUNNING,
                    "Flight detection",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply { description = "While Zenith watches for a take-off or records a detected flight" },
                NotificationChannel(
                    CHANNEL_PROMPT,
                    "Airfield reached",
                    NotificationManager.IMPORTANCE_DEFAULT,
                ).apply { description = "Tap to start flight detection (\"Tap to start\" setting)" },
                NotificationChannel(
                    CHANNEL_RECORDED,
                    "Detected flights",
                    NotificationManager.IMPORTANCE_DEFAULT,
                ).apply { description = "A detected flight was saved, to complete" },
            ),
        )
    }
}

/** Proximity alerts, and setting them up again after a reboot or update. */
class FlightDetectionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED ->
                FlightDetection.register(context)
            else -> if (intent.getBooleanExtra(LocationManager.KEY_PROXIMITY_ENTERING, false)) {
                FlightDetection.onEnter(context, intent.getStringExtra(FlightDetection.EXTRA_AIRPORT))
            }
        }
    }
}

/**
 * Keeps detection running while at an airfield or flying, with a silent
 * notification, and runs it in the detection engine.
 */
class FlightDetectionService : Service() {
    companion object {
        private const val TAG = "FlightDetection"
        private const val ACTION_STOP = "it.winstriker.zenith.STOP_DETECTION"
        private const val NOTIFICATION_ID = 4301

        @Volatile
        var running = false
            private set

        // Kept for as long as the process lives rather than with the
        // service: the database the app's engine shares with it may run in
        // an isolate this engine started.
        private var channel: MethodChannel? = null

        fun stopIntent(context: Context): Intent =
            Intent(context, FlightDetectionService::class.java).setAction(ACTION_STOP)
    }

    private var airport: String? = null
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            // Dart saves what was detected, then says it is done.
            if (running) channel?.invokeMethod("stop", null) else stopSelf()
            return START_NOT_STICKY
        }
        NotificationManagerCompat.from(this).cancel(FlightDetection.PROMPT_ID)
        if (running) return START_NOT_STICKY
        airport = intent?.getStringExtra(FlightDetection.EXTRA_AIRPORT)
        try {
            ServiceCompat.startForeground(
                this,
                NOTIFICATION_ID,
                notification(recording = false),
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION else 0,
            )
        } catch (e: Exception) {
            // Not allowed from the background after all (or no location
            // permission): ask instead.
            Log.w(TAG, "Detection can't run in the foreground", e)
            FlightDetection.prompt(this, airport)
            stopSelf()
            return START_NOT_STICKY
        }
        running = true
        // GPS fixes wake the CPU; working on them needs it awake.
        wakeLock = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "zenith:flight_detection")
            .apply { acquire(12 * 60 * 60 * 1000L) }
        startDart()
        return START_NOT_STICKY
    }

    private fun startDart() {
        channel?.let {
            listen(it)
            it.invokeMethod("start", null)
            return
        }
        val loader = FlutterInjector.instance().flutterLoader()
        loader.startInitialization(applicationContext)
        loader.ensureInitializationComplete(applicationContext, null)
        val engine = FlutterEngine(applicationContext)
        val created = MethodChannel(engine.dartExecutor.binaryMessenger, "zenith/flight_detection_engine")
        channel = created
        listen(created)
        // Starts a session as it starts.
        engine.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "flightDetectionMain"),
        )
    }

    @SuppressLint("MissingPermission")
    private fun listen(channel: MethodChannel) = channel.setMethodCallHandler { call, result ->
        when (call.method) {
            "recording", "watching" -> try {
                NotificationManagerCompat.from(this)
                    .notify(NOTIFICATION_ID, notification(recording = call.method == "recording"))
            } catch (e: SecurityException) {
                Log.w(TAG, "Notifications not allowed", e)
            }
            "recorded" -> FlightDetection.recorded(this)
            "done" -> stopSelf()
        }
        result.success(null)
    }

    private fun notification(recording: Boolean): Notification {
        FlightDetection.createChannels(this)
        val stop = PendingIntent.getService(this, 0, stopIntent(this), PendingIntent.FLAG_IMMUTABLE)
        return NotificationCompat.Builder(this, FlightDetection.CHANNEL_RUNNING)
            .setSmallIcon(R.drawable.ic_notification_location)
            .setContentTitle(if (recording) "Recording flight" else "Watching for take-off")
            .setContentText(
                if (recording) {
                    "Take-off detected: Zenith is recording your track"
                } else {
                    "At ${airport ?: "the airfield"}: Zenith records your flight if you take off"
                },
            )
            .setContentIntent(FlightDetection.openApp(this))
            .addAction(0, if (recording) "Stop recording" else "Stop watching", stop)
            .setOngoing(true)
            .setSilent(true)
            .build()
    }

    override fun onDestroy() {
        running = false
        wakeLock?.takeIf { it.isHeld }?.release()
        super.onDestroy()
    }
}
