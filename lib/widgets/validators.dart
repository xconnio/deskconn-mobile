import 'package:flutter/services.dart';

/// Email fields drop spaces as they come in: an address has none, and one a keyboard or autofill
/// adds, such as after the address, would otherwise make it fail.
final List<TextInputFormatter> emailInputFormatters = [FilteringTextInputFormatter.deny(RegExp(r'\s'))];

class Validators {
  static const passwordRequirement =
      'Password should be at least 8 characters and include uppercase, lowercase, number, and special character.';

  static String? required(String v, {String label = 'Field'}) {
    if (v.trim().isEmpty) return '$label is required';
    return null;
  }

  static String? email(String v) {
    if (v.trim().isEmpty) return 'Email is required';
    final r = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');
    if (!r.hasMatch(v.trim())) return 'Invalid email';
    return null;
  }

  static String? name(String v, {String label = 'Name'}) {
    if (v.trim().isEmpty) return '$label is required';
    if (v.trim().length < 2) return '$label is too short';
    return null;
  }

  static String? password(String v) {
    if (v.isEmpty) return 'Password is required';

    if (!isPasswordValid(v)) return passwordRequirement;
    return null;
  }

  /// Each rule a password must meet, labelled for a live checklist.
  static final List<PasswordRule> passwordRules = [
    PasswordRule('At least 8 characters', (v) => v.length >= 8),
    PasswordRule('One uppercase letter', (v) => RegExp(r'[A-Z]').hasMatch(v)),
    PasswordRule('One lowercase letter', (v) => RegExp(r'[a-z]').hasMatch(v)),
    PasswordRule('One number', (v) => RegExp(r'[0-9]').hasMatch(v)),
    PasswordRule('One special character', (v) => RegExp(r'[!@#$%^&*(),.?":{}|<>]').hasMatch(v)),
  ];

  static bool isPasswordValid(String v) => passwordRules.every((rule) => rule.test(v));

  static String? otp(String v) {
    if (v.trim().isEmpty) return 'OTP is required';
    if (!isOtpValid(v)) return 'OTP must be 6 digits';
    return null;
  }

  static bool isOtpValid(String v) {
    return RegExp(r'^\d{6}$').hasMatch(v.trim());
  }
}

class PasswordRule {
  final String label;
  final bool Function(String) test;

  const PasswordRule(this.label, this.test);
}
