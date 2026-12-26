import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:deskconn_mobile_app/providers/auth_provider.dart';
import 'package:deskconn_mobile_app/providers/session_provider.dart';
import 'package:deskconn_mobile_app/providers/theme_provider.dart';
import 'package:deskconn_mobile_app/screens/forgot_password_screen.dart';
import 'package:deskconn_mobile_app/screens/sign_in_screen.dart';
import 'package:deskconn_mobile_app/screens/sign_up_screen.dart';
import 'package:deskconn_mobile_app/screens/standalone_sign_in_screen.dart';
import 'package:deskconn_mobile_app/theme/app_theme.dart';
import 'package:deskconn_mobile_app/widgets/email_check.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The sign-in style screens keep their main button disabled until the form can be sent: a valid
/// email (whose error shows under the field on leaving it) and the other fields filled. Standalone
/// machine has no email; its URL and fingerprint formats are checked on tap.

Future<void> _pump(WidgetTester tester, Widget screen) async {
  SharedPreferences.setMockInitialValues({});
  tester.view.physicalSize = const Size(800, 2000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AuthProvider()),
        ChangeNotifierProvider(create: (_) => SessionProvider()),
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
      ],
      child: MaterialApp(theme: DeskconnTheme.light(), home: screen),
    ),
  );
  await tester.pump();
}

Finder _field(String label) => find.widgetWithText(TextField, label);

bool _enabled(WidgetTester tester, String label) =>
    tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, label)).onPressed != null;

void main() {
  setUpAll(DesktopConnectionManager.new);

  testWidgets('Sign in: disabled until the email is valid and a password is entered', (tester) async {
    await _pump(tester, const SignInScreen());
    expect(find.widgetWithText(TextButton, 'Connect to a standalone machine'), findsOneWidget);
    expect(_enabled(tester, 'Sign in'), isFalse);

    await tester.enterText(_field('Email'), 'name@');
    await tester.enterText(_field('Password'), 'secret');
    await tester.pump();
    expect(_enabled(tester, 'Sign in'), isFalse);

    await tester.enterText(_field('Email'), 'name@example.com');
    await tester.pump();
    expect(_enabled(tester, 'Sign in'), isTrue);
  });

  testWidgets('Forgot password: disabled until the email is valid', (tester) async {
    await _pump(tester, const ForgotPasswordScreen());
    expect(_enabled(tester, 'Send reset code'), isFalse);

    await tester.enterText(_field('Email'), 'not-an-email');
    await tester.pump();
    expect(_enabled(tester, 'Send reset code'), isFalse);

    await tester.enterText(_field('Email'), 'name@example.com');
    await tester.pump();
    expect(_enabled(tester, 'Send reset code'), isTrue);
  });

  testWidgets('Create account: disabled until the email is valid and the rest is filled', (tester) async {
    await _pump(tester, const SignUpScreen());
    expect(_enabled(tester, 'Create account'), isFalse);

    await tester.enterText(_field('Email'), 'name@');
    await tester.enterText(_field('Username'), 'shahid');
    await tester.enterText(_field('Password'), 'Str0ng!Passw0rd');
    await tester.pump();
    expect(_enabled(tester, 'Create account'), isFalse);

    await tester.enterText(_field('Email'), 'name@example.com');
    await tester.pump();
    expect(_enabled(tester, 'Create account'), isTrue);
  });

  testWidgets('Standalone machine: disabled until all four fields are filled', (tester) async {
    await _pump(tester, const StandaloneSignInScreen());
    expect(_enabled(tester, 'Connect'), isFalse);

    await tester.enterText(_field('URL'), 'host:8080');
    await tester.enterText(_field('Username'), 'me');
    await tester.enterText(_field('Password'), 'secret');
    await tester.pump();
    expect(_enabled(tester, 'Connect'), isFalse);

    await tester.enterText(_field('Certificate fingerprint'), 'abc');
    await tester.pump();
    expect(_enabled(tester, 'Connect'), isTrue);

    await tester.tap(find.widgetWithText(ElevatedButton, 'Connect'));
    await tester.pump();
    expect(tester.widget<TextField>(_field('Certificate fingerprint')).decoration!.errorText, isNotNull);
  });

  group('the email is checked when the user leaves the field', () {
    String? emailError(WidgetTester tester) => tester.widget<TextField>(_field('Email')).decoration!.errorText;

    Future<void> leaveEmail(WidgetTester tester, String email) async {
      await tester.enterText(_field('Email'), email);
      await tester.testTextInput.receiveAction(TextInputAction.next);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
    }

    testWidgets('Sign in: typing the password keeps the email error showing', (tester) async {
      await _pump(tester, const SignInScreen());
      await leaveEmail(tester, 'name@');
      await tester.enterText(_field('Password'), 's');
      await tester.pump();
      expect(emailError(tester), 'Invalid email');
    });

    testWidgets('a pause in typing shows the error without leaving the field', (tester) async {
      await _pump(tester, const ForgotPasswordScreen());
      await tester.enterText(_field('Email'), 'name@gmail');
      await tester.pump();
      expect(emailError(tester), isNull);

      await tester.pump(EmailCheck.pause);
      expect(emailError(tester), 'Invalid email');
    });

    testWidgets('once showing, the error follows each keystroke and goes when the email is right', (tester) async {
      await _pump(tester, const SignUpScreen());
      await leaveEmail(tester, 'name@');
      expect(emailError(tester), 'Invalid email');

      await tester.enterText(_field('Email'), 'name@example');
      await tester.pump();
      expect(emailError(tester), 'Invalid email');

      await tester.enterText(_field('Email'), 'name@example.com');
      await tester.pump();
      expect(emailError(tester), isNull);
    });

    testWidgets('after the field is emptied, a new email starts without an error', (tester) async {
      await _pump(tester, const SignInScreen());
      await tester.enterText(_field('Email'), 'abc');
      await tester.pump(EmailCheck.pause);
      expect(emailError(tester), 'Invalid email');

      // Opening Create account clears the sign-in form.
      await tester.tap(find.text('Create account'));
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(SignUpScreen))).pop();
      await tester.pumpAndSettle();

      await tester.enterText(_field('Email'), 'n');
      await tester.pump();
      expect(emailError(tester), isNull);
    });

    testWidgets('opening another screen does not count as leaving the field', (tester) async {
      await _pump(tester, const SignInScreen());
      await tester.enterText(_field('Email'), 'name@');
      await tester.tap(find.text('Forgot password?'));
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(ForgotPasswordScreen))).pop();
      await tester.pumpAndSettle();

      expect(emailError(tester), isNull);
    });

    for (final (name, screen) in [
      ('Sign in', const SignInScreen()),
      ('Create account', const SignUpScreen()),
      ('Forgot password', const ForgotPasswordScreen()),
    ]) {
      testWidgets('$name: a mistyped email shows its error on leaving the field', (tester) async {
        await _pump(tester, screen);
        await leaveEmail(tester, 'name@');
        expect(emailError(tester), 'Invalid email');
      });

      testWidgets('$name: a valid email shows no error on leaving the field', (tester) async {
        await _pump(tester, screen);
        await leaveEmail(tester, 'name@example.com');
        expect(emailError(tester), isNull);
      });

      testWidgets('$name: an empty email shows no error just for passing through', (tester) async {
        await _pump(tester, screen);
        await tester.tap(_field('Email'));
        await tester.pump();
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump();
        expect(emailError(tester), isNull);
      });
    }
  });

  group('email fields drop spaces as they come in', () {
    for (final (name, screen) in [
      ('Sign in', const SignInScreen()),
      ('Create account', const SignUpScreen()),
      ('Forgot password', const ForgotPasswordScreen()),
    ]) {
      testWidgets(name, (tester) async {
        await _pump(tester, screen);

        await tester.enterText(_field('Email'), ' name@example.com ');
        await tester.pump();

        expect(tester.widget<TextField>(_field('Email')).controller!.text, 'name@example.com');
      });
    }
  });
}
