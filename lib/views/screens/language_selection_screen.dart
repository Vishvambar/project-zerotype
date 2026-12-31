import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../config/routes.dart';
import '../../controllers/language_controller.dart';
import '../../services/listing_endpoint.dart';
import '../quick_listing/quick_listing_copy.dart';
import '../quick_listing/quick_listing_screen.dart' show cream, ink, teal;

/// One-tap language selection for the local-first artisan workspace.
class LanguageSelectionScreen extends StatefulWidget {
  const LanguageSelectionScreen({
    super.key,
    this.isInitialSetup = true,
    this.showTestEndpoint = true,
  });

  final bool isInitialSetup;
  final bool showTestEndpoint;

  @override
  State<LanguageSelectionScreen> createState() =>
      _LanguageSelectionScreenState();
}

class _LanguageSelectionScreenState extends State<LanguageSelectionScreen> {
  String? _selected;
  bool _saving = false;
  late final TextEditingController _endpoint;
  String? _endpointError;

  QuickCopy get _copy => QuickCopy(_selected ?? 'en');
  String t(String en, String hi, String mr) => _copy.t(en, hi, mr);

  @override
  void initState() {
    super.initState();
    final settings = context.read<LanguageController>();
    _endpoint = TextEditingController(text: settings.listingEndpoint);
    final current = settings.primaryLanguageCode;
    // New users make an explicit choice. Existing users see their current
    // supported listing language, without changing it until they confirm.
    if (!widget.isInitialSetup && QuickCopy(current).supported) {
      _selected = current;
    }
  }

  @override
  void dispose() {
    _endpoint.dispose();
    super.dispose();
  }

  /// Persist the selected listing language and return to the artisan home.
  Future<void> _confirm() async {
    final selected = _selected;
    if (selected == null || _saving) return;
    try {
      if (widget.showTestEndpoint) normalizeListingEndpoint(_endpoint.text);
    } on FormatException {
      setState(
        () => _endpointError = t(
          'Enter an HTTPS server URL only.',
          'केवल HTTPS सर्वर URL डालें।',
          'फक्त HTTPS सर्व्हर URL टाका.',
        ),
      );
      return;
    }
    final settings = context.read<LanguageController>();
    setState(() => _saving = true);
    try {
      if (widget.showTestEndpoint) {
        await settings.setListingEndpoint(_endpoint.text);
      }
      await settings.setLanguagePreferences(
        mode: LanguageDisplayMode.single,
        primaryCode: selected,
      );
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _endpointError = t(
            'Could not save URL. Try again.',
            'URL नहीं सहेजा गया।',
            'URL जतन झाला नाही.',
          );
        });
      }
      return;
    }
    if (!mounted) return;
    if (widget.isInitialSetup) {
      Navigator.of(context).pushReplacementNamed(AppRoutes.home);
    } else {
      Navigator.of(context).pop();
    }
  }

  Widget _languageCard(String code, String glyph, String native, String name) {
    final selected = code == _selected;
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: selected ? const Color(0xFFE5EEE5) : Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(
            color: selected ? teal : const Color(0xFFE4DFD0),
            width: selected ? 2 : 1,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('language-$code'),
          onTap: _saving ? null : () => setState(() => _selected = code),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Container(
                  width: 48,
                  height: 48,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: selected ? teal : cream,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    glyph,
                    style: TextStyle(
                      color: selected ? Colors.white : teal,
                      fontSize: 24,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        native,
                        style: const TextStyle(
                          fontSize: 21,
                          fontWeight: FontWeight.w700,
                          color: ink,
                        ),
                      ),
                      if (native != name)
                        Text(
                          name,
                          style: const TextStyle(fontSize: 14, color: ink),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(
                  selected
                      ? Icons.check_circle_rounded
                      : Icons.radio_button_unchecked_rounded,
                  color: selected ? teal : const Color(0xFF667773),
                  size: 26,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: cream,
    appBar: AppBar(
      backgroundColor: cream,
      foregroundColor: ink,
      elevation: 0,
      automaticallyImplyLeading: !widget.isInitialSetup,
      title: const Text(
        'BazaarSetu',
        style: TextStyle(fontWeight: FontWeight.w800),
      ),
    ),
    body: SafeArea(
      bottom: false,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 660),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 20),
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  width: 54,
                  height: 54,
                  decoration: BoxDecoration(
                    color: const Color(0xFFE5EEE5),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: const Icon(Icons.language, color: teal, size: 30),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                t(
                  'Choose your language',
                  'अपनी भाषा चुनें',
                  'तुमची भाषा निवडा',
                ),
                style: const TextStyle(
                  fontSize: 29,
                  fontWeight: FontWeight.w800,
                  color: ink,
                  height: 1.15,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _selected == null
                    ? 'अपनी भाषा चुनें • तुमची भाषा निवडा'
                    : t(
                        'Use the listing screens in your language.',
                        'अपनी भाषा में उत्पाद की जानकारी भरें।',
                        'तुमच्या भाषेत उत्पादनाची माहिती भरा.',
                      ),
                style: const TextStyle(fontSize: 15, color: ink, height: 1.4),
              ),
              const SizedBox(height: 22),
              _languageCard('en', 'A', 'English', 'English'),
              const SizedBox(height: 12),
              _languageCard('hi', 'अ', 'हिन्दी', 'Hindi'),
              const SizedBox(height: 12),
              _languageCard('mr', 'म', 'मराठी', 'Marathi'),
              const SizedBox(height: 22),
              if (widget.showTestEndpoint)
                Card(
                  color: Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t(
                            'AI test server (optional)',
                            'AI टेस्ट सर्वर (वैकल्पिक)',
                            'AI चाचणी सर्व्हर (ऐच्छिक)',
                          ),
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 17,
                            color: ink,
                          ),
                        ),
                        const SizedBox(height: 8),
                        TextField(
                          key: const ValueKey('listing-endpoint'),
                          controller: _endpoint,
                          enabled: !_saving,
                          keyboardType: TextInputType.url,
                          autocorrect: false,
                          maxLines: 1,
                          decoration: InputDecoration(
                            labelText: t(
                              'Server URL',
                              'सर्वर URL',
                              'सर्व्हर URL',
                            ),
                            hintText: 'https://your-test-server.example',
                            border: const OutlineInputBorder(),
                            errorText: _endpointError,
                            suffixIcon: IconButton(
                              tooltip: t(
                                'Clear server URL',
                                'URL हटाएँ',
                                'URL काढा',
                              ),
                              onPressed: _saving
                                  ? null
                                  : () {
                                      _endpoint.clear();
                                      setState(() => _endpointError = null);
                                    },
                              icon: const Icon(Icons.clear),
                            ),
                          ),
                          onChanged: (_) {
                            if (_endpointError != null) {
                              setState(() => _endpointError = null);
                            }
                          },
                        ),
                        const SizedBox(height: 8),
                        Text(
                          t(
                            'Paste your trusted testing server URL. Leave blank to work offline. You can change it anytime.',
                            'विश्वसनीय टेस्ट सर्वर का URL डालें। ऑफलाइन उपयोग के लिए खाली छोड़ें।',
                            'विश्वसनीय चाचणी सर्व्हरचा URL टाका. ऑफलाइन वापरासाठी रिकामा ठेवा.',
                          ),
                          style: const TextStyle(fontSize: 13, color: ink),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
    bottomNavigationBar: SafeArea(
      top: false,
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 660),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 10, 18, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                FilledButton(
                  key: const ValueKey('language-confirm'),
                  onPressed: _selected == null || _saving ? null : _confirm,
                  style: FilledButton.styleFrom(
                    backgroundColor: teal,
                    foregroundColor: Colors.white,
                    minimumSize: const Size.fromHeight(56),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(
                        child: Text(
                          _saving
                              ? t('Saving…', 'सहेज रहे हैं…', 'जतन करत आहे…')
                              : t('Continue', 'आगे बढ़ें', 'पुढे जा'),
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      const Icon(Icons.arrow_forward_rounded),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  t(
                    'You can change your language and server URL anytime.',
                    'आप कभी भी अपनी भाषा बदल सकते हैं।',
                    'तुम्ही कधीही भाषा बदलू शकता.',
                  ),
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 13, color: ink),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
