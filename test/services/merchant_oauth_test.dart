import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:project_zerotype/services/merchant_oauth.dart';

class FakeDriver implements MerchantOAuthDriver {
  FakeDriver(this.initial);
  final MerchantTokens? initial;
  int refreshes = 0;
  CompletableFixture? pending;

  @override
  Future<MerchantTokens?> signIn() async => initial;
  @override
  Future<MerchantTokens?> refresh(String token) {
    expect(token, 'refresh-a');
    refreshes++;
    pending = CompletableFixture();
    return pending!.result.future;
  }
}

class CompletableFixture {
  final result = Completer<MerchantTokens?>();
}

void main() {
  test('merchant configuration requires operator HTTPS origin and issuer', () {
    final valid = MerchantOAuthConfig(
      origin: 'https://merchant.example/',
      issuer: 'https://id.example/tenant/',
      clientId: 'fixture-client',
      audience: 'https://merchant.example/api',
    );
    expect(valid.origin, 'https://merchant.example');
    expect(valid.resource, {'audience': 'https://merchant.example/api'});
    for (final invalid in [
      'http://localhost:8000',
      'https://merchant.example/path',
      'https://a@merchant.example',
      'https://merchant.example?key=no',
    ]) {
      expect(
        () => MerchantOAuthConfig(
          origin: invalid,
          issuer: 'https://id.example',
          clientId: 'x',
          audience: 'y',
        ),
        throwsFormatException,
      );
    }
    expect(
      () => MerchantOAuthConfig(
        origin: 'https://merchant.example',
        issuer: 'http://id.example',
        clientId: 'x',
        audience: 'y',
      ),
      throwsFormatException,
    );
    expect(
      () => MerchantOAuthConfig(
        origin: 'https://merchant.example',
        issuer: 'https://id.example',
        clientId: '',
        audience: 'y',
      ),
      throwsFormatException,
    );
  });

  test('rotating refresh is coalesced; close during refresh cannot restore credentials', () async {
    var now = DateTime.utc(2027);
    final driver = FakeDriver(
      MerchantTokens(
        'access-a',
        now.add(const Duration(minutes: 2)),
        refreshToken: 'refresh-a',
      ),
    );
    final session = MerchantTokenSession(driver, now: () => now);
    expect(await session.signIn(), true);
    expect(await session.accessToken(), 'access-a');
    now = now.add(const Duration(minutes: 2));
    final a = session.accessToken();
    final b = session.accessToken();
    expect(driver.refreshes, 1);
    session.close();
    driver.pending!.result.complete(
      MerchantTokens(
        'access-b',
        now.add(const Duration(minutes: 2)),
        refreshToken: 'refresh-b',
      ),
    );
    expect(await a, isNull);
    expect(await b, isNull);
    expect(await session.accessToken(), isNull);
    expect(await session.signIn(), false);
  });

  test('one refresh succeeds; rotated token without replacement requires new login at expiration', () async {
    var now = DateTime.utc(2027);
    final driver = FakeDriver(
      MerchantTokens(
        'access-a',
        now.add(const Duration(minutes: 2)),
        refreshToken: 'refresh-a',
      ),
    );
    final session = MerchantTokenSession(driver, now: () => now);
    expect(await session.signIn(), true);
    now = now.add(const Duration(minutes: 2));
    final a = session.accessToken();
    final b = session.accessToken();
    expect(driver.refreshes, 1);
    driver.pending!.result.complete(
      MerchantTokens('access-b', now.add(const Duration(minutes: 2))),
    );
    expect(await a, 'access-b');
    expect(await b, 'access-b');
    now = now.add(const Duration(minutes: 2));
    expect(await session.accessToken(), isNull);
    expect(driver.refreshes, 1);
  });

  test(
    'lost refresh response is not retried using the old rotation credential',
    () async {
      var now = DateTime.utc(2027);
      final driver = FakeDriver(
        MerchantTokens(
          'access-a',
          now.add(const Duration(minutes: 2)),
          refreshToken: 'refresh-a',
        ),
      );
      final session = MerchantTokenSession(driver, now: () => now);
      expect(await session.signIn(), true);
      now = now.add(const Duration(minutes: 2));
      final a = session.accessToken();
      driver.pending!.result.completeError(Exception('fixture lost response'));
      expect(await a, isNull);
      expect(await session.accessToken(), isNull);
      expect(driver.refreshes, 1);
    },
  );

  test('cancelled or invalid sign-in supplies no access token', () async {
    final now = DateTime.utc(2027);
    for (final fixture in [
      null,
      MerchantTokens('bad token', now.add(const Duration(minutes: 1))),
      MerchantTokens('expired', now),
    ]) {
      final session = MerchantTokenSession(FakeDriver(fixture), now: () => now);
      expect(await session.signIn(), false);
      expect(await session.accessToken(), isNull);
    }
  });
}
