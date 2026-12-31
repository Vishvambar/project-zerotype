import 'package:flutter/material.dart';

import '../../services/commerce_api.dart';
import '../quick_listing/quick_listing_copy.dart';
import '../quick_listing/quick_listing_screen.dart' show cream, ink, teal;

/// A seller can stop further AI processing for an already consented intake.
/// A pause is not confirmation of physical erasure or processor cancellation.
class PrivacyIntakeScreen extends StatefulWidget {
  const PrivacyIntakeScreen({super.key, required this.api, required this.copy});

  final CommerceApi api;
  final QuickCopy copy;

  @override
  State<PrivacyIntakeScreen> createState() => _PrivacyIntakeScreenState();
}

class _PrivacyIntakeScreenState extends State<PrivacyIntakeScreen> {
  late Future<List<Map<String, dynamic>>> _rows;
  bool _busy = false;
  String? _message;

  String t(String en, String hi, String mr) => widget.copy.t(en, hi, mr);

  @override
  void initState() {
    super.initState();
    _rows = widget.api.privacyIntakes();
  }

  void _refresh() => setState(() => _rows = widget.api.privacyIntakes());

  Future<void> _withdraw(String session) async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          t(
            'Withdraw AI consent?',
            'AI की सहमति वापस लें?',
            'AI संमती मागे घ्यायची?',
          ),
        ),
        content: Text(
          t(
            'New AI processing for this listing will be blocked. Work already running may need operator follow-up. Saved products and order records stay unchanged. Evidence deletion is not yet confirmed.',
            'इस लिस्टिंग की नई AI प्रक्रिया रोकी जाएगी। चल रहे काम के लिए सहायता आवश्यक हो सकती है। सहेजे गए उत्पाद और ऑर्डर नहीं बदलेंगे। डेटा मिटाने की पुष्टि अभी नहीं हुई है।',
            'या लिस्टिंगची नवीन AI प्रक्रिया थांबवली जाईल. चालू कामासाठी ऑपरेटरची मदत लागू शकते. जतन केलेले उत्पादन व ऑर्डर बदलणार नाहीत. पुरावे हटवल्याची अजून पुष्टी नाही.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t('Keep consent', 'सहमति रखें', 'संमती ठेवा')),
          ),
          FilledButton(
            key: const ValueKey('confirm-privacy-withdrawal'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(t('Withdraw', 'वापस लें', 'मागे घ्या')),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await widget.api.withdrawAiConsent(session);
      if (mounted) {
        setState(() {
          _message = t(
            'Request recorded. New AI requests are blocked; evidence deletion is pending review.',
            'अनुरोध दर्ज है। नई AI प्रक्रिया रुकी है; डेटा हटाने की समीक्षा बाकी है।',
            'विनंती नोंदवली. नवीन AI प्रक्रिया थांबली आहे; पुरावे हटवण्याची तपासणी बाकी आहे.',
          );
          _rows = widget.api.privacyIntakes();
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _message = t(
            'Could not confirm the request. Refresh before retrying.',
            'अनुरोध की पुष्टि नहीं हुई। फिर प्रयास से पहले स्थिति देखें।',
            'विनंतीची पुष्टी झाली नाही. पुन्हा प्रयत्नापूर्वी स्थिती तपासा.',
          );
          _rows = widget.api.privacyIntakes();
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: cream,
    appBar: AppBar(
      backgroundColor: cream,
      foregroundColor: ink,
      title: Text(t('Privacy & data', 'गोपनीयता व डेटा', 'गोपनीयता व डेटा')),
      actions: [
        IconButton(
          tooltip: t('Refresh', 'फिर देखें', 'पुन्हा पहा'),
          onPressed: _busy ? null : _refresh,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: SafeArea(
      child: FutureBuilder<List<Map<String, dynamic>>>(
        future: _rows,
        builder: (context, snapshot) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              t(
                'Manage consent for photos, voice and story used by AI. This does not cancel orders or unpublish a product.',
                'AI में इस्तेमाल फोटो, आवाज़ और कहानी की सहमति संभालें। इससे ऑर्डर रद्द या उत्पाद हटाया नहीं जाता।',
                'AI साठी वापरलेले फोटो, आवाज व कथेसाठी संमती व्यवस्थापित करा. यामुळे ऑर्डर रद्द किंवा उत्पादन अप्रकाशित होत नाही.',
              ),
            ),
            const SizedBox(height: 12),
            if (_message != null) Text(_message!),
            if (snapshot.connectionState == ConnectionState.waiting)
              const Center(child: CircularProgressIndicator()),
            if (snapshot.hasError)
              TextButton(
                onPressed: _busy ? null : _refresh,
                child: Text(
                  t('Try again', 'फिर प्रयास करें', 'पुन्हा प्रयत्न करा'),
                ),
              ),
            if (snapshot.hasData && snapshot.data!.isEmpty)
              Text(
                t(
                  'No AI intake consent records yet.',
                  'अभी कोई AI सहमति रिकॉर्ड नहीं है।',
                  'अजून AI संमतीची नोंद नाही.',
                ),
              ),
            for (final row in snapshot.data ?? <Map<String, dynamic>>[])
              _card(row),
          ],
        ),
      ),
    ),
  );

  Widget _card(Map<String, dynamic> row) {
    final session = row['session_id'] as String;
    final paused = row['status'] == 'PAUSED_PENDING_REVIEW';
    final product = row['product_name'];
    final label = t('Listing session', 'लिस्टिंग सत्र', 'लिस्टिंग सत्र');
    final sessionLabel = t('Session ID', 'सत्र ID', 'सत्र ID');
    final requestLabel = t('Request ID', 'अनुरोध ID', 'विनंती ID');
    final requestId = row['request_id'];
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      color: Colors.white,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              product is String && product.isNotEmpty
                  ? product
                  : '$label ${session.substring(0, 8)}',
              style: const TextStyle(fontWeight: FontWeight.w700, color: ink),
            ),
            Text('$sessionLabel: $session'),
            Text(
              paused
                  ? t(
                      'New AI processing paused · deletion review pending',
                      'नई AI प्रक्रिया रुकी · हटाने की समीक्षा बाकी',
                      'नवीन AI प्रक्रिया थांबली · हटवण्याची तपासणी बाकी',
                    )
                  : t('Consent active', 'सहमति सक्रिय', 'संमती सक्रिय'),
              style: const TextStyle(color: teal),
            ),
            if (paused)
              SelectableText('$requestLabel: $requestId')
            else
              OutlinedButton(
                key: ValueKey('withdraw-$session'),
                onPressed: _busy ? null : () => _withdraw(session),
                child: Text(
                  t(
                    'Withdraw AI consent',
                    'AI सहमति वापस लें',
                    'AI संमती मागे घ्या',
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
