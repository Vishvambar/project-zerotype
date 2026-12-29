import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../config/routes.dart';
import '../../controllers/language_controller.dart';
import '../../controllers/seller_profile_controller.dart';
import '../screens/language_selection_screen.dart';
import 'listing_draft.dart';
import 'listing_store.dart';
import 'quick_listing_copy.dart';
import 'quick_listing_screen.dart';

/// Local-first artisan workspace. Live operations remain in the existing app.
class QuickListingHome extends StatefulWidget {
  const QuickListingHome({super.key, this.store});
  final ListingStore? store;
  @override
  State<QuickListingHome> createState() => _QuickListingHomeState();
}

class _QuickListingHomeState extends State<QuickListingHome> {
  int _tab = 0;
  String _query = '';
  late ListingStore _store;
  Future<List<ListingDraft>>? _drafts;
  String? _namespace;
  var _copy = const QuickCopy('en');
  String t(String en, String hi, String mr) => _copy.t(en, hi, mr);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final language = context.watch<LanguageController>();
    _copy = QuickCopy(language.primaryLanguageCode);
    // This is a local device/profile namespace, not authenticated tenant isolation.
    final profile = context.watch<SellerProfileController?>()?.profile;
    final namespace = profile?.sellerId ?? 'device';
    if (_namespace != namespace || _drafts == null) {
      _namespace = namespace;
      _store = widget.store ?? ListingStore(namespace: namespace);
      _drafts = _store.load();
    }
  }

  void _reload() {
    if (mounted) setState(() => _drafts = _store.load());
  }

  /// Every new session receives its own ID; sample data cannot enter the real draft store.
  Future<void> _open(ListingDraft draft) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            QuickListingScreen(draft: draft, store: _store, copy: _copy),
      ),
    );
    _reload();
  }

  Future<void> _example({bool conflict = false}) async {
    final demo = ListingDraft(demo: true)
      ..name = t(
        'Sample clay lamp',
        'नमूना मिट्टी का दीपक',
        'नमुना मातीचा दिवा',
      )
      ..material = t('Clay (example)', 'मिट्टी (उदाहरण)', 'माती (उदाहरण)')
      ..price = '80'
      ..cost = '50'
      ..stock = '5';
    if (conflict) {
      demo.material = '';
      demo.materialCandidates.addAll([
        t('Clay', 'मिट्टी', 'माती'),
        t('Plaster', 'प्लास्टर', 'प्लास्टर'),
      ]);
    }
    await _open(demo);
  }

  void _help() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: cream,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  t('How it works', 'कैसे काम करता है', 'कसे काम करते'),
                  style: const TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                    color: ink,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  t(
                    '1. Take a photo and optionally record your voice.\n2. Check the details, enter your price and quantity.\n3. Confirm and save the local draft.',
                    '1. फोटो लें और चाहें तो आवाज़ रिकॉर्ड करें।\n2. जानकारी, कीमत और मात्रा जाँचें।\n3. पुष्टि करके सहेजें।',
                    '1. फोटो घ्या आणि हवे असल्यास आवाज रेकॉर्ड करा.\n2. माहिती, किंमत व संख्या तपासा.\n3. पुष्टी करून जतन करा.',
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  t(
                    'This preview does not call AI, submit to ONDC, calculate fees, or transfer money. Drafts stay on this device.',
                    'यह संस्करण AI, ONDC या भुगतान से जुड़ा नहीं है। ड्राफ्ट इस डिवाइस पर रहते हैं।',
                    'ही आवृत्ती AI, ONDC किंवा पेमेंटशी जोडलेली नाही. मसुदे या डिव्हाइसवर राहतात.',
                  ),
                ),
                const SizedBox(height: 14),
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.pop(context);
                    Navigator.of(this.context)
                        .pushNamed(AppRoutes.legacyExplore);
                  },
                  icon: const Icon(Icons.inventory_2_outlined),
                  label: Text(
                    t(
                      'Open existing catalogue (legacy)',
                      'पुरानी कैटलॉग खोलें',
                      'जुना कॅटलॉग उघडा',
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(t('Close', 'बंद करें', 'बंद करा')),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final labels = [
      t('Home', 'होम', 'मुख्य'),
      t('Products', 'उत्पाद', 'उत्पादने'),
      t('Orders', 'ऑर्डर', 'ऑर्डर'),
      t('Earnings', 'कमाई', 'कमाई'),
    ];
    return Scaffold(
      backgroundColor: cream,
      appBar: AppBar(
        backgroundColor: cream,
        foregroundColor: ink,
        elevation: 0,
        title: const Text(
          'BazaarSetu',
          style: TextStyle(fontWeight: FontWeight.w800),
        ),
        actions: [
          IconButton(
            tooltip: t('Language', 'भाषा', 'भाषा'),
            icon: const Icon(Icons.language),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) =>
                    const LanguageSelectionScreen(isInitialSetup: false),
              ),
            ),
          ),
          IconButton(
            tooltip: t('Profile', 'प्रोफ़ाइल', 'प्रोफाइल'),
            icon: const Icon(Icons.account_circle_outlined),
            onPressed: () =>
                Navigator.of(context).pushNamed(AppRoutes.sellerProfile),
          ),
          IconButton(
            tooltip: t('Help', 'मदद', 'मदत'),
            icon: const Icon(Icons.help_outline),
            onPressed: _help,
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 660),
            child: FutureBuilder<List<ListingDraft>>(
              future: _drafts,
              builder: (context, snapshot) {
                final drafts = snapshot.data ?? [];
                return ListView(
                  padding: const EdgeInsets.all(18),
                  children: [
                    if (!_copy.supported)
                      const Text(
                        'Quick listing is currently available in English, Hindi and Marathi. Other selected languages use English in this preview.',
                      ),
                    if (_tab == 0) ..._home(drafts),
                    if (_tab == 1) ..._products(drafts),
                    if (_tab == 2)
                      _unavailable(
                        Icons.receipt_long_outlined,
                        t('Orders', 'ऑर्डर', 'ऑर्डर'),
                        t(
                          'Live orders are not connected to this preview. No order status has been invented.',
                          'इस संस्करण में लाइव ऑर्डर नहीं जुड़े हैं।',
                          'या आवृत्तीत लाइव्ह ऑर्डर जोडलेल्या नाहीत.',
                        ),
                      ),
                    if (_tab == 3)
                      _unavailable(
                        Icons.account_balance_wallet_outlined,
                        t('Earnings', 'कमाई', 'कमाई'),
                        t(
                          'Verified payments, fees and settlements will appear after backend integration.',
                          'सत्यापित भुगतान और शुल्क जुड़ने के बाद दिखेंगे।',
                          'सत्यापित पेमेंट व शुल्क जोडल्यावर दिसतील.',
                        ),
                      ),
                    if (snapshot.connectionState == ConnectionState.waiting)
                      const Center(
                        child: Padding(
                          padding: EdgeInsets.all(16),
                          child: CircularProgressIndicator(),
                        ),
                      ),
                    if (snapshot.hasError)
                      TextButton.icon(
                        onPressed: _reload,
                        icon: const Icon(Icons.refresh),
                        label: Text(
                          t(
                            'Could not load saved drafts. Retry.',
                            'ड्राफ्ट नहीं मिले। फिर कोशिश करें।',
                            'मसुदे मिळाले नाहीत. पुन्हा प्रयत्न करा.',
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        backgroundColor: Colors.white,
        indicatorColor: const Color(0xFFDDE9DD),
        labelBehavior: NavigationDestinationLabelBehavior.onlyShowSelected,
        onDestinationSelected: (index) => setState(() => _tab = index),
        destinations: [
          NavigationDestination(
            icon: const Icon(Icons.home_outlined),
            label: labels[0],
          ),
          NavigationDestination(
            icon: const Icon(Icons.inventory_2_outlined),
            label: labels[1],
          ),
          NavigationDestination(
            icon: const Icon(Icons.receipt_long_outlined),
            label: labels[2],
          ),
          NavigationDestination(
            icon: const Icon(Icons.account_balance_wallet_outlined),
            label: labels[3],
          ),
        ],
      ),
    );
  }

  Widget _header(String title, String detail) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        title,
        style: const TextStyle(
          fontSize: 29,
          fontWeight: FontWeight.w800,
          color: ink,
          height: 1.15,
        ),
      ),
      const SizedBox(height: 7),
      Text(detail, style: const TextStyle(fontSize: 15, color: ink)),
    ],
  );

  List<Widget> _home(List<ListingDraft> drafts) => [
    _header(
      t('Karigar Hub', 'कारीगर केंद्र', 'कारागीर केंद्र'),
      t(
        'Your work. Your price. Your choice.',
        'आपका काम। आपकी कीमत। आपकी पसंद।',
        'तुमचे काम. तुमची किंमत. तुमची निवड.',
      ),
    ),
    const SizedBox(height: 18),
    Container(
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: teal,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.add_a_photo_outlined, color: Colors.white, size: 42),
          const SizedBox(height: 14),
          Text(
            t('Add a new product', 'नया उत्पाद जोड़ें', 'नवीन उत्पादन जोडा'),
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.bold,
              fontSize: 24,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            t(
              'Photo → review → confirm',
              'फोटो → जाँच → पुष्टि',
              'फोटो → तपासणी → पुष्टी',
            ),
            style: const TextStyle(color: Colors.white),
          ),
          const SizedBox(height: 18),
          SizedBox(
            width: double.infinity,
            height: 56,
            child: FilledButton.icon(
              onPressed: () => _open(ListingDraft()),
              style: FilledButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: teal,
              ),
              icon: const Icon(Icons.camera_alt_outlined),
              label: Text(t('Start listing', 'शुरू करें', 'सुरू करा')),
            ),
          ),
        ],
      ),
    ),
    const SizedBox(height: 18),
    Text(
      t(
        'Saved on this device',
        'इस डिवाइस पर सहेजे गए',
        'या डिव्हाइसवर जतन केलेले',
      ),
      style: const TextStyle(
        fontSize: 20,
        fontWeight: FontWeight.bold,
        color: ink,
      ),
    ),
    const SizedBox(height: 10),
    if (drafts.isEmpty)
      Text(
        t(
          'No saved drafts yet.',
          'अभी कोई ड्राफ्ट नहीं है।',
          'अजून मसुदा नाही.',
        ),
      )
    else
      ...drafts.take(3).map(_draftTile),
    if (drafts.length > 3)
      TextButton(
        onPressed: () => setState(() => _tab = 1),
        child: Text(
          t('See all products', 'सभी उत्पाद देखें', 'सर्व उत्पादने पहा'),
        ),
      ),
    const SizedBox(height: 16),
    OutlinedButton.icon(
      onPressed: () => _example(),
      icon: const Icon(Icons.lightbulb_outline),
      label: Text(
        t('Try a sample first', 'पहले उदाहरण देखें', 'आधी नमुना वापरा'),
      ),
      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
    ),
    TextButton(
      onPressed: () => _example(conflict: true),
      child: Text(
        t(
          'Try a sample with a question',
          'एक सवाल का उदाहरण देखें',
          'प्रश्न असलेला नमुना वापरा',
        ),
      ),
    ),
    const SizedBox(height: 8),
    Text(
      t(
        'Local frontend preview • no live marketplace activity',
        'स्थानीय संस्करण • कोई लाइव बाज़ार गतिविधि नहीं',
        'स्थानिक आवृत्ती • लाइव्ह बाजार व्यवहार नाही',
      ),
      textAlign: TextAlign.center,
      style: const TextStyle(color: ink),
    ),
  ];

  List<Widget> _products(List<ListingDraft> drafts) {
    final filtered = drafts
        .where(
          (draft) => draft.name.toLowerCase().contains(_query.toLowerCase()),
        )
        .toList();
    return [
      _header(
        t('My products', 'मेरे उत्पाद', 'माझी उत्पादने'),
        t(
          'Your local drafts and approved snapshots.',
          'आपके स्थानीय ड्राफ्ट और पुष्टि।',
          'तुमचे स्थानिक मसुदे आणि पुष्टी.',
        ),
      ),
      const SizedBox(height: 14),
      TextField(
        onChanged: (query) => setState(() => _query = query),
        decoration: InputDecoration(
          prefixIcon: const Icon(Icons.search),
          border: const OutlineInputBorder(),
          labelText: t('Search products', 'उत्पाद खोजें', 'उत्पादने शोधा'),
        ),
      ),
      const SizedBox(height: 12),
      FilledButton.icon(
        style: FilledButton.styleFrom(
          backgroundColor: teal,
          minimumSize: const Size.fromHeight(52),
        ),
        onPressed: () => _open(ListingDraft()),
        icon: const Icon(Icons.add),
        label: Text(t('Add product', 'उत्पाद जोड़ें', 'उत्पादन जोडा')),
      ),
      const SizedBox(height: 14),
      if (filtered.isEmpty)
        Text(
          t(
            'No matching local products.',
            'कोई स्थानीय उत्पाद नहीं मिला।',
            'जुळणारे स्थानिक उत्पादन नाही.',
          ),
        ),
      ...filtered.map(_draftTile),
    ];
  }

  Widget _draftTile(ListingDraft draft) => Card(
    color: Colors.white,
    elevation: 0,
    margin: const EdgeInsets.only(bottom: 10),
    child: ListTile(
      contentPadding: const EdgeInsets.all(10),
      leading: SizedBox.square(
        dimension: 52,
        child: draft.photos.isEmpty
            ? const Icon(Icons.inventory_2_outlined, color: teal)
            : ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.memory(
                  draft.photos.first.bytes,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) =>
                      const Icon(Icons.broken_image_outlined),
                ),
              ),
      ),
      title: Text(
        draft.name.trim().isEmpty
            ? t('Untitled product', 'बिना नाम का उत्पाद', 'नाव नसलेले उत्पादन')
            : draft.name,
        style: const TextStyle(fontWeight: FontWeight.bold, color: ink),
      ),
      subtitle: Text(
        draft.approved
            ? t(
                'Approved locally · Not submitted',
                'स्थानीय पुष्टि · नहीं भेजा',
                'स्थानिक पुष्टी · पाठवले नाही',
              )
            : t('Draft · Continue', 'ड्राफ्ट · आगे बढ़ें', 'मसुदा · पुढे जा'),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _open(draft),
    ),
  );

  Widget _unavailable(IconData icon, String title, String detail) => Container(
    padding: const EdgeInsets.all(24),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(24),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 46, color: teal),
        const SizedBox(height: 14),
        _header(title, detail),
        const SizedBox(height: 14),
        OutlinedButton(
          onPressed: _help,
          child: Text(
            t(
              'About this preview',
              'इस संस्करण के बारे में',
              'या आवृत्तीबद्दल',
            ),
          ),
        ),
      ],
    ),
  );
}
