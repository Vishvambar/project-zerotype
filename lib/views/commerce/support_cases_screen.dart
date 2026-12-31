import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../services/commerce_api.dart';
import '../quick_listing/quick_listing_copy.dart';

/// Seller-facing local support tickets; partner network references are explicitly
/// reported, not fabricated. The actual ONDC grievance is a separate workflow.
class SupportCasesScreen extends StatefulWidget {
  const SupportCasesScreen({
    super.key,
    required this.api,
    required this.copy,
    this.orderId,
    this.catalogId,
    this.contextLabel,
  });
  final CommerceApi api;
  final QuickCopy copy;
  final String? orderId;
  final String? catalogId;
  final String? contextLabel;

  @override
  State<SupportCasesScreen> createState() => _SupportCasesScreenState();
}

class _SupportCasesScreenState extends State<SupportCasesScreen> {
  late Future<List<Map<String, dynamic>>> _cases;
  bool _busy = false;
  String? _message;
  Map<String, String>? _pending;
  String? _pendingId;
  String t(String en, String hi, String mr) => widget.copy.t(en, hi, mr);
  @override
  void initState() {
    super.initState();
    _cases = _loadCases();
  }

  Future<List<Map<String, dynamic>>> _loadCases() {
    final future = widget.api.supportCases();
    // A fast HTTP failure can occur before the next FutureBuilder frame.
    // Observe it now without changing the error delivered to the builder.
    future.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return future;
  }

  void _refresh() {
    final future = _loadCases();
    setState(() {
      _cases = future;
    });
  }

  String category(String code) => switch (code) {
    'listing' => t('Product listing', 'उत्पाद सूची', 'उत्पादन नोंद'),
    'stock' => t('Stock', 'स्टॉक', 'साठा'),
    'pickup' => t('Pickup / delivery', 'पिकअप / डिलीवरी', 'पिकअप / वितरण'),
    'return' => t('Return', 'वापसी', 'परतावा'),
    'settlement' => t('Payment statement', 'भुगतान विवरण', 'पेमेंट अहवाल'),
    'technical' => t('App problem', 'ऐप समस्या', 'अॅप समस्या'),
    _ => t('Other', 'अन्य', 'इतर'),
  };
  Future<void> _openCase() async {
    if (_pending != null) return;
    String? selected;
    String details = '';
    final result = await showDialog<Map<String, String>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => AlertDialog(
          scrollable: true,
          title: Text(
            t('New support request', 'नया सहायता अनुरोध', 'नवीन सहाय्य विनंती'),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.contextLabel != null) Text(widget.contextLabel!),
              Text(
                t(
                  'Choose what you need help with. Do not include passwords or private documents.',
                  'बताएँ किस बात में सहायता चाहिए। पासवर्ड या निजी दस्तावेज़ न डालें।',
                  'कशासाठी मदत हवी ते निवडा. पासवर्ड किंवा वैयक्तिक कागदपत्रे देऊ नका.',
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                children: [
                  for (final code in const [
                    'listing',
                    'stock',
                    'pickup',
                    'return',
                    'settlement',
                    'technical',
                    'other',
                  ])
                    ChoiceChip(
                      label: Text(category(code)),
                      selected: selected == code,
                      onSelected: (_) => setDialog(() => selected = code),
                    ),
                ],
              ),
              TextField(
                maxLength: 400,
                maxLines: 3,
                onChanged: (v) => details = v.trim(),
                decoration: InputDecoration(
                  labelText: t(
                    'Short details (optional)',
                    'संक्षिप्त जानकारी (वैकल्पिक)',
                    'थोडक्यात माहिती (ऐच्छिक)',
                  ),
                ),
              ),
              Text(
                t(
                  'This opens a local support ticket. It does not submit a network grievance.',
                  'यह स्थानीय सहायता टिकट खोलेगा, नेटवर्क शिकायत नहीं भेजेगा।',
                  'ही स्थानिक सहाय्य विनंती आहे. नेटवर्क तक्रार पाठवली जाणार नाही.',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(t('Cancel', 'रद्द करें', 'रद्द करा')),
            ),
            FilledButton(
              onPressed: selected == null
                  ? null
                  : () => Navigator.pop(context, {
                      'category': selected!,
                      'summary': details.isEmpty
                          ? category(selected!)
                          : '${category(selected!)}: $details',
                    }),
              child: Text(
                t(
                  'Open support ticket',
                  'सहायता टिकट खोलें',
                  'सहाय्य विनंती उघडा',
                ),
              ),
            ),
          ],
        ),
      ),
    );
    if (result == null || !mounted) return;
    _pending = result;
    _pendingId = const Uuid().v4();
    await _sendPending();
  }

  Future<void> _sendPending() async {
    final result = _pending;
    final intentId = _pendingId;
    if (_busy || result == null || intentId == null) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final row = await widget.api.openSupport(
        result['category']!,
        result['summary']!,
        intentId: intentId,
        orderId: widget.orderId,
        catalogId: widget.catalogId,
      );
      _pending = null;
      _pendingId = null;
      if (!mounted) return;
      await _detail(row['case_id'] as String);
    } on CommerceApiException catch (error) {
      final rejected = const {
        'CHECK_INPUT',
        'NOT_FOUND_OR_NOT_AUTHORIZED',
      }.contains(error.code);
      if (rejected) {
        _pending = null;
        _pendingId = null;
      }
      if (mounted) {
        setState(
          () => _message = rejected
              ? t(
                  'Request rejected. Check the information and try again.',
                  'अनुरोध अस्वीकार हुआ। जानकारी जाँचकर फिर कोशिश करें।',
                  'विनंती नाकारली. माहिती तपासून पुन्हा प्रयत्न करा.',
                )
              : t(
                  'Could not confirm the ticket. Retry the same request safely.',
                  'टिकट की पुष्टि नहीं हुई। उसी अनुरोध को सुरक्षित रूप से फिर भेजें।',
                  'विनंतीची पुष्टी झाली नाही. तीच विनंती सुरक्षितपणे पुन्हा पाठवा.',
                ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _refresh();
      }
    }
  }

  Future<void> _detail(String id) async {
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) =>
            SupportDetailScreen(api: widget.api, copy: widget.copy, caseId: id),
      ),
    );
    if (mounted) {
      _refresh();
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(t('Support tickets', 'सहायता टिकट', 'सहाय्य विनंत्या')),
      actions: [
        IconButton(
          onPressed: _busy ? null : _refresh,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: FutureBuilder<List<Map<String, dynamic>>>(
      future: _cases,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_message != null) Text(_message!),
                TextButton(
                  onPressed: _busy ? null : _refresh,
                  child: Text(
                    t(
                      'Could not load tickets. Retry.',
                      'टिकट नहीं मिले। फिर कोशिश करें।',
                      'विनंत्या मिळाल्या नाहीत. पुन्हा प्रयत्न करा.',
                    ),
                  ),
                ),
                if (_pending != null)
                  FilledButton(
                    onPressed: _busy ? null : _sendPending,
                    child: Text(
                      t(
                        'Retry same request',
                        'वही अनुरोध फिर भेजें',
                        'तीच विनंती पुन्हा पाठवा',
                      ),
                    ),
                  ),
              ],
            ),
          );
        }
        final rows = (snapshot.data ?? [])
            .where(
              (row) =>
                  (widget.orderId == null ||
                      row["order_id"] == widget.orderId) &&
                  (widget.catalogId == null ||
                      row["catalog_id"] == widget.catalogId),
            )
            .toList();
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_message != null) Text(_message!),
            if (widget.contextLabel != null)
              Text(
                widget.contextLabel!,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            FilledButton.icon(
              onPressed: _busy || _pending != null ? null : _openCase,
              icon: const Icon(Icons.support_agent),
              label: Text(
                t(
                  'New support request',
                  'नया सहायता अनुरोध',
                  'नवीन सहाय्य विनंती',
                ),
              ),
            ),
            if (_pending != null)
              FilledButton(
                onPressed: _busy ? null : _sendPending,
                child: Text(
                  t(
                    'Retry same request',
                    'वही अनुरोध फिर भेजें',
                    'तीच विनंती पुन्हा पाठवा',
                  ),
                ),
              ),
            if (rows.isEmpty)
              Text(
                t(
                  'No local support tickets yet.',
                  'अभी कोई सहायता टिकट नहीं।',
                  'अजून सहाय्य विनंत्या नाहीत.',
                ),
              ),
            for (final row in rows)
              Card(
                child: ListTile(
                  title: Text(row['summary'] as String),
                  subtitle: Text(
                    [
                      supportState(widget.copy, row['state']),
                      if (row['order_id'] is String)
                        '${t('Order', 'ऑर्डर', 'ऑर्डर')}: ${row['order_id']}',
                      if (row['catalog_id'] is String)
                        '${t('Product reference', 'उत्पाद संदर्भ', 'उत्पादन संदर्भ')}: ${row['catalog_id']}',
                    ].join(' · '),
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _busy ? null : () => _detail(row['case_id'] as String),
                ),
              ),
          ],
        );
      },
    ),
  );
}

String supportState(QuickCopy copy, Object? state) => switch (state) {
  'OPEN' => copy.t(
    'Open locally',
    'स्थानीय रूप से खुला',
    'स्थानिक पातळीवर उघडले',
  ),
  'IN_REVIEW' => copy.t('Under review', 'जाँच चल रही है', 'तपासणी सुरू'),
  'WAITING_SELLER' => copy.t(
    'Your information needed',
    'आपकी जानकारी चाहिए',
    'तुमची माहिती आवश्यक',
  ),
  'PROPOSED' => copy.t(
    'Partner proposed a resolution',
    'साथी ने समाधान सुझाया',
    'भागीदाराने उपाय सुचवला',
  ),
  'CLOSED' => copy.t(
    'Closed by seller',
    'विक्रेता ने बंद किया',
    'विक्रेत्याने बंद केले',
  ),
  _ => copy.t('Unknown', 'अज्ञात', 'अज्ञात'),
};

/// Show attributed responses and allow the seller to decide whether to close.
class SupportDetailScreen extends StatefulWidget {
  const SupportDetailScreen({
    super.key,
    required this.api,
    required this.copy,
    required this.caseId,
  });
  final CommerceApi api;
  final QuickCopy copy;
  final String caseId;
  @override
  State<SupportDetailScreen> createState() => _SupportDetailScreenState();
}

class _SupportDetailScreenState extends State<SupportDetailScreen> {
  late Future<Map<String, dynamic>> _case;
  bool _busy = false;
  String? _message;
  String t(String en, String hi, String mr) => widget.copy.t(en, hi, mr);
  @override
  void initState() {
    super.initState();
    _case = widget.api.supportCase(widget.caseId);
  }

  void _refresh() {
    final future = widget.api.supportCase(widget.caseId);
    setState(() {
      _case = future;
    });
  }

  String _actionName(Object? action) => switch (action) {
    'opened' => t(
      'Opened locally',
      'स्थानीय टिकट खोला',
      'स्थानिक विनंती उघडली',
    ),
    'acknowledge' => t('Acknowledged', 'स्वीकार किया', 'स्वीकारले'),
    'request_info' => t(
      'Asked for information',
      'जानकारी माँगी',
      'माहिती मागितली',
    ),
    'propose_resolution' => t(
      'Proposed resolution',
      'समाधान सुझाया',
      'उपाय सुचवला',
    ),
    'respond' => t('Response', 'जवाब', 'प्रतिसाद'),
    'provide_info' => t('Information provided', 'जानकारी दी', 'माहिती दिली'),
    'accept_resolution' => t(
      'Accepted resolution',
      'समाधान स्वीकार किया',
      'उपाय स्वीकारला',
    ),
    'reject_resolution' => t(
      'Resolution disputed',
      'समाधान अस्वीकार किया',
      'उपाय नाकारला',
    ),
    'request_escalation' => t(
      'Escalation requested',
      'आगे जाँच का अनुरोध',
      'पुढील तपासणीची विनंती',
    ),
    'link_partner_reference' => t(
      'Partner reported a reference',
      'साथी ने संदर्भ बताया',
      'भागीदाराने संदर्भ दिला',
    ),
    _ => t('Update', 'अपडेट', 'अपडेट'),
  };

  Future<void> _act(Map<String, dynamic> row, String action) async {
    String? note;
    if (action == 'accept_resolution') {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(
            t(
              'Accept resolution and close?',
              'समाधान स्वीकार करके बंद करें?',
              'उपाय स्वीकारून बंद करायचे?',
            ),
          ),
          content: Text(
            t(
              'Close only if your problem is resolved. This does not confirm payment or a network settlement.',
              'समस्या हल होने पर ही बंद करें। यह भुगतान या नेटवर्क सेटलमेंट की पुष्टि नहीं है।',
              'समस्या सुटली तरच बंद करा. ही पेमेंट किंवा नेटवर्क सेटलमेंटची पुष्टी नाही.',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(t('Cancel', 'रद्द करें', 'रद्द करा')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(
                t(
                  'Accept and close',
                  'स्वीकार करके बंद करें',
                  'स्वीकारून बंद करा',
                ),
              ),
            ),
          ],
        ),
      );
      if (confirm != true || !mounted) return;
    } else {
      String text = action == 'reject_resolution'
          ? t(
              'The problem is still unresolved.',
              'समस्या अभी हल नहीं हुई है।',
              'समस्या अजून सुटलेली नाही.',
            )
          : action == 'request_escalation'
          ? t(
              'I need further help with this issue.',
              'इस समस्या में मुझे और सहायता चाहिए।',
              'या समस्येसाठी आणखी मदत हवी आहे.',
            )
          : '';
      final form = GlobalKey<FormState>();
      note = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: Text(_actionName(action)),
          content: Form(
            key: form,
            child: TextFormField(
              validator: (value) => (value ?? "").trim().isEmpty
                  ? t(
                      "Add a short note.",
                      "छोटी जानकारी दें।",
                      "थोडक्यात माहिती द्या.",
                    )
                  : null,
              initialValue: text,
              maxLength: 500,
              maxLines: 3,
              onChanged: (v) => text = v.trim(),
              decoration: InputDecoration(
                labelText: t(
                  'Details (avoid private information)',
                  'जानकारी (निजी जानकारी न डालें)',
                  'माहिती (वैयक्तिक माहिती टाळा)',
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(t('Cancel', 'रद्द करें', 'रद्द करा')),
            ),
            FilledButton(
              onPressed: () {
                if (form.currentState?.validate() == true) {
                  Navigator.pop(ctx, text.trim());
                }
              },
              child: Text(t('Send', 'भेजें', 'पाठवा')),
            ),
          ],
        ),
      );
      if (note == null || !mounted) return;
    }
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await widget.api.supportAction(
        widget.caseId,
        row['revision'] as int,
        action,
        note: note,
      );
      if (mounted) {
        setState(
          () => _message = t(
            'Update recorded.',
            'अपडेट दर्ज हुआ।',
            'अपडेट नोंदवला.',
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _message = t(
            'Could not confirm the update. Refresh before retrying.',
            'अपडेट की पुष्टि नहीं हुई। फिर से पहले ताज़ा करें।',
            'अपडेटची पुष्टी झाली नाही. पुन्हा प्रयत्नापूर्वी पहा.',
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _refresh();
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(t('Support ticket', 'सहायता टिकट', 'सहाय्य विनंती')),
      actions: [
        IconButton(
          onPressed: _busy ? null : _refresh,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: FutureBuilder<Map<String, dynamic>>(
      future: _case,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError || !snapshot.hasData) {
          return Center(
            child: TextButton(
              onPressed: _refresh,
              child: Text(
                t(
                  'Could not load this case. Retry.',
                  'टिकट नहीं मिला। फिर कोशिश करें।',
                  'विनंती मिळाली नाही. पुन्हा प्रयत्न करा.',
                ),
              ),
            ),
          );
        }
        final row = snapshot.data!;
        final state = row['state'];
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_message != null) Text(_message!),
            Text(
              row['summary'] as String,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            Text(supportState(widget.copy, state)),
            if (row['order_id'] is String)
              Text(
                '${t('Linked order', 'संबंधित ऑर्डर', 'संबंधित ऑर्डर')}: ${row['order_id']}',
              ),
            if (row['catalog_id'] is String)
              Text(
                '${t('Product reference', 'उत्पाद संदर्भ', 'उत्पादन संदर्भ')}: ${row['catalog_id']}',
              ),
            Text(
              '${t('Local ticket', 'स्थानीय टिकट', 'स्थानिक विनंती')}: ${row['case_id']}',
            ),
            if (row['partner_reported_reference'] is String)
              Text(
                '${t('Partner-reported reference', 'साथी द्वारा बताया संदर्भ', 'भागीदाराने दिलेला संदर्भ')}: ${row['partner_reported_reference']}',
              ),
            if (row['escalation_requested'] == true)
              Text(
                t(
                  'Escalation requested locally; awaiting partner.',
                  'स्थानीय स्तर पर आगे जाँच का अनुरोध किया गया।',
                  'स्थानिक पातळीवर पुढील तपासणीची विनंती केली; भागीदाराची प्रतीक्षा.',
                ),
              ),
            const Divider(),
            for (final event in (row['actions'] as List).whereType<Map>())
              Card(
                child: ListTile(
                  title: Text(
                    '${event['actor'] == 'partner' ? t('Partner', 'साथी', 'भागीदार') : t('Seller', 'विक्रेता', 'विक्रेता')} · ${_actionName(event['action'])}',
                  ),
                  subtitle: event['note'] is String
                      ? Text(event['note'] as String)
                      : null,
                ),
              ),
            if (state != 'CLOSED') ...[
              if (state == 'PROPOSED') ...[
                FilledButton(
                  onPressed: _busy
                      ? null
                      : () => _act(row, 'accept_resolution'),
                  child: Text(
                    t(
                      'Accept resolution',
                      'समाधान स्वीकार करें',
                      'उपाय स्वीकारा',
                    ),
                  ),
                ),
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () => _act(row, 'reject_resolution'),
                  child: Text(
                    t(
                      'Problem still unresolved',
                      'समस्या अभी हल नहीं हुई',
                      'समस्या अजून सुटली नाही',
                    ),
                  ),
                ),
              ],
              OutlinedButton(
                onPressed: _busy ? null : () => _act(row, 'provide_info'),
                child: Text(
                  t('Add information', 'जानकारी जोड़ें', 'माहिती जोडा'),
                ),
              ),
              if (row['escalation_requested'] != true)
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => _act(row, 'request_escalation'),
                  child: Text(
                    t(
                      'Request further review',
                      'आगे जाँच का अनुरोध',
                      'पुढील तपासणीची विनंती',
                    ),
                  ),
                ),
            ],
            Text(
              t(
                'Local support only. No refund or ONDC outcome is implied.',
                'केवल स्थानीय सहायता। रिफंड या ONDC परिणाम की पुष्टि नहीं।',
                'फक्त स्थानिक सहाय्य. परतफेड किंवा ONDC निकालाची पुष्टी नाही.',
              ),
            ),
          ],
        );
      },
    ),
  );
}
