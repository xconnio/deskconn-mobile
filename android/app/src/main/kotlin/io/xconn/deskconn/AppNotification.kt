package io.xconn.deskconn

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat

object AppNotification {
    const val ID = 1107
    const val CHANNEL_ID = "deskconn_session_v2"

    const val ACTION_OPEN_TARGET = "deskconn.OPEN_TARGET"

    /** What the notification shows, and where a tap on it goes. */
    data class Content(
        val title: String,
        val text: String,
        val lines: List<String> = emptyList(),
        val progress: Int? = null,
        val targetRealm: String? = null,
        val targetApp: String? = null,
    )

    // Set while a desktop session is open, so a swiped-away notification comes
    // back only while there is a session for it to describe.
    @Volatile private var activeContent: Content? = null

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        try {
            nm.deleteNotificationChannel("deskconn_session")
        } catch (e: Exception) {
        }
        if (nm.getNotificationChannel(CHANNEL_ID) == null) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Deskconn", NotificationManager.IMPORTANCE_LOW).apply {
                    setShowBadge(false)
                    setSound(null, null)
                    enableVibration(false)
                    enableLights(false)
                }
            )
        }
    }

    fun show(context: Context, content: Content) {
        activeContent = content
        ensureChannel(context)
        val closePi = PendingIntent.getBroadcast(
            context, 0,
            Intent(context, TerminalNotificationActionReceiver::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val deletePi = PendingIntent.getBroadcast(
            context, 1,
            Intent(context, NotificationDismissedReceiver::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        // A tap opens what the notification describes (see MainActivity's ACTION_OPEN_TARGET).
        val openIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            if (content.targetRealm != null) {
                action = ACTION_OPEN_TARGET
                putExtra("realm", content.targetRealm)
                content.targetApp?.let { putExtra("app", it) }
            }
        }
        val openPi = PendingIntent.getActivity(
            context, 0, openIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val builder = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_bg_service_small)
            .setContentTitle(content.title)
            .setContentText(content.text)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setAutoCancel(false)
            .setSilent(true)
            .setContentIntent(openPi)
            .setDeleteIntent(deletePi)
            .addAction(0, "Disconnect", closePi)
        if (content.lines.isNotEmpty()) {
            val style = NotificationCompat.InboxStyle()
            content.lines.forEach { style.addLine(it) }
            builder.setStyle(style)
        }
        content.progress?.let { builder.setProgress(100, it.coerceIn(0, 100), false) }
        (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).notify(ID, builder.build())
    }

    /** Shows the notification again if a session is still open. */
    fun reshow(context: Context) {
        activeContent?.let { show(context, it) }
    }

    fun hide(context: Context) {
        activeContent = null
        (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(ID)
    }
}
