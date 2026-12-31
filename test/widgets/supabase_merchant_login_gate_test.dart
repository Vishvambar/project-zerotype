import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:project_zerotype/controllers/language_controller.dart';
import 'package:project_zerotype/services/merchant_session.dart';
import 'package:project_zerotype/services/supabase_merchant_auth.dart';
import 'package:project_zerotype/views/screens/supabase_merchant_login_gate.dart';

void main() {
  Future<LanguageController> settings() async {
    SharedPreferences.setMockInitialValues({});
    final language = LanguageController(autoLoad: false);
    await language.loadLanguagePreference();
    await language.setLanguagePreferences(
      mode: LanguageDisplayMode.single,
      primaryCode: 'en',
    );
    return language;
  }

  testWidgets(
    'missing Supabase configuration cannot collect credentials or unlock pilot',
    (tester) async {
      final language = await settings();
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: language,
          child: const SupabaseMerchantLoginGate(config: null),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('supabase-email')), findsNothing);
      expect(
        find.text('Seller service is not configured. Contact the operator.'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Sign in'))
            .onPressed,
        isNull,
      );
    },
  );
  testWidgets(
    'password cleared and Auth alone cannot unlock; gateway verification then logout returns to sign in',
    (tester) async {
      final language = await settings();
      const origin = 'https://fixture.supabase.co';
      const publicKey = 'sb_publishable_fixture';
      final config = SupabaseMerchantConfig(
        projectUrl: origin,
        publishableKey: publicKey,
      );
      bool reject = true;
      int signIns = 0;
      int revocations = 0;
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: language,
          child: SupabaseMerchantLoginGate(
            config: config,
            driverFactory: (c, input) => SupabasePasswordDriver(
              c,
              input,
              client: MockClient((r) async {
                expect(r.headers['apikey'], publicKey);
                if (r.url.path.endsWith('/logout')) {
                  revocations++;
                  return http.Response('', 204);
                }
                signIns++;
                return http.Response(
                  '{"token_type":"bearer","access_token":"fixture","refresh_token":"refresh","expires_in":300}',
                  200,
                );
              }),
            ),
            connect: (c, provider) => MerchantSession.connect(
              c.merchantOrigin,
              publishableKey: c.publishableKey,
              accessTokenProvider: provider,
              identityClient: MockClient((r) async {
                expect(r.url.path, '/functions/v1/merchant/api/v2/commerce/me');
                return http.Response(
                  reject ? '{}' : '{"seller_id":"s1"}',
                  reject ? 401 : 200,
                );
              }),
              listingClient: MockClient((_) async => http.Response('{}', 404)),
              commerceClient: MockClient((_) async => http.Response('[]', 200)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('supabase-email')),
        'test@example.invalid',
      );
      await tester.enterText(
        find.byKey(const ValueKey('supabase-password')),
        'fixture-password',
      );
      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();
      expect(signIns, 1);
      expect(find.text('Products'), findsNothing);
      expect(
        find.text(
          'Could not verify your seller account. Check your credentials or contact the operator.',
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('supabase-password')))
            .controller!
            .text,
        isEmpty,
      );
      reject = false;
      await tester.enterText(
        find.byKey(const ValueKey('supabase-password')),
        'fixture-password',
      );
      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();
      expect(signIns, 2);
      expect(find.text('Products'), findsOneWidget);
      await tester.tap(find.byTooltip('Sign out'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Sign out'));
      await tester.pumpAndSettle();
      expect(find.text('Sign in'), findsOneWidget);
      expect(find.text('Products'), findsNothing);
      expect(revocations, greaterThanOrEqualTo(1));
    },
  );
}
