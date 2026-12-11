import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:in_app_update/in_app_update.dart';

/// Offers Play Store updates through Google Play's in-app update flow: Play
/// downloads and installs them, so the app never handles an APK itself.
///
/// Only works when the app was installed from Play; anywhere else (debug
/// builds, sideloaded APKs, iOS) the check finds nothing and stays silent.
class UpdateService {
  /// Releases given this priority or higher in Play Console block the app
  /// until updated; lower ones download in the background.
  static const int immediatePriority = 4;

  /// Checks Play for a newer version and starts the update. [messenger] shows
  /// the "restart to update" prompt once a background download finishes.
  Future<void> checkForUpdate(ScaffoldMessengerState? Function() messenger) async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      final info = await InAppUpdate.checkForUpdate();

      // Downloaded on an earlier run but never installed.
      if (info.installStatus == InstallStatus.downloaded) {
        _promptRestart(messenger());
        return;
      }
      if (info.updateAvailability != UpdateAvailability.updateAvailable) return;

      if (info.updatePriority >= immediatePriority && info.immediateUpdateAllowed) {
        await InAppUpdate.performImmediateUpdate();
        return;
      }
      if (!info.flexibleUpdateAllowed) return;
      // Play asks the user first; the future completes once the download is done.
      final result = await InAppUpdate.startFlexibleUpdate();
      if (result == AppUpdateResult.success) _promptRestart(messenger());
    } catch (e) {
      debugPrint('Play update check failed: $e');
    }
  }

  void _promptRestart(ScaffoldMessengerState? messenger) {
    messenger?.showSnackBar(
      SnackBar(
        content: const Text('A new version of Deskconn is ready.'),
        duration: const Duration(days: 1),
        action: SnackBarAction(
          label: 'Restart',
          onPressed: () => InAppUpdate.completeFlexibleUpdate().catchError((Object e) {
            debugPrint('Play update install failed: $e');
          }),
        ),
      ),
    );
  }
}
