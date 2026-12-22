package nz.mileagelog.app

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.os.SystemClock
import android.text.format.DateFormat
import android.view.View
import android.widget.RemoteViews
import org.json.JSONObject

/**
 * Home screen widgets. The app writes a small text snapshot (last fill,
 * this year, next due, last trip) whenever its data changes; the widgets
 * just show it. The trip widget also reads the recorder's live state.
 */
object HomeWidgets {
    private const val PREFS_SNAPSHOT = "widgetSnapshot"

    fun save(ctx: Context, json: String) {
        TripRecorderService.prefs(ctx).edit().putString(PREFS_SNAPSHOT, json).apply()
        updateAll(ctx)
    }

    fun snapshot(ctx: Context): JSONObject =
        try { JSONObject(TripRecorderService.prefs(ctx).getString(PREFS_SNAPSHOT, "{}") ?: "{}") } catch (_: Exception) { JSONObject() }

    fun updateAll(ctx: Context) {
        val mgr = AppWidgetManager.getInstance(ctx)
        for (cls in listOf(FillUpWidget::class.java, TripWidget::class.java, SummaryWidget::class.java, QuickWidget::class.java, DashboardWidget::class.java)) {
            val ids = mgr.getAppWidgetIds(ComponentName(ctx, cls))
            if (ids.isEmpty()) continue
            for (id in ids) mgr.updateAppWidget(id, render(ctx, cls))
        }
    }

    /** Widgets that show the trip state. */
    fun updateTrip(ctx: Context) {
        val mgr = AppWidgetManager.getInstance(ctx)
        for (cls in listOf(TripWidget::class.java, QuickWidget::class.java, DashboardWidget::class.java)) {
            for (id in mgr.getAppWidgetIds(ComponentName(ctx, cls))) mgr.updateAppWidget(id, render(ctx, cls))
        }
    }

    private fun tripToggle(ctx: Context): PendingIntent = PendingIntent.getForegroundService(
        ctx, 11,
        Intent(ctx, TripRecorderService::class.java).setAction(TripRecorderService.ACTION_TOGGLE),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
    )

    /** Fill-up and trip buttons shared by the 2x2 and 4x2 widgets. */
    private fun RemoteViews.quickButtons(ctx: Context) {
        val prefs = TripRecorderService.prefs(ctx)
        if (TripRecorderService.currentTripId(ctx) != null) {
            setTextViewText(R.id.btn_trip_text, String.format("Stop · %.1f km", prefs.getFloat("liveKm", 0f)))
            setImageViewResource(R.id.btn_trip_icon, R.drawable.ic_widget_stop)
        } else {
            setTextViewText(R.id.btn_trip_text, "Start trip")
            setImageViewResource(R.id.btn_trip_icon, R.drawable.ic_widget_play)
        }
        setOnClickPendingIntent(R.id.btn_fill, openApp(ctx, "fillup", 13))
        setOnClickPendingIntent(R.id.btn_trip, tripToggle(ctx))
    }

    private fun openApp(ctx: Context, what: String, code: Int): PendingIntent =
        PendingIntent.getActivity(
            ctx, code,
            Intent(ctx, MainActivity::class.java).putExtra("open", what)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

    /** The 4x2 normally: fuel gauge and range, economy, this year, next due. */
    private fun dashboard(ctx: Context, s: JSONObject) = RemoteViews(ctx.packageName, R.layout.widget_dashboard).apply {
        val frac = s.optString("rangeFrac").toFloatOrNull()
        val fill = ctx.getColor(if (frac != null && frac < 0.15f) R.color.widget_amber else R.color.widget_accent)
        setImageViewBitmap(R.id.widget_gauge, gauge(ctx, frac, fill, ctx.getColor(R.color.widget_track), ctx.getColor(R.color.widget_text), ctx.getColor(R.color.widget_subtext), "E", "F", null))
        val lastFill = s.optString("lastFill")
        if (s.has("rangeKm")) {
            setTextViewText(R.id.widget_range, s.optString("rangeKm"))
            setTextViewText(R.id.widget_range_note, if (lastFill.isEmpty()) "left" else "left · $lastFill")
        } else {
            setTextViewText(R.id.widget_range, if (lastFill.isEmpty()) "No fill-ups" else "Range ?")
            setTextViewText(R.id.widget_range_note, if (lastFill.isEmpty()) "Tap Fill-up to start" else "Add tank size · $lastFill")
        }
        setTextViewText(R.id.widget_economy, s.optString("per100").ifEmpty { s.optString("economy").removeSuffix(" average").ifEmpty { "Not yet" } })
        setTextViewText(R.id.widget_title, s.optString("yearTitle", "This year").uppercase())
        setTextViewText(R.id.widget_detail, s.optString("year", "No fill-ups yet"))
        setTextViewText(R.id.widget_next, s.optString("next", "Nothing due soon"))
        setOnClickPendingIntent(R.id.widget_summary, openApp(ctx, "home", 14))
        quickButtons(ctx)
    }

    /** The 4x2 while a trip records: speed, trip clock, distance, average, top speed, Stop. */
    private fun dashboardLive(ctx: Context) = RemoteViews(ctx.packageName, R.layout.widget_dashboard_live).apply {
        val p = TripRecorderService.prefs(ctx)
        val now = System.currentTimeMillis()
        val elapsed = (now - p.getLong("liveStartMs", now)).coerceAtLeast(0L)
        val km = p.getFloat("liveKm", 0f)
        val kmh = p.getFloat("liveKmh", 0f)
        val max = p.getFloat("liveMaxKmh", 0f)
        setChronometer(R.id.live_clock, SystemClock.elapsedRealtime() - elapsed, null, true)
        setImageViewBitmap(R.id.widget_gauge, gauge(ctx, (kmh / 140f).coerceIn(0f, 1f), ctx.getColor(R.color.widget_amber), ctx.getColor(R.color.widget_live_tile), 0, ctx.getColor(R.color.widget_live_subtext), "0", "140", String.format("%.0f", kmh)))
        setTextViewText(R.id.live_km, String.format("%.1f km", km))
        setTextViewText(R.id.live_avg, if (elapsed >= 60_000L && km > 0f) String.format("%.0f km/h", km / (elapsed / 3_600_000.0)) else "–")
        setTextViewText(R.id.live_max, if (max > 0f) String.format("%.0f km/h", max) else "–")
        // The trip's own car, which isn't always the one selected in the app.
        val tripVehicle = p.getString("currentVehicleId", null)
        val vehicle = if (tripVehicle == null || tripVehicle == p.getString("activeVehicleId", null)) p.getString("activeVehicleName", null) else null
        val disconnectAt = p.getLong("disconnectAt", 0L)
        if (disconnectAt > 0L) {
            val endsAt = DateFormat.getTimeFormat(ctx).format(java.util.Date(disconnectAt + TripAutoStop.graceMs(ctx)))
            setTextViewText(R.id.live_status, "Car disconnected · trip ends $endsAt")
            setViewVisibility(R.id.btn_keep, View.VISIBLE)
            setTextViewText(R.id.btn_trip_text, "Stop now")
            setOnClickPendingIntent(R.id.btn_keep, PendingIntent.getBroadcast(
                ctx, 15, Intent(ctx, TripStopReceiver::class.java).setAction(TripStopReceiver.ACTION_KEEP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            ))
        } else {
            setTextViewText(R.id.live_status, if (vehicle.isNullOrEmpty()) "Recording a trip" else "Recording · $vehicle")
            setViewVisibility(R.id.btn_keep, View.GONE)
            setTextViewText(R.id.btn_trip_text, "Stop")
        }
        setOnClickPendingIntent(R.id.widget_summary, openApp(ctx, "home", 14))
        setOnClickPendingIntent(R.id.btn_trip, tripToggle(ctx))
    }

    /**
     * A half-circle gauge as a bitmap (RemoteViews can't draw). [frac] fills
     * the arc from the left; with [centre] text it shows that instead of a needle.
     */
    private fun gauge(ctx: Context, frac: Float?, fill: Int, track: Int, needle: Int, label: Int, left: String, right: String, centre: String?): Bitmap {
        val d = ctx.resources.displayMetrics.density.coerceAtMost(3f)
        val w = 150 * d
        val h = 92 * d
        val bmp = Bitmap.createBitmap(w.toInt(), h.toInt(), Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)
        val sw = 12 * d
        val cx = w / 2
        val cy = h - 16 * d
        val r = minOf(w / 2 - sw / 2 - 2 * d, cy - sw / 2 - 2 * d)
        val oval = RectF(cx - r, cy - r, cx + r, cy + r)
        val arc = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = sw; strokeCap = Paint.Cap.ROUND }
        c.drawArc(oval, 180f, 180f, false, arc.apply { color = track })
        if (frac != null && frac > 0f) c.drawArc(oval, 180f, 180f * frac.coerceIn(0f, 1f), false, arc.apply { color = fill })
        val text = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = label; textSize = 11 * d; textAlign = Paint.Align.CENTER; typeface = Typeface.DEFAULT_BOLD }
        c.drawText(left, cx - r, cy + 14 * d, text)
        c.drawText(right, cx + r, cy + 14 * d, text)
        if (centre != null) {
            val big = Paint(text).apply { color = 0xFFFFFFFF.toInt(); textSize = 30 * d }
            c.drawText(centre, cx, cy - 6 * d, big)
            c.drawText("km/h", cx, cy + 12 * d, text)
        } else if (frac != null) {
            val a = Math.toRadians(180.0 + 180.0 * frac.coerceIn(0f, 1f))
            val len = r - sw
            val line = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = needle; strokeWidth = 4 * d; strokeCap = Paint.Cap.ROUND }
            c.drawLine(cx, cy, cx + (len * Math.cos(a)).toFloat(), cy + (len * Math.sin(a)).toFloat(), line)
            c.drawCircle(cx, cy, 6 * d, line)
        }
        return bmp
    }

    fun render(ctx: Context, cls: Class<*>): RemoteViews {
        val s = snapshot(ctx)
        return when (cls) {
            FillUpWidget::class.java -> RemoteViews(ctx.packageName, R.layout.widget_fillup).apply {
                setTextViewText(R.id.widget_title, "Log a fill-up")
                setTextViewText(R.id.widget_detail, s.optString("fill", "Tap to add your first fill-up"))
                setOnClickPendingIntent(R.id.widget_root, openApp(ctx, "fillup", 10))
            }
            TripWidget::class.java -> RemoteViews(ctx.packageName, R.layout.widget_trip).apply {
                val prefs = TripRecorderService.prefs(ctx)
                val recording = TripRecorderService.currentTripId(ctx) != null
                if (recording) {
                    val km = prefs.getFloat("liveKm", 0f)
                    val mins = ((System.currentTimeMillis() - prefs.getLong("liveStartMs", System.currentTimeMillis())) / 60_000).coerceAtLeast(0)
                    setTextViewText(R.id.widget_title, "Recording · tap to stop")
                    setTextViewText(R.id.widget_detail, String.format("%.1f km · %d min", km, mins))
                    setImageViewResource(R.id.widget_icon, R.drawable.ic_widget_stop)
                } else {
                    val vehicle = prefs.getString("activeVehicleName", null)
                    setTextViewText(R.id.widget_title, if (vehicle.isNullOrEmpty()) "Start a trip" else "Start a trip · $vehicle")
                    setTextViewText(R.id.widget_detail, s.optString("trip", "Tap to record"))
                    setImageViewResource(R.id.widget_icon, R.drawable.ic_widget_play)
                }
                setOnClickPendingIntent(R.id.widget_root, tripToggle(ctx))
            }
            QuickWidget::class.java -> RemoteViews(ctx.packageName, R.layout.widget_quick).apply {
                quickButtons(ctx)
            }
            DashboardWidget::class.java ->
                if (TripRecorderService.currentTripId(ctx) != null) dashboardLive(ctx) else dashboard(ctx, s)
            else -> RemoteViews(ctx.packageName, R.layout.widget_summary).apply {
                setTextViewText(R.id.widget_title, s.optString("yearTitle", "This year"))
                setTextViewText(R.id.widget_detail, s.optString("year", "No fill-ups yet"))
                setTextViewText(R.id.widget_economy, s.optString("economy", ""))
                setTextViewText(R.id.widget_next, s.optString("next", "Nothing due soon"))
                setOnClickPendingIntent(R.id.widget_root, openApp(ctx, "home", 12))
            }
        }
    }
}

abstract class BaseWidget : AppWidgetProvider() {
    override fun onUpdate(ctx: Context, mgr: AppWidgetManager, ids: IntArray) {
        for (id in ids) mgr.updateAppWidget(id, HomeWidgets.render(ctx, this::class.java))
    }
}

class FillUpWidget : BaseWidget()
class TripWidget : BaseWidget()
class SummaryWidget : BaseWidget()
class QuickWidget : BaseWidget()
class DashboardWidget : BaseWidget()
