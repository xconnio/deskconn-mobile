import 'dart:convert';

import 'package:deskconn_mobile_app/core/errors/deskconn_error_mapper.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart';

typedef CloudCall = Future<List<dynamic>> Function(String procedure, {List<dynamic> args, Map<String, dynamic> kwargs});

typedef Json = Map<String, dynamic>;

const accessRoles = ['admin', 'member'];

String accessErrorMessage(Object error, String fallback) {
  if (error is ApplicationError && error.args != null && error.args!.isNotEmpty) {
    final raw = error.args!.first.toString();
    try {
      final parsed = jsonDecode(raw);
      if (parsed is List) return parsed.map((e) => e is Map ? (e['msg'] ?? e).toString() : e.toString()).join('; ');
    } catch (_) {}
    if (raw.isNotEmpty) return raw;
  }
  return DeskconnErrorMapper.messageFor(error, fallback: fallback);
}

String personName(Json? user, Object? fallbackId) {
  final name = user?['name']?.toString();
  if (name != null && name.isNotEmpty) return name;
  final email = user?['email']?.toString();
  if (email != null && email.isNotEmpty) return email;
  return fallbackId?.toString() ?? 'Unknown';
}

String? personEmail(Json? user) {
  final name = user?['name']?.toString();
  final email = user?['email']?.toString();
  return name != null && name.isNotEmpty && email != null && email.isNotEmpty ? email : null;
}

Json? asJson(Object? value) => value is Map ? Map<String, dynamic>.from(value) : null;

class AccessApi {
  AccessApi(this._call);

  final CloudCall _call;

  // The list procedures answer with one list, as args[0].
  Future<List<Json>> _list(String procedure, [List<dynamic> args = const []]) async {
    final result = await _call(procedure, args: args);
    final items = result.isEmpty ? null : result.first;
    return [
      if (items is List)
        for (final item in items)
          if (item is Map) Map<String, dynamic>.from(item),
    ];
  }

  Future<Json?> _one(String procedure, [List<dynamic> args = const []]) async {
    final result = await _call(procedure, args: args);
    return result.isEmpty ? null : asJson(result.first);
  }

  Future<Json?> myMachineAccess(String desktopId) => _one('io.xconn.iam.resource.access.get', [desktopId]);

  // Each with the person's email and name.
  Future<List<Json>> machineUsers(String desktopId) => _list('io.xconn.iam.resource.access.list', [desktopId]);

  Future<void> setUserRole(String desktopId, String email, String role) =>
      _call('io.xconn.iam.resource.access.set', args: [desktopId, email, role]);

  Future<void> revokeUser(String desktopId, String email) =>
      _call('io.xconn.iam.resource.access.revoke', args: [desktopId, email]);

  Future<void> inviteToMachine(String desktopId, String email, String role) =>
      _call('io.xconn.iam.resource.invite.create', args: [desktopId, email, role]);

  // Each with resource_name, inviter_email and inviter_name.
  Future<List<Json>> machineInvitesInbox() => _list('io.xconn.iam.resource.invite.received');

  // Each with the invitee's email.
  Future<List<Json>> machineInvitesOutbox() => _list('io.xconn.iam.resource.invite.sent');

  Future<void> respondToMachineInvite(String id, bool accept) =>
      _call('io.xconn.iam.resource.invite.respond', args: [id, accept]);

  Future<void> cancelMachineInvite(String id) => _call('io.xconn.iam.resource.invite.cancel', args: [id]);
}
