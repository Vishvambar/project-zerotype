import 'package:flutter/material.dart';

import '../../services/commerce_api.dart';
import 'return_cases_screen.dart';
import 'support_cases_screen.dart';
import 'statement_history_screen.dart';
import 'item_cancellation_screen.dart';
import '../quick_listing/listing_draft.dart';
import '../quick_listing/quick_listing_copy.dart';
import '../quick_listing/quick_listing_screen.dart' show ink, teal;

enum CommerceTab { catalogue, orders, earnings }

/// Connected workspace backed by the commerce API. No sample orders or earnings
/// masquerade as real data, and no network request is made without a seller client.
class CommercePanel extends StatefulWidget {
  const CommercePanel({
    super.key,
    required this.api,
    required this.copy,
    required this.tab,
    this.localDrafts = const [],
  });
  final CommerceApi api;
  final QuickCopy copy;
  final CommerceTab tab;
  final List<ListingDraft> localDrafts;

  @override
  State<CommercePanel> createState() => _CommercePanelState();
}

class _CommercePanelState extends State<CommercePanel> {
  late Future<List<Map<String, dynamic>>> _rows;
  Future<Map<String, dynamic>>? _operations;
  bool _busy = false;
  String? _message;
  Map<String, String> _names = {};

  String t(String en, String hi, String mr) => widget.copy.t(en, hi, mr);

  @override
  void initState() {
    super.initState();
    _rows = _load();
  }

  @override
  void didUpdateWidget(covariant CommercePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.tab != oldWidget.tab || widget.api != oldWidget.api) {
      _message = null;
      _operations = null;
      _rows = _load();
    }
  }

  Future<List<Map<String, dynamic>>> _load() async {
    final api = widget.api;
    final tab = widget.tab;
    if (tab == CommerceTab.orders) {
      // Product titles aid seller comprehension, but a catalogue fetch failure
      // must not prevent an authoritative order from being shown.
      final orders = await api.orders();
      try {
        final products = await api.products();
        if (mounted && widget.api == api && widget.tab == tab) {
          _names = {
            for (final p in products)
              if (p['catalog_id'] is String && p['name'] is String)
                p['catalog_id'] as String: p['name'] as String,
          };
        }
      } catch (_) {
        if (mounted && widget.api == api && widget.tab == tab) _names = {};
      }
      return orders;
    }
    return tab == CommerceTab.catalogue ? api.products() : api.earnings();
  }

  void _refresh() => setState(() {
    _operations = null;
    _rows = _load();
  });

  Future<void> _mutate(Future<Object?> Function() operation) async {
    if (_busy) return;
    final api = widget.api;
    setState(() {
      _busy = true;
      _message = null;
      _operations = null;
    });
    try {
      await operation();
      if (mounted && widget.api == api) {
        setState(() {
          _message = t(
            'Request recorded. Check the latest status.',
            'अनुरोध दर्ज हुआ। नई स्थिति देखें।',
            'विनंती नोंदवली. नवीन स्थिती पहा.',
          );
          _rows = _load();
        });
      }
    } catch (_) {
      if (mounted && widget.api == api) {
        setState(() {
          _message = t(
            'Could not confirm the change. Refresh before retrying.',
            'बदलाव की पुष्टि नहीं हुई। फिर से पहले स्थिति देखें।',
            'बदलाची पुष्टी झाली नाही. पुन्हा प्रयत्नापूर्वी स्थिती पहा.',
          );
          _rows = _load();
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, String detail) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(detail),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(t('Cancel', 'रद्द करें', 'रद्द करा')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(t('Confirm', 'पुष्टि करें', 'पुष्टी करा')),
            ),
          ],
        ),
      ) ??
      false;

  Future<String?> _input(
    String title, {
    String initial = '',
    bool numeric = false,
    bool decimal = false,
  }) async {
    String value = initial;
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          initialValue: initial,
          onChanged: (v) => value = v,
          keyboardType: decimal
              ? const TextInputType.numberWithOptions(decimal: true)
              : (numeric ? TextInputType.number : TextInputType.text),
          maxLength: decimal ? 12 : (numeric ? 7 : 300),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t('Cancel', 'रद्द करें', 'रद्द करा')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, value.trim()),
            child: Text(t('Confirm', 'पुष्टि करें', 'पुष्टी करा')),
          ),
        ],
      ),
    );
  }

  String _money(Object? value) => value is int
      ? CommerceApi.rupees(value)
      : t('Not reported', 'नहीं बताया गया', 'माहिती नाही');

  String _productStatus(Object? state) => switch (state) {
    'LOCAL_APPROVED' => t(
      'Approved record · not submitted',
      'पुष्ट रिकॉर्ड · नहीं भेजा',
      'पुष्टी नोंद · पाठवले नाही',
    ),
    'SUBMISSION_PENDING' => t(
      'Publication requested',
      'प्रकाशन का अनुरोध',
      'प्रकाशन विनंती',
    ),
    'SUBMISSION_ACCEPTED' => t(
      'Partner accepted · visibility not confirmed',
      'साथी ने स्वीकार किया · दिखाई देने की पुष्टि नहीं',
      'भागीदाराने स्वीकारले · दिसण्याची पुष्टी नाही',
    ),
    'VISIBLE' => t(
      'Visibility confirmed by partner',
      'साथी ने दिखाई देने की पुष्टि की',
      'भागीदाराने दिसण्याची पुष्टी केली',
    ),
    'REJECTED' => t(
      'Partner rejected submission',
      'साथी ने अनुरोध अस्वीकार किया',
      'भागीदाराने विनंती नाकारली',
    ),
    'UNLIST_PENDING' => t(
      'Removal requested',
      'हटाने का अनुरोध',
      'काढण्याची विनंती',
    ),
    'UNLISTED' => t(
      'Removed from marketplace',
      'बाज़ार से हटाया गया',
      'बाजारातून काढले',
    ),
    _ => t('Status unknown', 'स्थिति अज्ञात', 'स्थिती अज्ञात'),
  };

  String _orderStatus(Object? state) => switch (state) {
    'RESERVED' => t(
      'New order · stock reserved',
      'नया ऑर्डर · स्टॉक आरक्षित',
      'नवीन ऑर्डर · साठा राखीव',
    ),
    'ACCEPTED' => t(
      'Accepted by seller',
      'विक्रेता ने स्वीकार किया',
      'विक्रेत्याने स्वीकारले',
    ),
    'PACKED' => t(
      'Packed by seller',
      'विक्रेता ने पैक किया',
      'विक्रेत्याने पॅक केले',
    ),
    'HANDED_OVER' => t(
      'Partner confirmed handover',
      'साथी ने सौंपने की पुष्टि की',
      'भागीदाराने सुपूर्दगीची पुष्टी केली',
    ),
    'DELIVERED' => t(
      'Partner confirmed delivery',
      'साथी ने डिलीवरी की पुष्टि की',
      'भागीदाराने वितरणाची पुष्टी केली',
    ),
    'CANCELLED' => t(
      'Partner confirmed cancellation',
      'साथी ने रद्द करने की पुष्टि की',
      'भागीदाराने रद्द करण्याची पुष्टी केली',
    ),
    'RETURN_REQUESTED' => t(
      'Return requested',
      'वापसी का अनुरोध',
      'परताव्याची विनंती',
    ),
    'RETURNED' => t(
      'Partner confirmed return',
      'साथी ने वापसी की पुष्टि की',
      'भागीदाराने परताव्याची पुष्टी केली',
    ),
    'RETURN_REJECTED' => t(
      'Partner rejected return',
      'साथी ने वापसी अस्वीकार की',
      'भागीदाराने परतावा नाकारला',
    ),
    _ => t('Status unknown', 'स्थिति अज्ञात', 'स्थिती अज्ञात'),
  };

  Widget _card(List<Widget> children) => Card(
    child: Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    ),
  );

  Widget _title(String value) => Text(
    value,
    style: const TextStyle(
      color: ink,
      fontSize: 18,
      fontWeight: FontWeight.w700,
    ),
  );

  List<Widget> _importActions(List<Map<String, dynamic>> products) {
    final knownSessions = products
        .map((row) => row['source_session_id'])
        .toSet();
    return [
      for (final draft in widget.localDrafts)
        if (draft.approved &&
            draft.connectedSessionId != null &&
            draft.connectedReceipt?['seller_id'] == widget.api.sellerScope &&
            draft.connectedReceipt?['session_revision'] is int &&
            !knownSessions.contains(draft.connectedSessionId))
          _card([
            _title(draft.name),
            Text(
              t(
                'Approved AI record. Prepare the catalogue and reviewed photo together. Nothing is published.',
                'पुष्ट AI रिकॉर्ड। कैटलॉग और जाँची हुई फोटो साथ तैयार करें। कुछ प्रकाशित नहीं होगा।',
                'पुष्टी केलेली AI नोंद. कॅटलॉग व तपासलेला फोटो एकत्र तयार करा. काहीही प्रसिद्ध होणार नाही.',
              ),
            ),
            FilledButton(
              onPressed: _busy
                  ? null
                  : () => _mutate(
                      () => widget.api.prepareListing(
                        draft.connectedSessionId!,
                        draft.connectedReceipt!['session_revision'] as int,
                      ),
                    ),
              child: Text(
                t(
                  'Prepare catalogue & photo',
                  'कैटलॉग और फोटो तैयार करें',
                  'कॅटलॉग आणि फोटो तयार करा',
                ),
              ),
            ),
          ]),
    ];
  }

  Widget _product(Map<String, dynamic> row) {
    final id = row['catalog_id'];
    final rev = row['revision'];
    final valid = id is String && rev is int;
    final state = row['status'];
    final ready = row['prepared_asset'] is Map;
    final canPrepare = const {
      'LOCAL_APPROVED',
      'REJECTED',
      'UNLISTED',
    }.contains(state);
    return _card([
      _title(
        row['name'] is String
            ? row['name'] as String
            : t('Product', 'उत्पाद', 'उत्पादन'),
      ),
      Text(_productStatus(state)),
      Text(
        '${t('Price', 'कीमत', 'किंमत')}: ${_money(row['unit_price_paise'])}',
      ),
      Text(
        '${t('Available', 'उपलब्ध', 'उपलब्ध')}: ${row['available'] ?? '—'} · ${t('Reserved', 'आरक्षित', 'राखीव')}: ${row['reserved'] ?? '—'}',
      ),
      if (row['price_differs_from_original'] == true)
        Text(
          t(
            'Seller-confirmed revised price · original approval preserved',
            'विक्रेता की पुष्ट नई कीमत · मूल मंज़ूरी सुरक्षित',
            'विक्रेत्याने पुष्टी केलेली नवीन किंमत · मूळ मंजुरी सुरक्षित',
          ),
        ),
      if (valid &&
          canPrepare &&
          row['reserved'] == 0 &&
          row['unit_price_paise'] is int)
        TextButton(
          onPressed: _busy
              ? null
              : () async {
                  final raw = await _input(
                    t(
                      'New price in rupees',
                      'नई कीमत रुपये में',
                      'नवीन किंमत रुपयांत',
                    ),
                    initial: CommerceApi.rupees(row['unit_price_paise'] as int)
                        .substring(1),
                    decimal: true,
                  );
                  if (!mounted || raw == null) return;
                  final amount = CommerceApi.parseRupees(
                    ListingDraft.normalizeDigits(raw),
                  );
                  if (amount == null) {
                    setState(
                      () => _message = t(
                        'Enter a valid positive price with up to two decimal places.',
                        'दो दशमलव तक सही धनात्मक कीमत डालें।',
                        'दोन दशांशांपर्यंत योग्य धनात्मक किंमत द्या.',
                      ),
                    );
                    return;
                  }
                  if (await _confirm(
                        t(
                          'Confirm new price?',
                          'नई कीमत की पुष्टि?',
                          'नवीन किमतीची पुष्टी?',
                        ),
                        '${_money(row['unit_price_paise'])} → ${_money(amount)}\n${t('Existing orders keep their original price. Publication is separate.', 'पुराने ऑर्डर की कीमत नहीं बदलती। प्रकाशन अलग है।', 'जुन्या ऑर्डरची किंमत बदलणार नाही. प्रकाशन वेगळे आहे.')}',
                      ) &&
                      mounted) {
                    await _mutate(() => widget.api.price(id, rev, amount));
                  }
                },
          child: Text(t('Change price', 'कीमत बदलें', 'किंमत बदला')),
        ),
      if (valid && canPrepare && !ready)
        Text(
          t(
            'Catalogue saved. Prepare the approved photo to continue.',
            'कैटलॉग सहेजा गया। आगे बढ़ने के लिए पुष्ट फोटो तैयार करें।',
            'कॅटलॉग जतन झाला. पुढे जाण्यासाठी पुष्टी केलेला फोटो तयार करा.',
          ),
        ),
      if (valid && canPrepare && !ready)
        FilledButton(
          onPressed: _busy
              ? null
              : () => _mutate(() => widget.api.prepareMedia(id, rev)),
          child: Text(
            t(
              'Prepare approved photo',
              'पुष्ट फोटो तैयार करें',
              'पुष्टी फोटो तयार करा',
            ),
          ),
        ),
      if (valid &&
          canPrepare &&
          ready &&
          row['available'] is int &&
          (row['available'] as int) > 0)
        FilledButton(
          onPressed: _busy
              ? null
              : () async {
                  if (await _confirm(
                        t(
                          'Request marketplace publication?',
                          'बाज़ार में प्रकाशन का अनुरोध?',
                          'बाजारात प्रकाशनाची विनंती?',
                        ),
                        t(
                          'Only the partner can confirm visibility.',
                          'दिखाई देने की पुष्टि साथी करेगा।',
                          'दिसण्याची पुष्टी भागीदार करेल.',
                        ),
                      ) &&
                      mounted) {
                    await _mutate(() => widget.api.visibility(id, rev, true));
                  }
                },
          child: Text(
            t('Request publication', 'प्रकाशन का अनुरोध', 'प्रकाशन विनंती'),
          ),
        ),
      if (valid && state == 'VISIBLE')
        OutlinedButton(
          onPressed: _busy
              ? null
              : () async {
                  if (await _confirm(
                        t(
                          'Request removal?',
                          'हटाने का अनुरोध?',
                          'काढण्याची विनंती?',
                        ),
                        t(
                          'Existing orders remain. The partner must confirm removal.',
                          'पुराने ऑर्डर रहेंगे। साथी पुष्टि करेगा।',
                          'सध्याच्या ऑर्डर राहतील. भागीदार पुष्टी करेल.',
                        ),
                      ) &&
                      mounted) {
                    await _mutate(() => widget.api.visibility(id, rev, false));
                  }
                },
          child: Text(
            t('Request removal', 'हटाने का अनुरोध', 'काढण्याची विनंती'),
          ),
        ),
      if (valid &&
          !const {
            'SUBMISSION_PENDING',
            'SUBMISSION_ACCEPTED',
          }.contains(state) &&
          row['on_hand'] is int &&
          row['reserved'] is int)
        TextButton(
          onPressed: _busy
              ? null
              : () async {
                  final raw = await _input(
                    t(
                      'Physical stock count',
                      'वास्तविक स्टॉक',
                      'प्रत्यक्ष साठा',
                    ),
                    initial: '${row['on_hand']}',
                    numeric: true,
                  );
                  if (!mounted || raw == null) return;
                  final number = int.tryParse(
                    ListingDraft.normalizeDigits(raw),
                  );
                  if (number == null ||
                      number < (row['reserved'] as int) ||
                      number > 1000000) {
                    setState(
                      () => _message = t(
                        'Enter a valid count, not below reserved stock.',
                        'आरक्षित स्टॉक से कम संख्या नहीं।',
                        'राखीव साठ्यापेक्षा कमी संख्या नको.',
                      ),
                    );
                    return;
                  }
                  await _mutate(() => widget.api.stock(id, rev, number));
                },
          child: Text(t('Update stock', 'स्टॉक बदलें', 'साठा बदला')),
        ),
      if (valid)
        TextButton.icon(
          onPressed: _busy
              ? null
              : () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => SupportCasesScreen(
                      api: widget.api,
                      copy: widget.copy,
                      catalogId: id,
                      contextLabel: row['name'] is String
                          ? row['name'] as String
                          : null,
                    ),
                  ),
                ),
          icon: const Icon(Icons.support_agent),
          label: Text(
            t(
              'Report product issue',
              'उत्पाद समस्या बताएँ',
              'उत्पादन समस्या नोंदवा',
            ),
          ),
        ),
    ]);
  }

  Widget _order(Map<String, dynamic> row) {
    final id = row['order_id'];
    final rev = row['revision'];
    final valid = id is String && rev is int;
    final state = row['state'];
    final partial = row['cancellation_summary'] is Map
        ? row['cancellation_summary'] as Map
        : null;
    final cancelling =
        row['cancel_requested'] == true ||
        ((partial?['pending_units'] is int) &&
            (partial!['pending_units'] as int) > 0);
    final lines = row['lines'] is List ? row['lines'] as List : const [];
    return _card([
      _title('${t('Order', 'ऑर्डर', 'ऑर्डर')} ${id ?? '—'}'),
      Text(_orderStatus(state)),
      if (cancelling)
        Text(
          t(
            'Cancellation requested · waiting for partner',
            'रद्द करने का अनुरोध · साथी की प्रतीक्षा',
            'रद्द करण्याची विनंती · भागीदाराची प्रतीक्षा',
          ),
        ),
      for (final line in lines.whereType<Map>())
        Text(
          '${_names[line['catalog_id']] ?? line['catalog_id']} × ${line['active_quantity'] ?? line['quantity']} · ${_money(line['unit_price_paise'])}',
        ),
      Text(
        '${partial == null ? t('Merchandise total (not payout)', 'उत्पाद कुल (भुगतान नहीं)', 'उत्पादन एकूण (पेमेंट नाही)') : t('Original merchandise total (not payout)', 'मूल उत्पाद कुल (भुगतान नहीं)', 'मूळ उत्पादन एकूण (पेमेंट नाही)')}: ${_money(row['merchandise_total_paise'])}',
      ),
      if (valid)
        TextButton.icon(
          onPressed: _busy
              ? null
              : () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => SupportCasesScreen(
                      api: widget.api,
                      copy: widget.copy,
                      orderId: id,
                      contextLabel: '${t('Order', 'ऑर्डर', 'ऑर्डर')} $id',
                    ),
                  ),
                ),
          icon: const Icon(Icons.support_agent),
          label: Text(
            t(
              'Report order issue',
              'ऑर्डर समस्या बताएँ',
              'ऑर्डर समस्या नोंदवा',
            ),
          ),
        ),
      if (partial != null) ...[
        Text(
          '${t('Cancelled units', 'रद्द वस्तुएँ', 'रद्द वस्तू')}: ${partial['cancelled_units']}',
        ),
        Text(
          '${t('Remaining merchandise (not payout)', 'शेष उत्पाद राशि (भुगतान नहीं)', 'उरलेली वस्तू रक्कम (पेमेंट नाही)')}: ${_money(partial['active_merchandise_total_paise'])}',
        ),
      ],
      if (valid &&
          (partial != null ||
              const {'RESERVED', 'ACCEPTED', 'PACKED'}.contains(state)))
        OutlinedButton(
          onPressed: _busy
              ? null
              : () async {
                  await Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => ItemCancellationScreen(
                        api: widget.api,
                        copy: widget.copy,
                        orderId: id,
                        productNames: _names,
                      ),
                    ),
                  );
                  if (mounted) {
                    _refresh();
                  }
                },
          child: Text(
            t('Item cancellation', 'वस्तु रद्द करना', 'वस्तू रद्द करणे'),
          ),
        ),
      if (row['return_summary'] is Map) ...[
        Text(
          '${t('Returned items', 'वापस आए उत्पाद', 'परत आलेली उत्पादने')}: '
          '${(row['return_summary'] as Map)['returned_units']} / ${(row['return_summary'] as Map)['eligible_units'] ?? (row['return_summary'] as Map)['ordered_units']}',
        ),
        if (valid)
          OutlinedButton(
            onPressed: _busy
                ? null
                : () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => ReturnCasesScreen(
                          api: widget.api,
                          copy: widget.copy,
                          orderId: id,
                          productNames: _names,
                        ),
                      ),
                    );
                    if (mounted) _refresh();
                  },
            child: Text(
              t(
                'View return items',
                'वापसी के उत्पाद देखें',
                'परत आलेली उत्पादने पहा',
              ),
            ),
          ),
      ],
      if (valid && !cancelling && state == 'RESERVED')
        FilledButton(
          onPressed: _busy
              ? null
              : () => _mutate(() => widget.api.orderAction(id, rev, 'accept')),
          child: Text(
            t('Accept order', 'ऑर्डर स्वीकार करें', 'ऑर्डर स्वीकारा'),
          ),
        ),
      if (valid && !cancelling && state == 'ACCEPTED')
        FilledButton(
          onPressed: _busy
              ? null
              : () => _mutate(() => widget.api.orderAction(id, rev, 'pack')),
          child: Text(t('Mark packed', 'पैक पूरा', 'पॅक पूर्ण')),
        ),
      if (valid &&
          !cancelling &&
          const {'RESERVED', 'ACCEPTED', 'PACKED'}.contains(state))
        TextButton(
          onPressed: _busy
              ? null
              : () async {
                  final reason = await _input(
                    t(
                      'Why request cancellation?',
                      'रद्द करने का कारण?',
                      'रद्द करण्याचे कारण?',
                    ),
                  );
                  if (mounted && reason != null && reason.isNotEmpty) {
                    await _mutate(
                      () => widget.api.orderAction(
                        id,
                        rev,
                        'request_cancel',
                        reason: reason,
                      ),
                    );
                  }
                },
          child: Text(
            t(
              'Request cancellation',
              'रद्द करने का अनुरोध',
              'रद्द करण्याची विनंती',
            ),
          ),
        ),
    ]);
  }

  Widget _earning(Map<String, dynamic> row) {
    final status = switch (row['status']) {
      'AWAITING_PARTNER_PAYOUT' => t(
        'Payout not reported',
        'भुगतान की सूचना नहीं',
        'पेमेंटची माहिती नाही',
      ),
      'PARTNER_REPORTED_MATCH' => t(
        'Partner report matches expected total',
        'साथी की रिपोर्ट अपेक्षित कुल से मेल खाती है',
        'भागीदाराचा अहवाल अपेक्षित रकमेशी जुळतो',
      ),
      'PARTNER_REPORTED_MISMATCH' => t(
        'Partner report differs · review needed',
        'रिपोर्ट अलग है · जाँच चाहिए',
        'अहवाल वेगळा · तपासणी हवी',
      ),
      _ => t('Status unknown', 'स्थिति अज्ञात', 'स्थिती अज्ञात'),
    };
    return _card([
      _title('${t('Order', 'ऑर्डर', 'ऑर्डर')} ${row['order_id'] ?? '—'}'),
      Text(status),
      Text(
        '${t('Sum of reported lines', 'बताई मदों का कुल', 'नोंदवलेल्या रकमांची बेरीज')}: ${_money(row['expected_net_paise'])}',
      ),
      Text(
        '${t('Partner-reported payout', 'साथी द्वारा बताया भुगतान', 'भागीदाराने सांगितलेले पेमेंट')}: ${_money(row['reported_payout_paise'])}',
      ),
      if (row['variance_paise'] is int)
        Text(
          '${t('Difference', 'अंतर', 'फरक')}: ${_money(row['variance_paise'])}',
        ),
      if (row['order_changed_since_report'] == true)
        Text(
          t(
            'Order changed since this report. Review updated statement.',
            'रिपोर्ट के बाद ऑर्डर बदला। नई रिपोर्ट देखें।',
            'अहवालानंतर ऑर्डर बदलली. नवा अहवाल पहा.',
          ),
        ),
      Text(
        t(
          'This is a partner statement, not bank confirmation.',
          'यह साथी का विवरण है, बैंक की पुष्टि नहीं।',
          'हा भागीदाराचा अहवाल आहे, बँकेची पुष्टी नाही.',
        ),
      ),
      if (row['order_id'] is String)
        OutlinedButton(
          onPressed: _busy
              ? null
              : () => Navigator.push<void>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => StatementHistoryScreen(
                      api: widget.api,
                      copy: widget.copy,
                      orderId: row['order_id'] as String,
                    ),
                  ),
                ),
          child: Text(
            t(
              'View fees and report history',
              'शुल्क और पिछले विवरण देखें',
              'शुल्क व मागील अहवाल पहा',
            ),
          ),
        ),
    ]);
  }

  /// Optional diagnostic, not a real-time partner delivery guarantee.
  Widget _operationCheck() => _card([
    OutlinedButton.icon(
      onPressed: _busy
          ? null
          : () {
              final future = widget.api.operations();
              setState(() {
                _operations = future;
              });
            },
      icon: const Icon(Icons.fact_check_outlined),
      label: Text(
        t('Check pending work', 'बचे काम की जाँच', 'प्रलंबित काम तपासा'),
      ),
    ),
    if (_operations != null)
      FutureBuilder<Map<String, dynamic>>(
        future: _operations,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const LinearProgressIndicator();
          }
          if (snapshot.hasError || !snapshot.hasData) {
            return Text(
              t(
                'Could not check pending work. Try again.',
                'बचे काम की जाँच नहीं हुई। फिर कोशिश करें।',
                'प्रलंबित काम तपासता आले नाही. पुन्हा प्रयत्न करा.',
              ),
            );
          }
          final report = snapshot.data!;
          final needs = report['requires_attention'] == true;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                needs
                    ? t(
                        'Needs partner attention',
                        'साथी की जाँच ज़रूरी',
                        'भागीदाराने तपासणे आवश्यक',
                      )
                    : t(
                        'No local warning detected',
                        'स्थानीय चेतावनी नहीं मिली',
                        'स्थानिक इशारा आढळला नाही',
                      ),
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              if ((report['aged_open_order_count'] as int) > 0)
                Text(
                  '${t('Long-pending orders', 'लंबित ऑर्डर', 'जुन्या प्रलंबित ऑर्डर')}: ${report['aged_open_order_count']}',
                ),
              if ((report['cancel_requested_count'] as int) > 0)
                Text(
                  '${t('Cancellation requests', 'रद्द करने के अनुरोध', 'रद्द करण्याच्या विनंत्या')}: ${report['cancel_requested_count']}',
                ),
              if ((report['reservation_mismatch_count'] as int) > 0)
                Text(
                  '${t('Stock discrepancies', 'स्टॉक में अंतर', 'साठ्यात फरक')}: ${report['reservation_mismatch_count']}',
                ),
              if ((report['pending_event_count'] as int) > 0)
                Text(
                  '${t('Partner updates awaiting confirmation', 'साथी के लंबित अपडेट', 'भागीदार पुष्टी बाकी')}: ${report['pending_event_count']}',
                ),
              if ((report['aged_pending_event_count'] as int) > 0 ||
                  (report['cancelled_order_pending_event_count'] as int) > 0)
                Text(
                  t(
                    'Ask the partner to reconcile delayed updates.',
                    'साथी से पुराने अपडेट की जाँच करवाएँ।',
                    'जुन्या अपडेटची भागीदाराकडून तपासणी करा.',
                  ),
                ),
              Text(
                t(
                  'This is a local check. Do not release reserved stock without partner confirmation.',
                  'यह स्थानीय जाँच है। साथी की पुष्टि के बिना आरक्षित स्टॉक न छोड़ें।',
                  'ही स्थानिक तपासणी आहे. भागीदाराच्या पुष्टीशिवाय राखीव साठा सोडू नका.',
                ),
              ),
            ],
          );
        },
      ),
  ]);

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          Expanded(
            child: _title(switch (widget.tab) {
              CommerceTab.catalogue => t(
                'Commerce catalogue',
                'व्यापार कैटलॉग',
                'व्यापार कॅटलॉग',
              ),
              CommerceTab.orders => t(
                'Partner orders',
                'साथी के ऑर्डर',
                'भागीदाराच्या ऑर्डर',
              ),
              CommerceTab.earnings => t(
                'Partner statements',
                'साथी के विवरण',
                'भागीदाराचे अहवाल',
              ),
            }),
          ),
          IconButton(
            tooltip: t('Refresh', 'ताज़ा करें', 'पुन्हा पहा'),
            onPressed: _busy ? null : _refresh,
            icon: const Icon(Icons.refresh, color: teal),
          ),
        ],
      ),
      if (widget.tab == CommerceTab.orders) _operationCheck(),
      if (_message != null) Text(_message!, style: const TextStyle(color: ink)),
      if (_busy) const LinearProgressIndicator(),
      FutureBuilder<List<Map<String, dynamic>>>(
        future: _rows,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return _card([
              Text(
                t(
                  'Could not load verified commerce information.',
                  'सत्यापित व्यापार जानकारी नहीं मिली।',
                  'सत्यापित व्यापार माहिती मिळाली नाही.',
                ),
              ),
              TextButton(
                onPressed: _refresh,
                child: Text(t('Retry', 'फिर कोशिश करें', 'पुन्हा प्रयत्न करा')),
              ),
            ]);
          }
          final rows = snapshot.data ?? [];
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.tab == CommerceTab.catalogue) ..._importActions(rows),
              if (rows.isEmpty)
                Text(
                  t(
                    'No records from the commerce service yet.',
                    'व्यापार सेवा से अभी कोई रिकॉर्ड नहीं।',
                    'व्यापार सेवेकडून अजून नोंदी नाहीत.',
                  ),
                ),
              for (final row in rows)
                switch (widget.tab) {
                  CommerceTab.catalogue => _product(row),
                  CommerceTab.orders => _order(row),
                  CommerceTab.earnings => _earning(row),
                },
            ],
          );
        },
      ),
    ],
  );
}
