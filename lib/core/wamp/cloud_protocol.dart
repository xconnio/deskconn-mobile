import 'package:shared_preferences/shared_preferences.dart';

/// How the app reaches the DeskConn cloud. It does not affect direct (WebRTC) paths to machines.
enum CloudProtocol {
  automatic('Automatic', 'Uses QUIC, or TCP when QUIC is unavailable (recommended)'),
  quic('QUIC (UDP)', 'Usually fastest, but some networks block it'),
  tcp('TCP (Yamux)', 'Works on more networks');

  const CloudProtocol(this.label, this.description);

  final String label;
  final String description;

  static const _key = 'cloud_protocol';

  static Future<CloudProtocol> loadSaved() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_key);
    return values.firstWhere((protocol) => protocol.name == saved, orElse: () => automatic);
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, name);
  }

  /// [routerUrl], an `xconn://` URL or a bare `host:port`, limited to this protocol.
  String apply(String routerUrl) {
    final uri = Uri.parse(routerUrl.contains('://') ? routerUrl : 'xconn://$routerUrl');
    // Unlike xconn:// and quic://, a yamuxs:// URL has no default port.
    final port = uri.hasPort ? uri.port : 443;
    return switch (this) {
      automatic => routerUrl,
      quic => uri.replace(scheme: 'quic', port: port).toString(),
      tcp => uri.replace(scheme: 'yamuxs', port: port).toString(),
    };
  }
}
