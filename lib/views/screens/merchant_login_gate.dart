import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../app.dart';
import '../../config/routes.dart';
import '../../config/theme.dart';
import '../../controllers/language_controller.dart';
import '../../services/merchant_oauth.dart';
import '../../services/merchant_session.dart';
import '../quick_listing/quick_listing_copy.dart';
import 'language_selection_screen.dart';

typedef ConnectMerchant = Future<MerchantSession> Function(
  String origin,
  Future<String?> Function() tokenProvider,
);

/// Merchant mode is separate from pilot mode. No test endpoint, local profile,
/// or unverified storefront is displayed on sign-in failure.
class MerchantLoginGate extends StatefulWidget {
  const MerchantLoginGate({
    super.key,
    required this.config,
    required this.driver,
    this.connect,
  });
  final MerchantOAuthConfig? config;
  final MerchantOAuthDriver? driver;
  final ConnectMerchant? connect;

  @override
  State<MerchantLoginGate> createState() => _MerchantLoginGateState();
}

class _MerchantLoginGateState extends State<MerchantLoginGate> {
  MerchantTokenSession? _tokens;
  MerchantSession? _session;
  bool _busy = false;
  bool _failed = false;

  Future<void> _signIn() async {
    final config = widget.config;
    final driver = widget.driver;
    if (_busy || config == null || driver == null) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    final tokens = MerchantTokenSession(driver);
    _tokens = tokens;
    try {
      if (!await tokens.signIn()) {
        tokens.close();
        return;
      }
      final connector =
          widget.connect ??
          (origin, provider) =>
              MerchantSession.connect(origin, accessTokenProvider: provider);
      final session = await connector(config.origin, tokens.accessToken);
      if (!mounted || !identical(_tokens, tokens)) {
        session.dispose();
        tokens.close();
        return;
      }
      session.addListener(_sessionChanged);
      setState(() => _session = session);
    } catch (_) {
      tokens.close();
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _sessionChanged() {
    final session = _session;
    if (session == null || !session.isClosed) return;
    session.removeListener(_sessionChanged);
    _tokens?.close();
    _tokens = null;
    if (mounted) setState(() => _session = null);
    // ChangeNotifier cannot be disposed from inside its notification.
    WidgetsBinding.instance.addPostFrameCallback((_) => session.dispose());
  }

  @override
  void dispose() {
    final session = _session;
    session?.removeListener(_sessionChanged);
    session?.dispose();
    _tokens?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final language = context.watch<LanguageController>();
    final copy = QuickCopy(language.primaryLanguageCode);
    final session = _session;
    if (session != null && !session.isClosed) {
      return BazaarSetuApp(merchant: session);
    }
    return MaterialApp(
      key: const ValueKey('merchant-sign-in'),
      title: 'BazaarSetu',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      initialRoute: (!language.isLoaded || !language.isLanguageSetupDone)
          ? AppRoutes.languageSelection
          : AppRoutes.home,
      routes: {
        AppRoutes.languageSelection: (_) => const LanguageSelectionScreen(
          isInitialSetup: true,
          showTestEndpoint: false,
        ),
        AppRoutes.home: (_) => Scaffold(
          appBar: AppBar(title: const Text('BazaarSetu')),
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.lock_outline, size: 48),
                  const SizedBox(height: 16),
                  Text(
                    copy.t(
                      'Seller sign in',
                      'विक्रेता साइन इन',
                      'विक्रेता साइन इन',
                    ),
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    copy.t(
                      'Use your registered seller account. The secure browser will open.',
                      'अपना पंजीकृत विक्रेता खाता इस्तेमाल करें। सुरक्षित ब्राउज़र खुलेगा।',
                      'तुमचे नोंदणीकृत विक्रेता खाते वापरा. सुरक्षित ब्राउझर उघडेल.',
                    ),
                    textAlign: TextAlign.center,
                  ),
                  if (widget.config == null || widget.driver == null)
                    Text(
                      copy.t(
                        'Seller service is not configured. Contact the operator.',
                        'विक्रेता सेवा तैयार नहीं है। संचालक से संपर्क करें।',
                        'विक्रेता सेवा तयार नाही. संचालकाशी संपर्क करा.',
                      ),
                    ),
                  if (_failed)
                    Text(
                      copy.t(
                        'Could not verify your seller account. Try again.',
                        'विक्रेता खाते की पुष्टि नहीं हुई। फिर कोशिश करें।',
                        'विक्रेता खात्याची पुष्टी झाली नाही. पुन्हा प्रयत्न करा.',
                      ),
                    ),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed:
                        _busy || widget.config == null || widget.driver == null
                        ? null
                        : _signIn,
                    child: _busy
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(
                            copy.t('Sign in', 'साइन इन करें', 'साइन इन करा'),
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      },
    );
  }
}
