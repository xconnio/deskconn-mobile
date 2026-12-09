const bool defaultWebRtcEnabled = true;

class DeskconnConfig {
  // The cloud router; another one (staging) with --dart-define=DESKCONN_ROUTER=host:port.
  static const String quicAddr = String.fromEnvironment("DESKCONN_ROUTER", defaultValue: "api.deskconn.com:8081");
  static const String wampWsUrl = "wss://api.deskconn.com/ws";
  static const String realm = "com.deskconn";
  static const String standaloneRealm = "com.deskconn.standalone";

  static const String mobileAppAuthRole = "xconnio:deskconn:app:mobile";
  static const String mobileAppAuthID = "deskconn-mobile-app";
  static const String servicePrivateKey = "e61df0b4337879d70119b7294ba48d12dcf9b2d9dce85da4f40641b1cc4e3b65";

  static const Duration callTimeout = Duration(seconds: 10);
}

class DeskconnProcedures {
  // Accounts and machines are the cloud router's (xconn-iam).
  static const String accountCreate = 'io.xconn.iam.account.create';
  static const String accountDelete = 'io.xconn.iam.account.delete';
  static const String accountGet = 'io.xconn.iam.account.get';
  static const String accountLogin = 'io.xconn.iam.account.login';
  static const String accountLoginVerify = 'io.xconn.iam.account.login.verify';
  static const String accountPasswordForget = 'io.xconn.iam.account.password.forget';
  static const String accountPasswordReset = 'io.xconn.iam.account.password.reset';
  static const String accountUpdate = 'io.xconn.iam.account.update';
  static const String accountVerify = 'io.xconn.iam.account.verify';
  static const String accountOtpResend = 'io.xconn.iam.account.otp.resend';
  static const String principalDelete = 'io.xconn.iam.principal.delete';
  static const String principalList = 'io.xconn.iam.principal.list';
  static const String principalRotate = 'io.xconn.iam.principal.rotate';

  static const String resourceList = 'io.xconn.iam.resource.list';
  static const String resourceDelete = 'io.xconn.iam.resource.delete';

  static const String deskconndAppIcon = 'com.deskconn.app.icon';
  static const String deskconndAppList = 'com.deskconn.app.list';
  static const String deskconndAudioIsMuted = 'com.deskconn.remotecontrol.audio.ismuted';
  static const String deskconndAudioToggleMute = 'com.deskconn.remotecontrol.audio.togglemute';
  static const String deskconndCapabilitiesList = 'com.deskconn.capabilities.list';
  static const String deskconndCapabilitiesWatch = 'com.deskconn.capabilities.watch';
  static const String deskconndMachineInfo = 'com.deskconn.machine.info';
  static const String deskconndManifestGet = 'com.deskconn.manifest.get';
  static const String deskconndManifestFile = 'com.deskconn.manifest.file';
  static const String deskconndFileBrowse = 'com.deskconn.file.browse';
  static const String deskconndFileCopy = 'com.deskconn.file.copy';
  static const String deskconndFileDelete = 'com.deskconn.file.delete';
  static const String deskconndFileRename = 'com.deskconn.file.rename';
  static const String deskconndFileCat = 'com.deskconn.file.cat';
  static const String deskconndFileEdit = 'com.deskconn.file.edit';
  static const String deskconndGitStatus = 'com.deskconn.git.status';
  static const String deskconndGitOriginal = 'com.deskconn.git.original';
  static const String deskconndIndexQuery = 'com.deskconn.media.index.query';
  static const String deskconndKeyExchange = 'com.deskconn.key.exchange';
  static const String deskconndMediaKeyExchange = 'com.deskconn.media.key.exchange';
  static const String deskconndPing = 'com.deskconn.ping';
  static const String deskconndRemoteControlKeyExchange = 'com.deskconn.remotecontrol.key.exchange';
  static const String deskconndMprisNext = 'com.deskconn.remotecontrol.mpris.next';
  static const String deskconndMprisPlayers = 'com.deskconn.remotecontrol.mpris.players';
  static const String deskconndMprisPlayPause = 'com.deskconn.remotecontrol.mpris.playpause';
  static const String deskconndMprisPrevious = 'com.deskconn.remotecontrol.mpris.previous';
  static const String deskconndProcessList = 'com.deskconn.process.list';
  static const String deskconndProcessSignal = 'com.deskconn.process.signal';
  static const String deskconndScreenBrightnessGet = 'com.deskconn.remotecontrol.screen.brightness.get';
  static const String deskconndScreenBrightnessSet = 'com.deskconn.remotecontrol.screen.brightness.set';
  static const String deskconndScreenLock = 'com.deskconn.remotecontrol.screen.lock';
  static const String deskconndScreenshot = 'com.deskconn.remotecontrol.screenshot';
  static const String deskconndShell = 'com.deskconn.shell';
  static const String deskconndWallpaperChecksum = 'com.deskconn.wallpaper.checksum';
  static const String deskconndWallpaperGet = 'com.deskconn.wallpaper.get';

  static const String webrtcOffer = 'com.deskconn.webrtc.offer';
  static const String webrtcAnswererOnCandidate = 'com.deskconn.webrtc.answerer.on_candidate';
  static const String webrtcOffererOnCandidate = 'com.deskconn.webrtc.offerer.on_candidate';
}
