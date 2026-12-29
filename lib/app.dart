import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'config/routes.dart';
import 'config/theme.dart';
import 'controllers/language_controller.dart';
import 'views/quick_listing/quick_listing_home.dart';
import 'views/screens/language_selection_screen.dart';
import 'views/screens/seller_profile_screen.dart';

class BazaarSetuApp extends StatelessWidget {
  const BazaarSetuApp({super.key});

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
        AppRoutes.home: (_) => const QuickListingHome(),
        AppRoutes.sellerProfile: (_) => const SellerProfileScreen(),
      },
    );
  }
}
