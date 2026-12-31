import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/services/commerce_api.dart';
import 'package:project_zerotype/views/commerce/privacy_intake_screen.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_copy.dart';

const session = 'e5a71103-2095-4d09-b90a-c5ba5c88fc8f';

void main() {
  testWidgets(
    'withdrawal asks confirmation and shows pending review, not deletion',
    (tester) async {
      var posts = 0;
      var paused = false;
      Map<String, dynamic> row() => {
        'seller_id': 's1',
        'session_id': session,
        'product_name': 'Clay pot',
        'first_authorized_at': '2026-12-31T10:00:00Z',
        'status': paused ? 'PAUSED_PENDING_REVIEW' : 'ACTIVE',
        'request_id': paused ? 'request-123' : null,
        'requested_at': paused ? '2026-12-31T10:01:00Z' : null,
      };
      final api = CommerceApi(
        'https://fixture.supabase.co/functions/v1/merchant',
        privacyRequestsEnabled: true,
        sellerScope: 's1',
        credentialProvider: () async => const CommerceCredential(
          's1',
          'fixture',
          publishableKey: 'sb_publishable_fixture',
        ),
        client: MockClient((r) async {
          expect(r.headers['apikey'], 'sb_publishable_fixture');
          if (r.method == 'POST') {
            expect(
              r.url.path,
              '/functions/v1/merchant/api/v2/commerce/privacy/withdraw',
            );
            expect(jsonDecode(r.body), {
              'session_id': session,
              'confirmed': true,
            });
            expect(r.headers['idempotency-key'], isNotNull);
            posts++;
            paused = true;
            return http.Response(jsonEncode(row()), 200);
          }
          expect(r.url.path, '/functions/v1/merchant/api/v2/commerce/privacy');
          return http.Response(jsonEncode([row()]), 200);
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(
        MaterialApp(
          home: PrivacyIntakeScreen(api: api, copy: const QuickCopy('en')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Consent active'), findsOneWidget);
      await tester.tap(
        find.widgetWithText(OutlinedButton, 'Withdraw AI consent'),
      );
      await tester.pumpAndSettle();
      expect(find.text('Withdraw AI consent?'), findsOneWidget);
      await tester.tap(find.text('Keep consent'));
      await tester.pumpAndSettle();
      expect(posts, 0);
      await tester.tap(
        find.widgetWithText(OutlinedButton, 'Withdraw AI consent'),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('confirm-privacy-withdrawal')),
      );
      await tester.pumpAndSettle();
      expect(posts, 1);
      expect(
        find.text('New AI processing paused · deletion review pending'),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(OutlinedButton, 'Withdraw AI consent'),
        findsNothing,
      );
      expect(find.text('Request ID: request-123'), findsOneWidget);
    },
  );

  test(
    'privacy API is Supabase only; does not trust foreign seller response',
    () async {
      final wrong = CommerceApi(
        'https://fixture.supabase.co/functions/v1/merchant',
        privacyRequestsEnabled: true,
        sellerScope: 's1',
        credentialProvider: () async => const CommerceCredential(
          's1',
          'fixture',
          publishableKey: 'sb_publishable_fixture',
        ),
        client: MockClient(
          (r) async => http.Response(
            jsonEncode([
              {
                'seller_id': 's2',
                'session_id': session,
                'status': 'ACTIVE',
                'first_authorized_at': '2026-12-31',
              },
            ]),
            200,
          ),
        ),
      );
      addTearDown(wrong.close);
      await expectLater(
        wrong.privacyIntakes(),
        throwsA(isA<CommerceApiException>()),
      );
      final stagingWithoutMigration = CommerceApi(
        'https://fixture.supabase.co/functions/v1/merchant',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient(
          (_) async => throw StateError(
            'feature must not call undeployed privacy endpoint',
          ),
        ),
      );
      addTearDown(stagingWithoutMigration.close);
      expect(stagingWithoutMigration.supportsPrivacyRequests, false);
      await expectLater(
        stagingWithoutMigration.privacyIntakes(),
        throwsA(isA<CommerceApiException>()),
      );
      final legacy = CommerceApi(
        'https://merchant.example',
        privacyRequestsEnabled: true,
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient(
          (_) async => throw StateError('must not call legacy endpoint'),
        ),
      );
      addTearDown(legacy.close);
      expect(legacy.supportsPrivacyRequests, false);
      await expectLater(
        legacy.privacyIntakes(),
        throwsA(isA<CommerceApiException>()),
      );
    },
  );
}
