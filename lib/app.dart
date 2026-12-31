import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'config/routes.dart';
import 'config/theme.dart';
import 'controllers/language_controller.dart';
import 'services/commerce_api.dart';
import 'views/quick_listing/quick_listing_home.dart';
import 'views/screens/language_selection_screen.dart';
import 'views/screens/seller_profile_screen.dart';

class BazaarSetuApp extends StatelessWidget {
  const BazaarSetuApp({super.key, this.commerce});

  /// An authenticated commerce session is injected by the host after sign-in.
  final CommerceApi? commerce;

  @override
  Widget build(BuildContext context) {
    final langCtrl = context.watch<LanguageController>();

    return MaterialApp(
      title: 'BazaarSetu',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      initialRoute: (!langCtrl.isLoaded || !langCtrl.isLanguageSetupDone)
          ? AppRoutes.languageSelection
          : AppRoutes.home,
      routes: {
        AppRoutes.languageSelection: (_) =>
            const LanguageSelectionScreen(isInitialSetup: true),
        AppRoutes.home: (_) => QuickListingHome(commerce: commerce),
        AppRoutes.sellerProfile: (_) => const SellerProfileScreen(),
      },
    );
  }
}
