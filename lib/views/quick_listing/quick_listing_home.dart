import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../../config/routes.dart';
import '../../services/commerce_api.dart';
import '../../services/merchant_session.dart';
import '../commerce/commerce_panel.dart';
import '../commerce/support_cases_screen.dart';
import '../commerce/privacy_intake_screen.dart';
import '../../controllers/language_controller.dart';
import '../../controllers/seller_profile_controller.dart';
import '../screens/language_selection_screen.dart';
import 'approved_product_screen.dart';
import 'listing_draft.dart';
import 'listing_store.dart';
import 'quick_listing_copy.dart';
import 'quick_listing_screen.dart';

/// Artisan workspace. Commerce uses a separately authenticated API when supplied.
class QuickListingHome extends StatefulWidget {
  const QuickListingHome({
    super.key,
    this.store,
    this.retrieveLostPhoto,
    this.commerce,
    this.merchant,
  });
  final CommerceApi? commerce;
  final MerchantSession? merchant;
  final ListingStore? store;
  final Future<LostDataResponse> Function()? retrieveLostPhoto;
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
  CommerceApi? get _commerce =>
      widget.merchant?.commerce ??
      (widget.commerce?.sellerScope == _namespace ? widget.commerce : null);

  String t(String en, String hi, String mr) => _copy.t(en, hi, mr);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final language = context.watch<LanguageController>();
    _copy = QuickCopy(language.primaryLanguageCode);
    // This is a local device/profile namespace, not authenticated tenant isolation.
    final profile = context.watch<SellerProfileController?>()?.profile;
    final namespace =
        widget.merchant?.localNamespace ?? profile?.sellerId ?? 'device';
    if (_namespace != namespace || _drafts == null) {
      _namespace = namespace;
      _store = widget.merchant == null || widget.store?.namespace == namespace
          ? widget.store ?? ListingStore(namespace: namespace)
          : ListingStore(namespace: namespace);
      _drafts = _store.load();
      _query = "";
      final store = _store;
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && identical(_store, store)) {
            unawaited(_restoreCapture(store));
          }
        });
      }
    }
  }

  Future<void> _restoreCapture(ListingStore store) async {
    ListingDraft? draft;
    try {
      draft = await store.pendingPhotoDraft();
      if (draft == null) return;
      final recovered =
          await (widget.retrieveLostPhoto?.call() ??
              ImagePicker().retrieveLostData());
      final single = recovered.file;
      final files = recovered.files ?? (single == null ? <XFile>[] : [single]);
      if (files.isEmpty) {
        await store.clearPhotoPick(draft.id);
        if (recovered.exception != null) throw recovered.exception!;
        return;
      }
      await store.finishPhotoPick(draft, files.first);
      if (!mounted || !identical(_store, store)) return;
      _reload();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            t(
              'Camera photo recovered. Check it in your draft.',
              'कैमरे की फोटो वापस मिल गई। ड्राफ्ट में जाँचें।',
              'कॅमेऱ्याचा फोटो परत मिळाला. मसुद्यात तपासा.',
            ),
          ),
        ),
      );
      if (ModalRoute.of(context)?.isCurrent == true) {
        await _open(draft, startAtCapture: true);
      }
    } catch (_) {
      if (draft != null) await store.clearPhotoPick(draft.id);
      if (mounted && identical(_store, store)) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              t(
                'Could not recover the camera photo. Retake or choose from Gallery.',
                'कैमरे की फोटो वापस नहीं मिली। फिर लें या गैलरी से चुनें।',
                'कॅमेऱ्याचा फोटो मिळाला नाही. पुन्हा घ्या किंवा गॅलरीतून निवडा.',
              ),
            ),
          ),
        );
      }
    }
  }

  void _reload() {
    if (mounted) {
      final drafts = _store.load();
      setState(() {
        _drafts = drafts;
      });
    }
  }

  /// Every new session receives its own ID; sample data cannot enter the real draft store.
  Future<void> _open(ListingDraft draft, {bool startAtCapture = false}) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => draft.approved
            ? ApprovedProductScreen(draft: draft, copy: _copy)
            : QuickListingScreen(
                draft: draft,
                store: _store,
                copy: _copy,
                connectedApi: widget.merchant?.listing,
                endpoint: widget.merchant == null
                    ? context.read<LanguageController>().listingEndpoint
                    : "",
                startAtCapture: startAtCapture,
              ),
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
                builder: (_) => LanguageSelectionScreen(
                  isInitialSetup: false,
                  showTestEndpoint: widget.merchant == null,
                ),
              ),
            ),
          ),
          if (_commerce != null)
            IconButton(
              tooltip: t('Support tickets', 'सहायता टिकट', 'सहाय्य विनंत्या'),
              icon: const Icon(Icons.support_agent),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      SupportCasesScreen(api: _commerce!, copy: _copy),
                ),
              ),
            ),
          if (_commerce?.supportsPrivacyRequests == true)
            IconButton(
              tooltip: t(
                'Privacy & data',
                'गोपनीयता व डेटा',
                'गोपनीयता व डेटा',
              ),
              icon: const Icon(Icons.privacy_tip_outlined),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      PrivacyIntakeScreen(api: _commerce!, copy: _copy),
                ),
              ),
            ),
          if (widget.merchant != null)
            IconButton(
              tooltip: t('Sign out', 'साइन आउट', 'साइन आउट'),
              icon: const Icon(Icons.logout),
              onPressed: () async {
                final confirm = await showDialog<bool>(
                  context: context,
                  builder: (context) => AlertDialog(
                    title: Text(
                      t('Sign out?', 'साइन आउट करें?', 'साइन आउट करायचे?'),
                    ),
                    content: Text(
                      t(
                        'Your saved drafts stay in this account on this device.',
                        'सहेजे ड्राफ्ट इस डिवाइस पर इसी खाते में रहेंगे।',
                        'जतन केलेले मसुदे या डिव्हाइसवर याच खात्यात राहतील.',
                      ),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: Text(t('Cancel', 'रद्द करें', 'रद्द करा')),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: Text(t('Sign out', 'साइन आउट', 'साइन आउट')),
                      ),
                    ],
                  ),
                );
                if (mounted && confirm == true) widget.merchant!.close();
              },
            ),
          if (widget.merchant == null)
            IconButton(
              tooltip: t('Profile', 'प्रोफ़ाइल', 'प्रोफाइल'),
              icon: const Icon(Icons.account_circle_outlined),
              onPressed: () =>
                  Navigator.of(context).pushNamed(AppRoutes.sellerProfile),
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
                    if (_tab == 1 && _commerce != null)
                      CommercePanel(
                        key: ValueKey((widget.commerce, CommerceTab.catalogue)),
                        api: _commerce!,
                        copy: _copy,
                        tab: CommerceTab.catalogue,
                        localDrafts: drafts,
                      ),
                    if (_tab == 2 && _commerce != null)
                      CommercePanel(
                        key: ValueKey((widget.commerce, CommerceTab.orders)),
                        api: _commerce!,
                        copy: _copy,
                        tab: CommerceTab.orders,
                      ),
                    if (_tab == 3 && _commerce != null)
                      CommercePanel(
                        key: ValueKey((widget.commerce, CommerceTab.earnings)),
                        api: _commerce!,
                        copy: _copy,
                        tab: CommerceTab.earnings,
                      ),

                    if (_tab == 2 && _commerce == null)
                      _unavailable(
                        Icons.receipt_long_outlined,
                        t('Orders', 'ऑर्डर', 'ऑर्डर'),
                        t(
                          'Live orders are not connected to this preview. No order status has been invented.',
                          'इस संस्करण में लाइव ऑर्डर नहीं जुड़े हैं।',
                          'या आवृत्तीत लाइव्ह ऑर्डर जोडलेल्या नाहीत.',
                        ),
                      ),
                    if (_tab == 3 && _commerce == null)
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
              'Photo → story → review → confirm',
              'फोटो → अपनी बात → जाँच → पुष्टि',
              'फोटो → कथा → तपासणी → पुष्टी',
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
      _commerce == null
          ? t(
              'Local frontend preview • no live marketplace activity',
              'स्थानीय संस्करण • कोई लाइव बाज़ार गतिविधि नहीं',
              'स्थानिक आवृत्ती • लाइव्ह बाजार व्यवहार नाही',
            )
          : t(
              'Commerce enabled · publication and orders follow partner confirmation.',
              'व्यापार उपलब्ध है · प्रकाशन और ऑर्डर साथी की पुष्टि पर निर्भर हैं।',
              'व्यापार उपलब्ध आहे · प्रकाशन व ऑर्डर भागीदाराच्या पुष्टीवर अवलंबून.',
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

  Future<void> _discardDraft(ListingDraft draft) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          t(
            'Discard local draft?',
            'स्थानीय ड्राफ्ट हटाएँ?',
            'स्थानिक मसुदा काढायचा?',
          ),
        ),
        content: Text(
          t(
            'Remove this draft and its new app-owned media from this device. Server copies, older files and gallery originals are not erased.',
            'इस डिवाइस से ड्राफ्ट और नई ऐप कॉपी हटाएँ। सर्वर कॉपी, पुरानी फ़ाइलें और गैलरी की मूल फोटो नहीं हटेंगी।',
            'या डिव्हाइसवरील मसुदा व नवीन अॅप कॉपी काढा. सर्व्हर कॉपी, जुन्या फाईल्स व गॅलरीतील मूळ फोटो काढले जाणार नाहीत.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t('Cancel', 'रद्द करें', 'रद्द करा')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(t('Discard draft', 'ड्राफ्ट हटाएँ', 'मसुदा काढा')),
          ),
        ],
      ),
    );
    if (!mounted || confirm != true) return;
    final store = _store;
    String message;
    try {
      final clean = await store.discardLocalDraft(draft.id, draft.revision);
      message = clean
          ? t(
              'Local draft removed.',
              'स्थानीय ड्राफ्ट हट गया।',
              'स्थानिक मसुदा काढला.',
            )
          : t(
              'Draft removed; older or unconfirmed local files may remain.',
              'ड्राफ्ट हट गया; पुरानी या अपुष्ट फ़ाइलें रह सकती हैं।',
              'मसुदा काढला; जुन्या किंवा अपुष्ट फाईल्स राहू शकतात.',
            );
    } catch (_) {
      message = t(
        'Could not confirm local removal. Refresh and check.',
        'हटाने की पुष्टि नहीं हुई। ताज़ा कर जाँचें।',
        'काढण्याची पुष्टी झाली नाही. ताजे करून तपासा.',
      );
    }
    if (!mounted || !identical(store, _store)) return;
    _reload();
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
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
      trailing:
          widget.merchant != null &&
              !draft.approved &&
              draft.connectedSessionId == null &&
              draft.connectedReceipt == null
          ? IconButton(
              tooltip: t(
                'Discard local draft',
                'स्थानीय ड्राफ्ट हटाएँ',
                'स्थानिक मसुदा काढा',
              ),
              icon: const Icon(Icons.delete_outline),
              onPressed: () => _discardDraft(draft),
            )
          : const Icon(Icons.chevron_right),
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
      ],
    ),
  );
}
