package io.xconn.deskconn

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel

/** The notification's Disconnect action: ends the desktop sessions, leaving the app running. */
class TerminalNotificationActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val engine = FlutterEngineCache.getInstance().get(MainActivity.ENGINE_ID)
        if (engine == null) {
            // No Dart side to close the sessions: nothing else needs the process.
            AppShutdown.shutdown(context)
            return
        }
        AppNotification.hide(context)
        MethodChannel(engine.dartExecutor.binaryMessenger, "deskconn/notification").invokeMethod("disconnect", null)
    }
}
