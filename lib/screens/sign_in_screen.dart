import 'package:deskconn_mobile_app/providers/session_provider.dart';
import 'package:deskconn_mobile_app/core/errors/deskconn_error_messages.dart';
import 'package:deskconn_mobile_app/core/wamp/cloud_connection_manager.dart';
import 'package:deskconn_mobile_app/core/wamp/cloud_protocol.dart';
import 'package:deskconn_mobile_app/screens/forgot_password_screen.dart';
import 'package:deskconn_mobile_app/screens/sign_in_otp_screen.dart';
import 'package:deskconn_mobile_app/screens/sign_up_screen.dart';
import 'package:deskconn_mobile_app/screens/standalone_sign_in_screen.dart';
import 'package:deskconn_mobile_app/widgets/app_snack_bar.dart';
import 'package:deskconn_mobile_app/widgets/auth_card_layout.dart';
import 'package:deskconn_mobile_app/widgets/theme_toggle.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:deskconn_mobile_app/widgets/email_check.dart';
import 'package:deskconn_mobile_app/widgets/validators.dart';

class SignInScreen extends StatefulWidget {
  const SignInScreen({super.key});

  @override
  State<SignInScreen> createState() => _SignInScreenState();
}

class _SignInScreenState extends State<SignInScreen> {
  final emailCtrl = TextEditingController();
  final passCtrl = TextEditingController();
  final passFocus = FocusNode();
  late final _emailCheck = EmailCheck(
    emailCtrl,
    showError: (error) {
      if (mounted) setState(() => emailError = error);
    },
    isActive: () => mounted && (ModalRoute.of(context)?.isCurrent ?? true),
  );
  String? emailError;
  String? passwordError;

  /// Enabled once the email is valid and a password is entered. A wrong email says why under the
  /// field as soon as the user leaves it.
  bool get _canSignIn => Validators.email(emailCtrl.text) == null && passCtrl.text.isNotEmpty;
  bool _obscurePassword = true;

  void _clearForm() {
    emailCtrl.clear();
    passCtrl.clear();
    emailError = null;
    passwordError = null;
  }

  @override
  void initState() {
    super.initState();
    _restoreEmail();
  }

  Future<void> _restoreEmail() async {
    final prefs = await SharedPreferences.getInstance();
    final email = prefs.getString('last_email');
    if (email != null) {
      if (mounted) {
        setState(() {
          emailCtrl.text = email;
        });
      }
    }
  }

  @override
  void dispose() {
    emailCtrl.dispose();
    passCtrl.dispose();
    passFocus.dispose();
    _emailCheck.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<SessionProvider>();
    final protocol = CloudConnectionManager().protocol;

    return Scaffold(
      appBar: AppBar(backgroundColor: Colors.transparent, elevation: 0, actions: const [ThemeToggleButton()]),
      body: AuthCardLayout(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: emailCtrl,
              focusNode: _emailCheck.focusNode,
              keyboardType: TextInputType.emailAddress,
              inputFormatters: emailInputFormatters,
              textInputAction: TextInputAction.next,
              onSubmitted: (_) => passFocus.requestFocus(),
              // The email check owns the email error; the password field leaves it alone.
              onChanged: (value) {
                setState(() {});
                _emailCheck.onChanged(value);
              },
              decoration: InputDecoration(labelText: 'Email', errorText: emailError),
            ),

            const SizedBox(height: 16),

            TextField(
              controller: passCtrl,
              focusNode: passFocus,
              obscureText: _obscurePassword,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => FocusScope.of(context).unfocus(),
              onChanged: (_) => setState(() => passwordError = null),
              decoration: InputDecoration(
                labelText: 'Password',
                errorText: passwordError,
                suffixIcon: IconButton(
                  tooltip: _obscurePassword ? 'Show password' : 'Hide password',
                  onPressed: () {
                    setState(() {
                      _obscurePassword = !_obscurePassword;
                    });
                  },
                  icon: Icon(_obscurePassword ? Icons.visibility_off : Icons.visibility),
                ),
              ),
            ),

            const SizedBox(height: 16),

            if (session.isLoading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 14),
                child: Center(child: SizedBox(height: 22, width: 22, child: CircularProgressIndicator(strokeWidth: 2))),
              )
            else
              ElevatedButton(
                onPressed: !_canSignIn
                    ? null
                    : () async {
                        FocusScope.of(context).unfocus();

                        setState(() {
                          emailError = Validators.email(emailCtrl.text);
                          passwordError = Validators.required(passCtrl.text, label: 'Password');
                        });

                        if (emailError != null || passwordError != null) {
                          return;
                        }

                        final email = emailCtrl.text.trim();
                        final result = await session.requestSignInOtp(email, passCtrl.text);

                        if (!context.mounted) return;

                        if (result.isSuccess) {
                          Navigator.push(context, MaterialPageRoute(builder: (_) => SignInOtpScreen(email: email)));
                        } else {
                          AppSnackBar.showError(context, result.error ?? DeskconnErrorMessages.signInFailed);
                        }
                      },
                child: const Text('Sign in'),
              ),

            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: session.isLoading
                    ? null
                    : () {
                        Navigator.push(context, MaterialPageRoute(builder: (_) => const ForgotPasswordScreen()));
                      },
                child: const Text('Forgot password?'),
              ),
            ),

            const Divider(),
            TextButton(
              onPressed: session.isLoading
                  ? null
                  : () async {
                      setState(_clearForm);

                      await Navigator.push(context, MaterialPageRoute(builder: (_) => const SignUpScreen()));

                      if (!context.mounted) return;
                      setState(_clearForm);
                    },
              child: const Text('Create account'),
            ),
            TextButton(
              onPressed: session.isLoading
                  ? null
                  : () => Navigator.push(context, MaterialPageRoute(builder: (_) => const StandaloneSignInScreen())),
              child: const Text('Connect to a standalone machine'),
            ),
            // Settings is out of reach here, so a protocol this network blocks must be undone here.
            if (protocol != CloudProtocol.automatic)
              TextButton(
                onPressed: session.isLoading ? null : () => session.setCloudProtocol(CloudProtocol.automatic),
                child: Text('Using ${protocol.label} only. Switch to Automatic'),
              ),
          ],
        ),
      ),
    );
  }
}
