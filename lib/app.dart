import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'config/routes.dart';
import 'config/theme.dart';
import 'controllers/language_controller.dart';
import 'services/commerce_api.dart';
import 'services/merchant_session.dart';
import 'views/quick_listing/quick_listing_home.dart';
import 'views/quick_listing/quick_listing_copy.dart';
import 'views/screens/language_selection_screen.dart';
import 'views/screens/seller_profile_screen.dart';

class BazaarSetuApp extends StatelessWidget {
  const BazaarSetuApp({super.key, this.commerce, this.merchant});

  /// An authenticated commerce session is injected by the host after sign-in.
  final CommerceApi? commerce;
  final MerchantSession? merchant;

  @override
  Widget build(BuildContext context) {
    final langCtrl = context.watch<LanguageController>();

    final session = merchant;
    if (session != null) {
      return ListenableBuilder(
        listenable: session,
        builder: (context, _) {
          if (session.isClosed) {
            return MaterialApp(
              key: const ValueKey('signed-out-merchant'),
              theme: AppTheme.light,
              home: Scaffold(
                body: Center(
                  child: Text(
                    QuickCopy(langCtrl.primaryLanguageCode).t(
                      'Seller session ended. Sign in again.',
                      'विक्रेता सत्र समाप्त हुआ। फिर से साइन इन करें।',
                      'विक्रेता सत्र संपले. पुन्हा साइन इन करा.',
                    ),
                  ),
                ),
              ),
            );
          }
          return _workspace(langCtrl);
        },
      );
    }
    return _workspace(langCtrl);
  }

  Widget _workspace(LanguageController langCtrl) {
    return MaterialApp(
      key: ObjectKey(merchant),
      title: 'BazaarSetu',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      initialRoute: (!langCtrl.isLoaded || !langCtrl.isLanguageSetupDone)
          ? AppRoutes.languageSelection
          : AppRoutes.home,
      routes: {
        AppRoutes.languageSelection: (_) => LanguageSelectionScreen(
          isInitialSetup: true,
          showTestEndpoint: merchant == null,
        ),
        AppRoutes.home: (_) =>
            QuickListingHome(commerce: commerce, merchant: merchant),
        if (merchant == null)
          AppRoutes.sellerProfile: (_) => const SellerProfileScreen(),
      },
    );
  }
}
