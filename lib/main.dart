import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'app.dart';
import 'controllers/language_controller.dart';
import 'controllers/seller_profile_controller.dart';
import 'services/storage_service.dart';

/// Starts the standalone local frontend without connecting to backend services.
void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final languageCtrl = LanguageController(autoLoad: false);
  await languageCtrl.loadLanguagePreference();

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
