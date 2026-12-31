import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:project_zerotype/controllers/language_controller.dart';
import 'package:project_zerotype/services/merchant_oauth.dart';
import 'package:project_zerotype/services/merchant_session.dart';
import 'package:project_zerotype/views/screens/merchant_login_gate.dart';

class FakeLogin implements MerchantOAuthDriver {
  int calls = 0;
  @override
  Future<MerchantTokens?> signIn() async {
    calls++;
    return MerchantTokens(
      'fixture-access',
      DateTime.now().add(const Duration(minutes: 5)),
    );
  }

  @override
  Future<MerchantTokens?> refresh(String token) async => null;
}

Future<LanguageController> settings() async {
  SharedPreferences.setMockInitialValues({});
  final ctrl = LanguageController(autoLoad: false);
  await ctrl.loadLanguagePreference();
  await ctrl.setLanguagePreferences(
    mode: LanguageDisplayMode.single,
    primaryCode: 'en',
  );
  return ctrl;
}

void main() {
  testWidgets(
    'unconfigured merchant mode cannot enter pilot or ask for credentials',
    (tester) async {
      final language = await settings();
      final driver = FakeLogin();
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: language,
          child: MerchantLoginGate(config: null, driver: driver),
        ),
      );
      await tester.pumpAndSettle();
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
      expect(driver.calls, 0);
      expect(find.text('Products'), findsNothing);
    },
  );

  testWidgets(
    'browser login alone cannot unlock workspace; gateway verifies then logout resets',
    (tester) async {
      final language = await settings();
      final driver = FakeLogin();
      var rejected = true;
      var meCalls = 0;
      MerchantSession? active;
      final config = MerchantOAuthConfig(
        origin: 'https://merchant.example',
        issuer: 'https://id.example',
        clientId: 'fixture',
        audience: 'https://merchant.example/api',
      );
      Future<MerchantSession> connect(
        String origin,
        Future<String?> Function() provider,
      ) async {
        active = await MerchantSession.connect(
          origin,
          accessTokenProvider: provider,
          identityClient: MockClient((request) async {
            meCalls++;
            expect(request.url.path, '/api/v2/commerce/me');
            expect(request.headers['authorization'], 'Bearer fixture-access');
            return http.Response(
              rejected ? '{}' : '{"seller_id":"seller-a"}',
              rejected ? 401 : 200,
            );
          }),
          listingClient: MockClient((_) async => http.Response('{}', 404)),
          commerceClient: MockClient((_) async => http.Response('[]', 200)),
        );
        return active!;
      }

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: language,
          child: MerchantLoginGate(
            config: config,
            driver: driver,
            connect: connect,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();
      expect(meCalls, 1);
      expect(
        find.text('Could not verify your seller account. Try again.'),
        findsOneWidget,
      );
      expect(find.text('Products'), findsNothing);
      rejected = false;
      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();
      expect(meCalls, 2);
      expect(find.text('Products'), findsOneWidget);
      expect(active!.sellerScope, 'seller-a');
      expect(find.byTooltip('Profile'), findsNothing);
      await tester.tap(find.byTooltip('Sign out'));
      await tester.pumpAndSettle();
      expect(find.text('Sign out?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Sign out'));
      await tester.pumpAndSettle();
      expect(find.text('Sign in'), findsOneWidget);
      expect(find.text('Products'), findsNothing);
      expect(active!.isClosed, true);
    },
  );
}
