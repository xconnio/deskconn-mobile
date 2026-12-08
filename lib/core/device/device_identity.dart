import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:deskconn_mobile_app/core/auth/standalone_login.dart';
import 'package:deskconn_mobile_app/core/device/cryptosign_keys.dart';

class DeviceIdentity {
  static const _deviceIdKey = 'device_id';
  static const _privateKey = 'private_key';
  static const _publicKey = 'public_key';
  static const _principalExpiresAt = 'principal_expires_at';
  // Renewing no longer moves the expiry later: the key reached its longest lifetime.
  static const _principalCapped = 'principal_capped';
  // A renewal's new key, until it's confirmed: renewing ends the old key's sessions,
  // possibly before the reply arrives.
  static const _pendingPrivateKey = 'pending_private_key';
  static const _pendingPublicKey = 'pending_public_key';
  static const _lastEmail = 'last_email';
  static const _deviceNameKey = 'device_name';
  static const _deviceModelKey = 'device_model';

  static final _secure = const FlutterSecureStorage();

  static Future<void> save({
    required String deviceId,
    required String privateKey,
    required String publicKey,
    String? email,
    String? deviceName,
    String? deviceModel,
    String? expiresAt,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_deviceIdKey, deviceId);
    await prefs.setString(_publicKey, publicKey);

    if (email != null) await prefs.setString(_lastEmail, email);
    if (deviceName != null) await prefs.setString(_deviceNameKey, deviceName);
    if (deviceModel != null) await prefs.setString(_deviceModelKey, deviceModel);
    if (expiresAt != null) await prefs.setString(_principalExpiresAt, expiresAt);
    // The new key's: an earlier key's renewal state doesn't carry over.
    await prefs.remove(_principalCapped);
    await clearPending();

    await _secure.write(key: _privateKey, value: privateKey);
  }

  static Future<void> clearPending() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_pendingPublicKey);
    await _secure.delete(key: _pendingPrivateKey);
  }

  /// Records the key's expiry, in milliseconds since the epoch.
  static Future<void> setExpiry(int expiresAt) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_principalExpiresAt, expiresAt.toString());
  }

  static Future<void> savePending({required String privateKey, required String publicKey}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_pendingPublicKey, publicKey);
    await _secure.write(key: _pendingPrivateKey, value: privateKey);
  }

  static Future<({String privateKey, String publicKey})?> pending() async {
    final prefs = await SharedPreferences.getInstance();
    final publicKey = prefs.getString(_pendingPublicKey);
    final privateKey = await _secure.read(key: _pendingPrivateKey);
    if (publicKey == null || privateKey == null) return null;
    return (privateKey: privateKey, publicKey: publicKey);
  }

  /// Makes the pending key the one in use, expiring at [expiresAt] (milliseconds since the
  /// epoch) if known.
  static Future<void> promotePending({int? expiresAt}) async {
    final next = await pending();
    if (next == null) return;
    final old = await principalExpiresAt();
    final prefs = await SharedPreferences.getInstance();
    await _secure.write(key: _privateKey, value: next.privateKey);
    await prefs.setString(_publicKey, next.publicKey);
    if (expiresAt != null) {
      await prefs.setString(_principalExpiresAt, expiresAt.toString());
      final capped = old != null && expiresAt <= old.millisecondsSinceEpoch;
      await prefs.setBool(_principalCapped, capped);
    } else {
      // Unknown: not the old key's. The next start asks for it.
      await prefs.remove(_principalExpiresAt);
      await prefs.remove(_principalCapped);
    }
    await clearPending();
  }

  static Future<bool> principalCapped() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_principalCapped) ?? false;
  }

  static Future<String?> deviceId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_deviceIdKey);
  }

  static Future<String?> lastEmail() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_lastEmail);
  }

  static Future<String?> privateKey() async {
    return await _secure.read(key: _privateKey);
  }

  static Future<String?> desktopAuthId() async => StandaloneLogin.active?.authId ?? await lastEmail();

  static Future<String?> desktopPrivateKey() async {
    final standalone = StandaloneLogin.active;
    if (standalone != null) return standalone.privateKey ?? '';
    return privateKey();
  }

  static Future<String?> publicKey() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_publicKey);
  }

  static Future<DateTime?> principalExpiresAt() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_principalExpiresAt);
    if (raw == null) return null;
    // Milliseconds since the epoch; an ISO date in keys saved before xconn-iam.
    final millis = int.tryParse(raw);
    return millis != null ? DateTime.fromMillisecondsSinceEpoch(millis) : DateTime.tryParse(raw);
  }

  static Future<bool> hasKeyPair() async {
    final privateKey = await DeviceIdentity.privateKey();
    final publicKey = await DeviceIdentity.publicKey();
    return privateKey != null && publicKey != null;
  }

  static Future<Map<String, String>> ensureKeyPair() async {
    final privateKey = await DeviceIdentity.privateKey();
    final publicKey = await DeviceIdentity.publicKey();

    if (privateKey != null && publicKey != null) {
      return {'privateKey': privateKey, 'publicKey': publicKey};
    }

    final privateKeyHex = await CryptoSignKeys.generatePrivateKey();
    final publicKeyHex = await CryptoSignKeys.derivePublicKey(privateKeyHex);
    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(_publicKey, publicKeyHex);
    await _secure.write(key: _privateKey, value: privateKeyHex);

    return {'privateKey': privateKeyHex, 'publicKey': publicKeyHex};
  }

  static Future<String?> deviceName() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_deviceNameKey);
  }

  static Future<String?> deviceModel() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_deviceModelKey);
  }

  static Future<Map<String, String?>> getAllDeviceInfo() async {
    final prefs = await SharedPreferences.getInstance();
    return {
      'deviceId': prefs.getString(_deviceIdKey),
      'email': prefs.getString(_lastEmail),
      'deviceName': prefs.getString(_deviceNameKey),
      'deviceModel': prefs.getString(_deviceModelKey),
      'publicKey': prefs.getString(_publicKey),
    };
  }

  static Future<bool> exists() async {
    final deviceId = await DeviceIdentity.deviceId();
    final privateKey = await DeviceIdentity.privateKey();
    return deviceId != null && privateKey != null;
  }

  static Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_deviceIdKey);
    await prefs.remove(_publicKey);
    await prefs.remove(_principalExpiresAt);
    await prefs.remove(_principalCapped);
    await prefs.remove(_pendingPublicKey);
    await _secure.delete(key: _pendingPrivateKey);
    await prefs.remove(_lastEmail);
    await prefs.remove(_deviceNameKey);
    await prefs.remove(_deviceModelKey);
    await _secure.delete(key: _privateKey);
  }
}
