import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'app.dart';
import 'controllers/language_controller.dart';
import 'controllers/seller_profile_controller.dart';
import 'services/storage_service.dart';
import 'services/merchant_oauth.dart';
import 'services/supabase_merchant_auth.dart';
import 'views/screens/supabase_merchant_login_gate.dart';
import 'views/screens/merchant_login_gate.dart';

/// Merchant builds fail closed on missing identity configuration. Pilot builds
/// remain explicitly local/test-only until an operator configures a provider.
void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final languageCtrl = LanguageController(autoLoad: false);
  await languageCtrl.loadLanguagePreference();

  const mode = String.fromEnvironment('BAAZARSETU_MODE', defaultValue: 'pilot');
  if (mode == 'supabase-merchant') {
    SupabaseMerchantConfig? config;
    if (!kIsWeb &&
        const {
          TargetPlatform.android,
          TargetPlatform.iOS,
        }.contains(defaultTargetPlatform)) {
      try {
        config = SupabaseMerchantConfig.fromBuild();
      } on FormatException {
        // Fail closed: no editable pilot URL or unverified local account.
      }
    }
    runApp(
      ChangeNotifierProvider.value(
        value: languageCtrl,
        child: SupabaseMerchantLoginGate(config: config),
      ),
    );
    return;
  }
  if (mode != 'pilot') {
    MerchantOAuthConfig? config;
    MerchantOAuthDriver? driver;
    if (mode == 'merchant' &&
        !kIsWeb &&
        const {
          TargetPlatform.android,
          TargetPlatform.iOS,
        }.contains(defaultTargetPlatform)) {
      try {
        config = MerchantOAuthConfig.fromBuild();
        driver = AppAuthMerchantDriver(config);
      } on FormatException {
        // No fallback to the pilot workspace or seller-entered endpoint.
      }
    }
    runApp(
      ChangeNotifierProvider.value(
        value: languageCtrl,
        child: MerchantLoginGate(config: config, driver: driver),
      ),
    );
    return;
  }

  final sellerProfileCtrl = SellerProfileController(
    storageService: StorageService(),
    autoLoad: false,
  );
  await sellerProfileCtrl.loadProfile();

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: languageCtrl),
        ChangeNotifierProvider.value(value: sellerProfileCtrl),
      ],
      child: const BazaarSetuApp(),
    ),
  );
}
