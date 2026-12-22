package nz.mileagelog.app

import android.Manifest
import android.annotation.SuppressLint
import android.app.Notification
import android.app.PendingIntent
import android.app.NotificationManager
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build

/**
 * Starts a trip when the phone connects to the car's Bluetooth (if automatic
 * start is on) and stops any trip a set time after it disconnects, two
 * minutes by default (so a quick stop at the shops with the
 * engine off does not split the trip if you're back within the grace period).
 *
 * ACL connect/disconnect broadcasts are exempt from Android's implicit
 * broadcast limits, so this receiver is declared in the manifest and works
 * with the app closed.
 */
class CarBluetoothReceiver : BroadcastReceiver() {
    @SuppressLint("MissingPermission") // checked just below
    override fun onReceive(ctx: Context, intent: Intent) {
        val prefs = TripRecorderService.prefs(ctx)
        val autoStart = prefs.getBoolean("autoStart", false)
        val cars = TripRecorderService.carAddresses(ctx)
        if (cars.isEmpty()) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            ctx.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED
        ) return
        @Suppress("DEPRECATION")
        val device: BluetoothDevice? = intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
        val address = try { device?.address } catch (_: SecurityException) { null } ?: return
        if (!cars.contains(address.uppercase())) return
        val connecting = intent.action == BluetoothDevice.ACTION_ACL_CONNECTED
        CarConnections.set(ctx, address, connecting)
        // A trip left over from before the phone restarted (or the app was
        // stopped) must not swallow this drive.
        if (connecting) TripAutoStop.finishAbandoned(ctx)
        // While one car's trip is recording, another car's Bluetooth (say,
        // the second car parked in the garage) doesn't touch it.
        val current = TripRecorderService.currentCar(ctx)
        val sameCar = current == null || current.equals(address, ignoreCase = true)

        when (intent.action) {
            BluetoothDevice.ACTION_ACL_CONNECTED -> {
                if (TripRecorderService.currentTripId(ctx) != null) {
                    if (sameCar) {
                        TripAutoStop.carConnected(ctx)
                        try {
                            if (TripRecorderService.isLive()) {
                                TripRecorderService.send(ctx, TripRecorderService.ACTION_CAR_CONNECTED)
                            } else if (canStart(ctx)) {
                                // The recorder was stopped a moment ago: carry on the same trip.
                                TripRecorderService.start(
                                    ctx, prefs.getString("currentStartedBy", null) ?: "bluetooth",
                                    TripRecorderService.currentTripId(ctx), TripRecorderService.currentCar(ctx)
                                )
                            }
                        } catch (_: Exception) {}
                    }
                    return
                }
                if (!autoStart) return
                try {
                    if (!canStart(ctx)) throw SecurityException("Location isn't allowed all the time")
                    TripRecorderService.start(ctx, "bluetooth", carAddress = address)
                } catch (e: Exception) {
                    // Android can refuse to start location tracking from the
                    // background (battery optimisation on, or location not
                    // "Allow all the time"). Fall back to a one-tap prompt.
                    prefs.edit().putString("promptCar", address).putLong("promptAt", System.currentTimeMillis()).apply()
                    promptToStart(ctx)
                }
            }
            BluetoothDevice.ACTION_ACL_DISCONNECTED -> {
                // Stops any trip in this car, also one started by hand. The
                // stop is saved and an alarm set, so it happens even if the
                // recorder is asleep or gets restarted in between.
                if (TripRecorderService.currentTripId(ctx) != null && sameCar) {
                    TripAutoStop.carDisconnected(ctx)
                    try {
                        TripRecorderService.send(ctx, TripRecorderService.ACTION_CAR_DISCONNECTED)
                    } catch (_: Exception) {}
                }
            }
        }
    }

    /**
     * Android shuts the app down if a background start turns out to lack
     * location permission, so check first and show the prompt instead.
     */
    private fun canStart(ctx: Context): Boolean {
        fun has(p: String) = ctx.checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED
        return has(Manifest.permission.ACCESS_FINE_LOCATION) &&
            (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || has(Manifest.permission.ACCESS_BACKGROUND_LOCATION))
    }

    private fun promptToStart(ctx: Context) {
        TripRecorderService.ensureChannel(ctx)
        val open = PendingIntent.getActivity(
            ctx, 2,
            Intent(ctx, MainActivity::class.java).putExtra("startTrip", true)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val n = Notification.Builder(ctx, TripRecorderService.CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_trip)
            .setContentTitle("Connected to your car")
            .setContentText("Tap to start recording this trip")
            .setAutoCancel(true)
            .setContentIntent(open)
            .build()
        ctx.getSystemService(NotificationManager::class.java).notify(42, n)
    }
}

/** Which linked cars' Bluetooth is connected now, whether or not a trip is on. */
object CarConnections {
    private const val KEY = "connectedCars"

    private fun all(ctx: Context): Set<String> = TripRecorderService.prefs(ctx).getStringSet(KEY, emptySet()) ?: emptySet()

    fun set(ctx: Context, address: String, connected: Boolean) {
        val now = all(ctx).toMutableSet()
        if (connected) now.add(address.uppercase()) else now.remove(address.uppercase())
        TripRecorderService.prefs(ctx).edit().putStringSet(KEY, now).commit()
    }

    /** After a restart nothing is connected until it says so. */
    fun clear(ctx: Context) {
        TripRecorderService.prefs(ctx).edit().remove(KEY).commit()
    }

    /** Is [address] connected, or any linked car when it's null? */
    @SuppressLint("MissingPermission") // refused: treated as not connected
    fun isConnected(ctx: Context, address: String?): Boolean {
        val cars = all(ctx)
        if (if (address == null) cars.isEmpty() else address.uppercase() !in cars) return false
        // A missed disconnect would keep a parked trip going, so check that
        // something is really playing calls or music through Bluetooth.
        return try {
            val adapter = ctx.getSystemService(BluetoothManager::class.java)?.adapter
            adapter != null && listOf(BluetoothProfile.HEADSET, BluetoothProfile.A2DP)
                .any { adapter.getProfileConnectionState(it) == BluetoothProfile.STATE_CONNECTED }
        } catch (_: Exception) {
            false
        }
    }
}
