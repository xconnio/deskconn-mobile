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
    /** A notice that a transfer ended, which stays until dismissed or tapped. */
    /** Opens a downloaded file in the app the phone has for it. */
    fun openFileIntent(uri: android.net.Uri, mime: String): Intent =
        Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION
        }

    fun showFinished(
        context: Context,
        id: Int,
        content: Content,
        opensDownloads: Boolean = false,
        openFileUri: String? = null,
        openFileMime: String = "*/*",
    ) {
        ensureChannel(context)
        // A saved download opens the phone's Downloads, where it is.
        val openIntent = if (opensDownloads) {
            Intent(android.app.DownloadManager.ACTION_VIEW_DOWNLOADS).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
        } else Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            if (content.targetRealm != null) {
                action = ACTION_OPEN_TARGET
                putExtra("realm", content.targetRealm)
                content.targetApp?.let { putExtra("app", it) }
            }
        }
        val openPi = PendingIntent.getActivity(
            context, FINISHED_ID_BASE + id, openIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val builder = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_bg_service_small)
            .setContentTitle(content.title)
            .setContentText(content.text)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setAutoCancel(true)
            .setSilent(true)
            .setContentIntent(openPi)
        // A saved download's own button opens the file itself.
        if (openFileUri != null) {
            val filePi = PendingIntent.getActivity(
                context, FINISHED_ID_BASE + 1000 + id,
                openFileIntent(android.net.Uri.parse(openFileUri), openFileMime),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )
            builder.addAction(0, "Open file", filePi)
        }
        (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
            .notify(FINISHED_ID_BASE + (id % 1000), builder.build())
    }

    private const val FINISHED_ID_BASE = 2000

    fun reshow(context: Context) {
        activeContent?.let { show(context, it) }
    }

    fun hide(context: Context) {
        activeContent = null
        (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(ID)
    }
}
