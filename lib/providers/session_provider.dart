import 'dart:async';
import 'dart:io';

import 'package:deskconn_mobile_app/core/network/connection_log.dart';
import 'package:deskconn_mobile_app/core/auth/standalone_login.dart';
import 'package:deskconn_mobile_app/core/constants.dart';
import 'package:deskconn_mobile_app/core/device/cryptosign_keys.dart';
import 'package:deskconn_mobile_app/core/device/device_identity.dart';
import 'package:deskconn_mobile_app/core/errors/deskconn_error_messages.dart';
import 'package:deskconn_mobile_app/core/errors/deskconn_error_mapper.dart';
import 'package:deskconn_mobile_app/core/network/connectivity_service.dart';
import 'package:deskconn_mobile_app/core/operation_result.dart';
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:deskconn_mobile_app/core/wamp/cloud_connection_manager.dart';
import 'package:deskconn_mobile_app/core/wamp/cloud_protocol.dart';
import 'package:deskconn_mobile_app/core/wamp/wamp_client.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SessionProvider extends ChangeNotifier {
  final _client = WampClient();
  StreamSubscription<void>? _networkSubscription;

  SessionProvider() {
    _networkSubscription = ConnectivityService().onNetworkChanged.listen((_) => _handleNetworkChanged());
  }

  @override
  void dispose() {
    _networkSubscription?.cancel();
    super.dispose();
  }

  Future<void> _handleNetworkChanged() async {
    if (!loggedIn || standalone != null) return;
    try {
      final old = session;
      session = null;
      notifyListeners();
      try {
        await old?.close();
      } catch (_) {}

      if (ConnectivityService().hasConnection) {
        await _ensureSession();
        await loadDesktops();
      }
    } catch (e) {
      debugPrint('SessionProvider network changed reconnect error: $e');
    }
  }

  Session? _session;

  Session? get session => _session;

  /// Listeners show whether the cloud is connected, so they also hear when it disconnects.
  set session(Session? value) {
    _session = value;
    value?.onDisconnect(() {
      if (identical(_session, value)) notifyListeners();
    });
  }

  Session? _signInSession;
  Map<String, dynamic>? account;
  String? error;

  Future<Session>? _reconnecting;

  Future<Session> _ensureSession() {
    final current = session;
    if (current != null && current.isConnected()) return Future.value(current);
    final running = _reconnecting;
    if (running != null) return running;
    late final Future<Session> attempt;
    attempt = _reconnect().whenComplete(() {
      // A protocol change may have started a newer attempt meanwhile.
      if (identical(_reconnecting, attempt)) _reconnecting = null;
    });
    return _reconnecting = attempt;
  }

  /// Switches the cloud connection to [protocol] and reconnects, or restores the stored sign-in
  /// if an earlier attempt to restore it failed.
  Future<void> setCloudProtocol(CloudProtocol protocol) async {
    final saved = CloudConnectionManager().setProtocol(protocol);
    // An attempt over the previous protocol can only fail now; don't join it.
    _reconnecting = null;
    // Before waiting for the save: a machine whose session closes meanwhile would be missed.
    if (loggedIn) unawaited(DesktopConnectionManager().reconnectAll());
    await saved;
    if (!loggedIn) return initialize();
    await loadDesktops();
  }

  /// Tries the cloud again, and the machines that went offline with it.
  Future<void> retryCloud() {
    unawaited(DesktopConnectionManager().reconnectDropped());
    return loadDesktops();
  }

  Future<Session> _reconnect() async {
    final privateKey = await DeviceIdentity.privateKey();
    final email = await DeviceIdentity.lastEmail();
    if (privateKey == null || email == null) {
      throw Exception('No stored credentials to reconnect with');
    }

    final newSession = await traceConnection('Stored sign-in', () => _signInStored(email, privateKey));
    session = newSession;
    notifyListeners();
    return newSession;
  }

  bool _isLoading = false;
  bool loggedIn = false;

  bool get isLoading => _isLoading;

  void _setLoading(bool v) {
    _isLoading = v;
    notifyListeners();
  }

  void updateAccount(Map<String, dynamic> newAccountData) {
    account = newAccountData;
    notifyListeners();
  }

  List<Map<String, dynamic>> desktops = [];
  bool desktopsLoading = false;

  StandaloneLogin? get standalone => StandaloneLogin.active;

  Future<OperationResult> loginStandalone(StandaloneLogin login) async {
    error = null;
    _setLoading(true);

    try {
      final probe = await login.connect(DeskconnConfig.standaloneRealm);
      await probe.close();
      await login.save();
      _enterStandalone(login);
      return const OperationResult.success();
    } catch (e) {
      debugPrint('loginStandalone failed: $e');
      return OperationResult.failure(
        StandaloneLogin.isCertificateMismatch(e)
            ? DeskconnErrorMessages.standaloneCertificateMismatch
            : DeskconnErrorMapper.messageFor(
                e,
                context: DeskconnErrorContext.standaloneSignIn,
                fallback: DeskconnErrorMessages.standaloneSignInFailed,
              ),
      );
    } finally {
      _setLoading(false);
    }
  }

  void _enterStandalone(StandaloneLogin login) {
    StandaloneLogin.active = login;
    account = null;
    desktops = [
      {'id': 'standalone', 'name': login.host, 'realm': DeskconnConfig.standaloneRealm},
    ];
    loggedIn = true;
    notifyListeners();
  }

  Future<void> _closeSignInSession() async {
    final current = _signInSession;
    _signInSession = null;

    try {
      await current?.close();
    } catch (_) {}
  }

  Future<void> _resetSignedInState({bool clearIdentity = false}) async {
    try {
      await session?.close();
    } catch (_) {}

    if (clearIdentity) {
      try {
        await DeviceIdentity.clear();
      } catch (_) {}
    }

    session = null;
    account = null;
    desktops.clear();
    loggedIn = false;
    notifyListeners();
  }

  Future<Session> _openSignInSession({required String email, required String password}) async {
    await _closeSignInSession();
    final nextSession = await _client.connectCra(email: email, password: password, realm: DeskconnConfig.realm);
    _signInSession = nextSession;
    return nextSession;
  }

  Future<OperationResult> requestSignInOtp(String email, String password) async {
    error = null;
    _setLoading(true);

    try {
      final authSession = await _openSignInSession(email: email, password: password);
      await authSession.call(DeskconnProcedures.accountLogin, args: [email]).timeout(DeskconnConfig.callTimeout);

      return const OperationResult.success();
    } catch (e, st) {
      debugPrint('requestSignInOtp failed: $e');
      debugPrint('$st');
      await _closeSignInSession();
      return OperationResult.failure(
        DeskconnErrorMapper.messageFor(
          e,
          context: DeskconnErrorContext.signIn,
          fallback: DeskconnErrorMessages.signInFailed,
        ),
      );
    } finally {
      _setLoading(false);
    }
  }

  Future<OperationResult> resendSignInOtp(String email) async {
    error = null;
    _setLoading(true);

    try {
      final authSession = _signInSession;
      if (authSession == null || !authSession.isConnected()) {
        return const OperationResult.failure(DeskconnErrorMessages.signInSessionExpired);
      }

      await authSession.call(DeskconnProcedures.accountLogin, args: [email]).timeout(DeskconnConfig.callTimeout);

      return const OperationResult.success();
    } catch (e) {
      return OperationResult.failure(
        DeskconnErrorMapper.messageFor(
          e,
          context: DeskconnErrorContext.signInOtp,
          fallback: DeskconnErrorMessages.resendVerificationCodeFailed,
        ),
      );
    } finally {
      _setLoading(false);
    }
  }

  Future<OperationResult> verifySignInOtp({required String email, required String otp}) async {
    error = null;
    _setLoading(true);

    try {
      final keys = await DeviceIdentity.ensureKeyPair();
      final authSession = _signInSession;
      if (authSession == null || !authSession.isConnected()) {
        throw Exception('Sign-in session expired. Please sign in again.');
      }

      final publicKey = keys['publicKey']!;

      final principalRes = await authSession
          .call(DeskconnProcedures.accountLoginVerify, args: [email, otp, publicKey])
          .timeout(DeskconnConfig.callTimeout);

      if (principalRes.args.isEmpty) {
        throw Exception("Empty login verification response");
      }

      final principal = Map<String, dynamic>.from(principalRes.args[0] as Map);

      await _closeSignInSession();

      await _completePrincipalSignIn(email: email, keys: keys, principal: principal);
      return const OperationResult.success();
    } catch (e) {
      await _resetSignedInState();
      return OperationResult.failure(
        DeskconnErrorMapper.messageFor(
          e,
          context: DeskconnErrorContext.signInOtp,
          fallback: DeskconnErrorMessages.invalidSignInCode,
        ),
      );
    } finally {
      _setLoading(false);
    }
  }

  Future<OperationResult> completeRegistrationSignIn({
    required String email,
    required Map<String, String> keys,
    required Map<String, dynamic> principal,
  }) async {
    error = null;
    _setLoading(true);

    try {
      await _completePrincipalSignIn(email: email, keys: keys, principal: principal);
      return const OperationResult.success();
    } catch (e) {
      await _resetSignedInState(clearIdentity: true);
      return OperationResult.failure(
        DeskconnErrorMapper.messageFor(
          e,
          context: DeskconnErrorContext.accountVerification,
          fallback: DeskconnErrorMessages.verificationSignInFailed,
        ),
      );
    } finally {
      _setLoading(false);
    }
  }

  Future<void> _completePrincipalSignIn({
    required String email,
    required Map<String, String> keys,
    required Map<String, dynamic> principal,
  }) async {
    final principalId = principal['id']?.toString();
    if (principalId == null || principalId.isEmpty) {
      throw Exception("Principal ID not found in response");
    }

    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final randomSuffix = DateTime.now().microsecondsSinceEpoch;
    final deviceName = 'android-$timestamp-$randomSuffix';
    final deviceModel = await _getDeviceModel();
    var identitySaveStarted = false;

    try {
      final newSession = await _client.connectCryptoSign(
        authId: email,
        privateKey: keys['privateKey']!,
        realm: DeskconnConfig.realm,
      );

      final accountRes = await newSession.call(DeskconnProcedures.accountGet).timeout(DeskconnConfig.callTimeout);

      if (accountRes.args.isEmpty) {
        throw Exception("Empty account response");
      }

      session = newSession;
      account = Map<String, dynamic>.from(accountRes.args[0] as Map);

      identitySaveStarted = true;
      await DeviceIdentity.save(
        deviceId: principalId,
        privateKey: keys['privateKey']!,
        publicKey: keys['publicKey']!,
        email: email,
        deviceName: deviceName,
        deviceModel: deviceModel,
        expiresAt: principal['expires_at']?.toString(),
      );

      await loadDesktops();

      loggedIn = true;
      notifyListeners();
    } catch (_) {
      if (identitySaveStarted) {
        try {
          await DeviceIdentity.clear();
        } catch (_) {}
      }
      rethrow;
    }
  }

  static const _principalRotateThreshold = Duration(days: 5);

  Future<Session> _signIn(String email, String privateKey) =>
      _client.connectCryptoSign(authId: email, privateKey: privateKey, realm: DeskconnConfig.realm);

  Future<int?> _keyExpiry(Session s, String publicKey) async {
    try {
      final res = await traceConnection(
        DeskconnProcedures.principalList,
        () => s.call(DeskconnProcedures.principalList).timeout(DeskconnConfig.callTimeout),
      );
      final principals = res.args.isEmpty ? const [] : res.args[0] as List;
      for (final p in principals) {
        if (p is Map && p['public_key'] == publicKey) return p['expires_at'] as int?;
      }
    } catch (_) {}
    return null;
  }

  /// Renews the key once it's close to expiry, and returns the session to keep. Renewing ends
  /// the old key's sessions, this one too, possibly before its reply arrives: so the new key
  /// is kept as pending first, and tried whatever the reply.
  Future<Session> _rotatePrincipalIfExpiringSoon(Session s, String email) async {
    final oldPublicKey = await DeviceIdentity.publicKey();
    if (oldPublicKey == null || await DeviceIdentity.principalCapped()) return s;
    var expiresAt = await DeviceIdentity.principalExpiresAt();
    if (expiresAt == null) {
      // Not known since a renewal whose reply was lost.
      final millis = await _keyExpiry(s, oldPublicKey);
      if (millis == null) return s;
      await DeviceIdentity.setExpiry(millis);
      expiresAt = DateTime.fromMillisecondsSinceEpoch(millis);
    }
    if (expiresAt.difference(DateTime.now()) > _principalRotateThreshold) return s;

    final newPrivateKey = await CryptoSignKeys.generatePrivateKey();
    final newPublicKey = await CryptoSignKeys.derivePublicKey(newPrivateKey);
    await DeviceIdentity.savePending(privateKey: newPrivateKey, publicKey: newPublicKey);

    Map? reply;
    try {
      final res = await traceConnection(
        DeskconnProcedures.principalRotate,
        () => s
            .call(DeskconnProcedures.principalRotate, args: [oldPublicKey, newPublicKey])
            .timeout(DeskconnConfig.callTimeout),
      );
      reply = res.args.isEmpty ? null : res.args[0] as Map;
    } on ApplicationError catch (e) {
      // Refused: nothing changed.
      debugPrint('Principal rotation refused: $e');
      await DeviceIdentity.clearPending();
      return s;
    } catch (e) {
      debugPrint('Principal rotation got no reply: $e');
    }
    Session fresh;
    try {
      fresh = await _signIn(email, newPrivateKey);
    } catch (e) {
      // Renewed but unreachable now: the next start signs in with the new key. Without a
      // reply it stays pending, tried if the old key is gone.
      if (reply != null) await DeviceIdentity.promotePending(expiresAt: reply['expires_at'] as int?);
      debugPrint('Principal rotation failed: $e');
      return s;
    }
    final newExpiresAt = reply != null ? reply['expires_at'] as int? : await _keyExpiry(fresh, newPublicKey);
    await DeviceIdentity.promotePending(expiresAt: newExpiresAt);
    s.close().catchError((_) {});
    return fresh;
  }

  /// Signs in with the stored key, or with a pending one whose renewal's reply was lost.
  Future<Session> _signInStored(String email, String privateKey) async {
    try {
      return await _signIn(email, privateKey);
    } catch (e) {
      final pending = await DeviceIdentity.pending();
      if (pending == null) rethrow;
      final s = await _signIn(email, pending.privateKey);
      await DeviceIdentity.promotePending(expiresAt: await _keyExpiry(s, pending.publicKey));
      return s;
    }
  }

  Future<void> initialize() async {
    _setLoading(true);
    // Closed if restoring fails after signing in.
    Session? opened;

    try {
      final standaloneLogin = await StandaloneLogin.load();
      if (standaloneLogin != null) {
        _enterStandalone(standaloneLogin);
        _setLoading(false);
        return;
      }

      await DeviceIdentity.ensureKeyPair();
      final hasIdentity = await DeviceIdentity.exists();

      if (!hasIdentity) {
        loggedIn = false;
      } else {
        final privateKey = await DeviceIdentity.privateKey();
        final email = await DeviceIdentity.lastEmail();

        if (privateKey != null && email != null) {
          final signedIn = await traceConnection('Stored sign-in', () => _signInStored(email, privateKey));
          opened = signedIn;

          final res = await traceConnection(
            DeskconnProcedures.accountGet,
            () => signedIn.call(DeskconnProcedures.accountGet).timeout(DeskconnConfig.callTimeout),
          );
          if (res.args.isEmpty) throw Exception("Empty account");

          account = Map<String, dynamic>.from(res.args[0] as Map);

          session = opened = await traceConnection(
            'Principal rotation check',
            () => _rotatePrincipalIfExpiringSoon(signedIn, email),
          );

          await loadDesktops();

          loggedIn = true;
        } else {
          loggedIn = false;
        }
      }
    } catch (e) {
      debugPrint('Session restore failed: $e');
      opened?.close().catchError((_) {});
      session = null;
      account = null;
      desktops.clear();
      loggedIn = false;
    }

    _setLoading(false);
  }

  Future<List<dynamic>> cloudCall(
    String procedure, {
    List<dynamic> args = const [],
    Map<String, dynamic> kwargs = const {},
  }) async {
    final s = await _ensureSession();
    final res = await s.call(procedure, args: args, kwargs: kwargs).timeout(DeskconnConfig.callTimeout);
    return res.args;
  }

  Future<void> loadDesktops() async {
    // Standalone mode has a fixed desktop list. Otherwise reconnect through
    // _ensureSession even when a network switch left `session` null, so
    // pull-to-refresh can recover instead of silently doing nothing.
    if (standalone != null || (session == null && !loggedIn)) return;

    desktopsLoading = true;
    notifyListeners();
    final protocol = CloudConnectionManager().protocol;

    try {
      final s = await _ensureSession();
      final res = await traceConnection(
        DeskconnProcedures.resourceList,
        () => s.call(DeskconnProcedures.resourceList).timeout(DeskconnConfig.callTimeout),
      );
      final machines = res.args.isEmpty ? const [] : res.args[0] as List;
      desktops = machines.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      error = null;
    } catch (e) {
      // A protocol change ends the running load and starts its own.
      if (protocol == CloudConnectionManager().protocol) error = "Failed to load desktops";
    } finally {
      desktopsLoading = false;
      notifyListeners();
    }
  }

  Future<void> deleteDesktop(Map<String, dynamic> desktop) async {
    final s = await _ensureSession();
    await s.call(DeskconnProcedures.resourceDelete, args: [desktop['id']]).timeout(DeskconnConfig.callTimeout);
    final realm = desktop['realm']?.toString();
    if (realm != null) await DesktopConnectionManager().release(realm);
    desktops = desktops.where((d) => d['id'] != desktop['id']).toList();
    notifyListeners();
  }

  Future<void> logout() async {
    try {
      await DesktopConnectionManager().invalidateAll();
    } catch (_) {}

    StandaloneLogin.active = null;
    try {
      await StandaloneLogin.clear();
    } catch (_) {}

    try {
      final publicKey = await DeviceIdentity.publicKey();
      if (publicKey != null) {
        try {
          await session
              ?.call(DeskconnProcedures.principalDelete, kwargs: {'public_key': publicKey})
              .timeout(DeskconnConfig.callTimeout);
        } catch (_) {}
      }
      await session?.close();
      await _closeSignInSession();
    } catch (_) {}

    try {
      await CloudConnectionManager().close();
    } catch (_) {}
    CloudConnectionManager().protocol = CloudProtocol.automatic;

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.clear();
    } catch (_) {}

    try {
      await DeviceIdentity.clear();
    } catch (_) {}

    session = null;
    _signInSession = null;
    account = null;
    desktops.clear();

    loggedIn = false;
    _setLoading(false);

    notifyListeners();
  }

  Future<String> _getDeviceModel() async {
    final deviceInfoPlugin = DeviceInfoPlugin();

    try {
      if (Platform.isAndroid) {
        final androidInfo = await deviceInfoPlugin.androidInfo;
        return androidInfo.model;
      } else if (Platform.isIOS) {
        final iosInfo = await deviceInfoPlugin.iosInfo;
        return iosInfo.model;
      }
    } catch (e) {
      error = "Error getting device model";
    }

    return Platform.operatingSystem;
  }
}
