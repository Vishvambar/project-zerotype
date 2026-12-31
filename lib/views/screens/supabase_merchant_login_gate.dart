import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../app.dart';
import '../../config/routes.dart';
import '../../config/theme.dart';
import '../../controllers/language_controller.dart';
import '../../services/merchant_oauth.dart';
import '../../services/merchant_session.dart';
import '../../services/supabase_merchant_auth.dart';
import '../quick_listing/quick_listing_copy.dart';
import 'language_selection_screen.dart';

typedef SupabaseDriverFactory = SupabasePasswordDriver Function(
  SupabaseMerchantConfig config,
  Future<SellerLoginInput?> Function() input,
);
typedef ConnectSupabaseMerchant = Future<MerchantSession> Function(
  SupabaseMerchantConfig config,
  Future<String?> Function() accessTokenProvider,
);

/// The staging Supabase sign-in flow never falls back to the unverified pilot.
/// An Auth token alone cannot unlock the workspace: /me must verify scope.
class SupabaseMerchantLoginGate extends StatefulWidget {
  const SupabaseMerchantLoginGate({
    super.key,
    required this.config,
    this.driverFactory,
    this.connect,
  });
  final SupabaseMerchantConfig? config;
  final SupabaseDriverFactory? driverFactory;
  final ConnectSupabaseMerchant? connect;

  @override
  State<SupabaseMerchantLoginGate> createState() =>
      _SupabaseMerchantLoginGateState();
}

class _SupabaseMerchantLoginGateState extends State<SupabaseMerchantLoginGate> {
  final _email = TextEditingController();
  final _password = TextEditingController();
  MerchantTokenSession? _tokens;
  SupabasePasswordDriver? _driver;
  MerchantSession? _session;
  bool _busy = false, _failed = false;

  Future<void> _signIn() async {
    final config = widget.config;
    if (_busy ||
        config == null ||
        _email.text.trim().isEmpty ||
        _password.text.isEmpty) {
      return;
    }
    setState(() {
      _busy = true;
      _failed = false;
    });
    final make = widget.driverFactory ?? SupabasePasswordDriver.new;
    final driver = make(config, () async {
      if (!mounted) return null;
      final entered = (email: _email.text, password: _password.text);
      _password.clear();
      return entered;
    });
    final tokens = MerchantTokenSession(driver);
    _driver = driver;
    _tokens = tokens;
    try {
      if (!await tokens.signIn()) {
        tokens.close();
        driver.dispose();
        if (mounted) setState(() => _failed = true);
        return;
      }
      final connector =
          widget.connect ??
          (config, provider) => MerchantSession.connect(
            config.merchantOrigin,
            accessTokenProvider: provider,
            publishableKey: config.publishableKey,
          );
      final session = await connector(config, tokens.accessToken);
      if (!mounted || !identical(_tokens, tokens)) {
        session.dispose();
        unawaited(
          tokens.signOut(driver.signOutToken).whenComplete(driver.dispose),
        );
        return;
      }
      session.addListener(_sessionChanged);
      setState(() => _session = session);
    } catch (_) {
      unawaited(
        tokens.signOut(driver.signOutToken).whenComplete(driver.dispose),
      );
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) {
        _password.clear();
        setState(() => _busy = false);
      }
    }
  }

  void _sessionChanged() {
    final old = _session;
    if (old == null || !old.isClosed) return;
    old.removeListener(_sessionChanged);
    final t = _tokens, d = _driver;
    _tokens = null;
    _driver = null;
    _email.clear();
    _password.clear();
    if (t != null && d != null) {
      // Clear locally first; provider revocation is best-effort.
      unawaited(t.signOut(d.signOutToken).whenComplete(d.dispose));
    } else {
      t?.close();
      d?.dispose();
    }
    if (mounted) setState(() => _session = null);
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
  }

  @override
  void dispose() {
    final session = _session;
    session?.removeListener(_sessionChanged);
    session?.dispose();
    _tokens?.close();
    _driver?.dispose();
    _email.dispose();
    _password.dispose();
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
    final configured = widget.config != null;
    return MaterialApp(
      key: const ValueKey('supabase-merchant-sign-in'),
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
          body: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Icon(Icons.lock_outline, size: 48),
                      const SizedBox(height: 16),
                      Text(
                        copy.t(
                          'Seller sign in',
                          'विक्रेता साइन इन',
                          'विक्रेता साइन इन',
                        ),
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        copy.t(
                          'Use your registered seller account. New accounts are enrolled by the operator.',
                          'अपना पंजीकृत विक्रेता खाता इस्तेमाल करें। नया खाता संचालक द्वारा दर्ज किया जाएगा।',
                          'तुमचे नोंदणीकृत विक्रेता खाते वापरा. नवीन खाते संचालक नोंदवतील.',
                        ),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 20),
                      if (configured) ...[
                        TextField(
                          key: const ValueKey('supabase-email'),
                          controller: _email,
                          enabled: !_busy,
                          keyboardType: TextInputType.emailAddress,
                          textInputAction: TextInputAction.next,
                          autocorrect: false,
                          enableSuggestions: false,
                          autofillHints: const [AutofillHints.username],
                          decoration: InputDecoration(
                            labelText: copy.t('Email', 'ईमेल', 'ईमेल'),
                            prefixIcon: const Icon(Icons.mail_outline),
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          key: const ValueKey('supabase-password'),
                          controller: _password,
                          enabled: !_busy,
                          obscureText: true,
                          autocorrect: false,
                          enableSuggestions: false,
                          textInputAction: TextInputAction.go,
                          autofillHints: const [AutofillHints.password],
                          onSubmitted: (_) => _signIn(),
                          decoration: InputDecoration(
                            labelText: copy.t('Password', 'पासवर्ड', 'पासवर्ड'),
                            prefixIcon: const Icon(Icons.key_outlined),
                          ),
                        ),
                      ] else
                        Text(
                          copy.t(
                            'Seller service is not configured. Contact the operator.',
                            'विक्रेता सेवा तैयार नहीं है। संचालक से संपर्क करें।',
                            'विक्रेता सेवा तयार नाही. संचालकाशी संपर्क करा.',
                          ),
                          textAlign: TextAlign.center,
                        ),
                      if (_failed) ...[
                        const SizedBox(height: 12),
                        Text(
                          copy.t(
                            'Could not verify your seller account. Check your credentials or contact the operator.',
                            'विक्रेता खाते की पुष्टि नहीं हुई। जानकारी जाँचें या संचालक से संपर्क करें।',
                            'विक्रेता खात्याची पुष्टी झाली नाही. माहिती तपासा किंवा संचालकाशी संपर्क करा.',
                          ),
                          textAlign: TextAlign.center,
                        ),
                      ],
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: configured && !_busy ? _signIn : null,
                        child: _busy
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : Text(
                                copy.t(
                                  'Sign in',
                                  'साइन इन करें',
                                  'साइन इन करा',
                                ),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      },
    );
  }
}
