import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'listing_draft.dart';
import 'listing_session_api.dart';
import 'listing_store.dart';
import 'listing_taxonomy.dart';
import 'quick_listing_copy.dart';
import 'quick_listing_screen.dart' show cream, ink;

const _identity = {'product_name', 'category', 'domain_code', 'description_en'};
const _money = {'final_price_inr', 'stock_count', 'cost_inr'};

/// A connected review always uses the server revision. It cannot use the
/// offline preview's approval button or promote a guess into a saved product.
class ConnectedListingScreen extends StatefulWidget {
  const ConnectedListingScreen({
    super.key,
    required this.api,
    required this.draft,
    required this.store,
    required this.copy,
    this.intakeConfirmed = false,
  });
  final ListingSessionApi api;
  final ListingDraft draft;
  final ListingStore store;
  final QuickCopy copy;
  final bool intakeConfirmed;

  @override
  State<ConnectedListingScreen> createState() => _ConnectedListingScreenState();
}

class _ConnectedListingScreenState extends State<ConnectedListingScreen> {
  Map<String, dynamic>? _state;
  bool _busy = true;
  bool _consentWithdrawn = false;
  String? _error;
  String? _editGroup;
  bool _studioLoaded = false;
  bool _receiptSaved = false;
  Future<Uint8List>? _studioFuture;
  String? _studioPath;
  Timer? _poll;
  String get id => widget.draft.connectedSessionId!;
  Map<String, dynamic> get _data =>
      Map<String, dynamic>.from(_state?['draft'] as Map? ?? {});
  String t(String en, String hi, String mr) => widget.copy.t(en, hi, mr);

  @override
  void initState() {
    super.initState();
    unawaited(
      _run(
        () => widget.api.startOrResume(
          widget.draft,
          widget.copy.language,
          intakeConfirmed: widget.intakeConfirmed,
        ),
      ),
    );
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  void _schedulePoll() {
    _poll?.cancel();
    if (const {'QUEUED', 'PROCESSING'}.contains(_state?['status'])) {
      _poll = Timer(const Duration(seconds: 2), () {
        if (mounted) unawaited(_run(() => widget.api.get(id), silent: true));
      });
    }
  }

  Future<void> _run(
    Future<Map<String, dynamic>> Function() operation, {
    bool silent = false,
  }) async {
    if (_consentWithdrawn) return;
    _poll?.cancel();
    if (!silent && mounted) {
      setState(() {
        _busy = true;
        _error = null;
      });
    }
    try {
      final result = await operation();
      if (!mounted) return;
      setState(() {
        if (_state?['studio_url'] != result['studio_url']) {
          _studioLoaded = false;
          _studioFuture = null;
          _studioPath = null;
        }
        _state = result;
        _error = null;
        _editGroup = null;
      });
      if (result['status'] == 'APPROVED_LOCAL') {
        await _cacheReceipt(
          Map<String, dynamic>.from(result['receipt'] as Map),
        );
      }
    } on ListingSessionException catch (error) {
      if (mounted && error.consentWithdrawn) {
        setState(() {
          _consentWithdrawn = true;
          _state = null;
          _studioLoaded = false;
          _studioFuture = null;
          _studioPath = null;
          _error = t(
            'You withdrew AI consent for this listing. New AI processing is blocked. Check Privacy & data for the request status.',
            'इस लिस्टिंग की AI सहमति वापस ली गई है। नई AI प्रक्रिया रुकी है। स्थिति के लिए गोपनीयता व डेटा देखें।',
            'या लिस्टिंगची AI संमती मागे घेतली आहे. नवीन AI प्रक्रिया थांबवली आहे. स्थितीसाठी गोपनीयता व डेटा पहा.',
          );
        });
      } else if (mounted) {
        setState(
          () => _error = error.status == 429
              ? t(
                  'AI is busy. Your draft is safe. Wait a minute before retrying.',
                  'AI व्यस्त है। ड्राफ्ट सुरक्षित है। एक मिनट बाद फिर कोशिश करें।',
                  'AI व्यस्त आहे. मसुदा सुरक्षित आहे. एक मिनिटानंतर पुन्हा प्रयत्न करा.',
                )
              : error.message,
        );
        if (error.status == 409) {
          try {
            final fresh = await widget.api.get(id);
            if (mounted) {
              setState(() {
                _state = fresh;
                _editGroup = null;
              });
            }
          } catch (_) {
            /* retain last visible state until explicit refresh */
          }
        }
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = _state?['status'] == 'APPROVED_LOCAL'
              ? _localSaveError
              : t(
                  'Could not connect or save. Your original draft is retained. Try again.',
                  'कनेक्शन या सहेजने में समस्या। मूल ड्राफ्ट सुरक्षित है। फिर कोशिश करें।',
                  'कनेक्शन किंवा जतन करण्यात अडचण. मूळ मसुदा सुरक्षित आहे. पुन्हा प्रयत्न करा.',
                ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (_error == null) _schedulePoll();
      }
    }
  }

  /// Persist an approved receipt before marking the shared draft as approved.
  /// Failed device storage must not turn a pending draft into a saved product.
  Future<void> _cacheReceipt(Map<String, dynamic> receipt) async {
    final original = widget.draft;
    final candidate = ListingDraft.fromJson(original.toJson());
    if (candidate.connectedReceipt?['session_revision'] !=
        receipt['session_revision']) {
      candidate.changed();
      candidate.connectedReceipt = receipt;
      final preview = _studioFuture;
      if (_studioLoaded && preview != null) {
        try {
          candidate.approvedStudioThumbnail = await widget.store
              .approvedStudioThumbnail(await preview);
        } catch (_) {
          // The original photos remain available even without the optional cache.
        }
      }
      candidate.name = receipt['product_name'] as String? ?? '';
      candidate.material = (receipt['materials'] as List? ?? []).join(', ');
      candidate.size = receipt['dimensions'] as String? ?? '';
      candidate.price = '${receipt['final_price_inr']}';
      candidate.stock = '${receipt['stock_count']}';
      candidate.materialCandidates.clear();
      candidate.approvedRevision = candidate.revision;
    }
    await widget.store.save(candidate);
    original
      ..revision = candidate.revision
      ..approvedRevision = candidate.approvedRevision
      ..connectedReceipt = candidate.connectedReceipt
      ..approvedStudioThumbnail = candidate.approvedStudioThumbnail
      ..name = candidate.name
      ..material = candidate.material
      ..size = candidate.size
      ..price = candidate.price
      ..stock = candidate.stock;
    original.materialCandidates
      ..clear()
      ..addAll(candidate.materialCandidates);
    if (mounted) setState(() => _receiptSaved = true);
  }

  /// Retry the existing server receipt locally without another approval request.
  Future<void> _retryReceiptCache() async {
    if (_busy || _receiptSaved) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _cacheReceipt(Map<String, dynamic>.from(_state!['receipt'] as Map));
    } catch (_) {
      if (mounted) setState(() => _error = _localSaveError);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Explain the distinct server and phone states when device persistence fails.
  String get _localSaveError => t(
    'The server approved your product, but this phone could not save a copy. Try saving again.',
    'सर्वर ने उत्पाद की पुष्टि की, लेकिन फोन पर प्रति सहेजी नहीं गई। फिर सहेजें।',
    'सर्व्हरने उत्पादनाची पुष्टी केली, पण फोनवर प्रत जतन झाली नाही. पुन्हा जतन करा.',
  );

  Future<void> _answer(Map<String, dynamic> answers) =>
      _run(() => widget.api.answer(id, _state!['revision'] as int, answers));

  Future<void> _retry({bool skipVoice = false}) => _run(
    () =>
        widget.api.retry(id, _state!['revision'] as int, skipVoice: skipVoice),
  );

  Widget _card(List<Widget> children) => Container(
    padding: const EdgeInsets.all(16),
    margin: const EdgeInsets.only(bottom: 14),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(18),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    ),
  );

  Widget _title(String value) => Text(
    value,
    style: const TextStyle(
      fontSize: 22,
      color: ink,
      fontWeight: FontWeight.w800,
    ),
  );

  String _stageLabel(String? stage) => switch (stage) {
    'photos' => t(
      'Checking photo quality',
      'फोटो की गुणवत्ता जाँच रहे हैं',
      'फोटोची गुणवत्ता तपासत आहोत',
    ),
    'visual_analysis' => t(
      'Looking at your product',
      'उत्पाद देख रहे हैं',
      'उत्पादन पाहत आहोत',
    ),
    'story' || 'voice' => t(
      'Processing your story',
      'आपकी बात समझ रहे हैं',
      'तुमची गोष्ट समजून घेत आहोत',
    ),
    'fusion' => t(
      'Preparing the details',
      'जानकारी तैयार कर रहे हैं',
      'माहिती तयार करत आहोत',
    ),
    _ => t(
      'Preparing your listing',
      'सूची तैयार कर रहे हैं',
      'नोंद तयार करत आहोत',
    ),
  };

  Widget _studioPreview(String path) {
    final uri = widget.api.studioPreviewUri(id, path);
    if (uri == null) {
      return _card([
        Text(
          t(
            'Studio preview unavailable',
            'स्टूडियो फोटो उपलब्ध नहीं',
            'स्टुडिओ फोटो उपलब्ध नाही',
          ),
        ),
      ]);
    }
    if (_studioPath != path || _studioFuture == null) {
      _studioLoaded = false;
      _studioPath = path;
      _studioFuture = widget.api.getStudioPreview(id, path);
    }
    return _card([
      Text(
        t('Check the prepared photo', 'तैयार फोटो जाँचें', 'तयार फोटो तपासा'),
        style: const TextStyle(fontWeight: FontWeight.bold),
      ),
      FutureBuilder<Uint8List>(
        future: _studioFuture,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return TextButton(
              onPressed: () => setState(() {
                _studioLoaded = false;
                _studioFuture = widget.api.getStudioPreview(id, path);
              }),
              child: Text(
                t('Retry prepared photo', 'फोटो फिर खोलें', 'फोटो पुन्हा उघडा'),
              ),
            );
          }
          if (!snapshot.hasData) return const LinearProgressIndicator();
          return Image.memory(
            snapshot.data!,
            height: 160,
            fit: BoxFit.contain,
            frameBuilder: (context, child, frame, synchronous) {
              if ((frame != null || synchronous) && !_studioLoaded) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && !_studioLoaded && _studioPath == path) {
                    setState(() => _studioLoaded = true);
                  }
                });
              }
              return child;
            },
            errorBuilder: (_, _, _) => Text(
              t(
                'Could not decode the photo.',
                'फोटो नहीं खुली।',
                'फोटो उघडला नाही.',
              ),
            ),
          );
        },
      ),
    ]);
  }

  List<Widget> _body() {
    final state = _state;
    if (state == null) {
      return [
        _title(
          t(
            'Preparing your listing',
            'सूची तैयार कर रहे हैं',
            'नोंद तयार करत आहोत',
          ),
        ),
        if (_busy) const LinearProgressIndicator(),
      ];
    }
    final status = state['status'];
    if (status == 'QUEUED' || status == 'PROCESSING') {
      return [
        _title(_stageLabel(state['stage'] as String?)),
        const SizedBox(height: 16),
        const LinearProgressIndicator(),
        const SizedBox(height: 16),
        Text(
          t(
            'You can leave and resume later. Nothing will be published.',
            'बाद में वापस आ सकते हैं। कुछ भी प्रकाशित नहीं होगा।',
            'नंतर परत येऊ शकता. काहीही प्रकाशित होणार नाही.',
          ),
        ),
      ];
    }
    if (status == 'ACTION_REQUIRED' || status == 'RETRYABLE') {
      return [
        _title(t('Needs your attention', 'आपका ध्यान चाहिए', 'तुमचे लक्ष हवे')),
        for (final warning in state['warnings'] as List? ?? [])
          Text('$warning'),
        if (status == 'RETRYABLE') ...[
          FilledButton(
            onPressed: _busy ? null : () => _retry(),
            child: Text(t('Retry', 'फिर कोशिश करें', 'पुन्हा प्रयत्न करा')),
          ),
          if (const {'voice', 'story', 'interrupted'}.contains(state['stage']))
            OutlinedButton(
              onPressed: _busy ? null : () => _retry(skipVoice: true),
              child: Text(
                t(
                  'Continue without voice',
                  'बिना आवाज़ आगे बढ़ें',
                  'आवाजाशिवाय पुढे जा',
                ),
              ),
            ),
        ],
        OutlinedButton(
          onPressed: _busy ? null : () => Navigator.pop(context, true),
          child: Text(
            t('Return to my photos', 'फोटो पर लौटें', 'फोटोवर परत जा'),
          ),
        ),
      ];
    }
    if (status == 'APPROVED_LOCAL') {
      return [
        _title(
          t(
            'Saved on the private server',
            'निजी सर्वर पर सहेजा गया',
            'खाजगी सर्व्हरवर जतन झाले',
          ),
        ),
        Text(
          t(
            'Not submitted to any marketplace.',
            'किसी बाज़ार में नहीं भेजा गया।',
            'कोणत्याही बाजारात पाठवले नाही.',
          ),
        ),
        _summary(Map<String, dynamic>.from(state['receipt'] as Map)),
        if (_receiptSaved)
          FilledButton(
            onPressed: _busy ? null : () => Navigator.pop(context, false),
            child: Text(t('Done', 'पूर्ण', 'पूर्ण')),
          )
        else
          FilledButton(
            onPressed: _busy ? null : _retryReceiptCache,
            child: Text(
              t('Save on this phone', 'फोन पर सहेजें', 'फोनवर जतन करा'),
            ),
          ),
      ];
    }
    final question = Map<String, dynamic>.from(state['question'] as Map? ?? {});
    final field = question['field'] as String?;
    final reviewFields = (state['review_fields'] as List? ?? []).cast<String>();
    return [
      _title(
        t(
          'Check your product details',
          'उत्पाद की जानकारी जाँचें',
          'उत्पादनाची माहिती तपासा',
        ),
      ),
      Text(
        t(
          'Suggestions are not confirmed facts. Correct or omit anything uncertain.',
          'सुझाव पक्के तथ्य नहीं हैं। गलत या अनिश्चित जानकारी बदलें या हटाएँ।',
          'सूचना निश्चित तथ्य नाहीत. चुकीची किंवा अनिश्चित माहिती बदला किंवा वगळा.',
        ),
      ),
      const SizedBox(height: 12),
      if (state['studio_url'] is String)
        _studioPreview(state['studio_url'] as String),
      if ((state['story_text'] as String? ?? '').trim().isNotEmpty ||
          (state['voice_transcript'] as String? ?? '').trim().isNotEmpty)
        _card([
          Text(
            t('Your original story', 'आपकी मूल बात', 'तुमची मूळ गोष्ट'),
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          Text(state['story_text'] as String? ?? ''),
          if ((state['voice_transcript'] as String? ?? '').isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              t(
                'Voice transcript (check for mistakes)',
                'आवाज़ का लेखन (गलतियाँ जाँचें)',
                'आवाजाचे लिप्यंतरण (चुका तपासा)',
              ),
            ),
            Text(state['voice_transcript'] as String),
          ],
        ]),
      if (_editGroup == 'identity' ||
          (_editGroup == null && _identity.contains(field)))
        _card([
          _IdentityForm(
            key: ValueKey('identity-${state['revision']}'),
            data: _data,
            categoryOptions: state['category_options'] as Map?,
            domainOptions: state['domain_options'] as List?,
            copy: widget.copy,
            busy: _busy,
            onSubmit: _answer,
          ),
        ])
      else if (_editGroup == 'money' ||
          (_editGroup == null && _money.contains(field)))
        _card([
          _PriceForm(
            key: ValueKey('price-${state['revision']}'),
            data: _data,
            suggestedPrice:
                state['suggested_price_inr'] ??
                (field == 'final_price_inr' ? question['value'] : null),
            stock: state['stock_count'],
            costPaise: state['cost_paise'],
            copy: widget.copy,
            busy: _busy,
            onSubmit: _answer,
          ),
        ])
      else if (_editGroup == 'material' ||
          (field != null && status == 'NEEDS_INPUT'))
        _card([
          _QuestionForm(
            key: ValueKey('question-${state['revision']}-$_editGroup'),
            question: _editGroup == 'material'
                ? {
                    'field': 'materials',
                    'prompt': 'Add or omit material',
                    'optional': true,
                    'value': _data['materials'],
                    'options': <dynamic>[],
                  }
                : question,
            copy: widget.copy,
            busy: _busy,
            onSubmit: _answer,
          ),
        ]),
      _summary({..._data, 'stock_count': state['stock_count']}),
      if (reviewFields.isNotEmpty)
        Text(
          t(
            '${reviewFields.length} details still need attention',
            '${reviewFields.length} जानकारी बाकी हैं',
            '${reviewFields.length} माहिती बाकी आहे',
          ),
        ),
      if (status == 'READY_TO_APPROVE' &&
          _editGroup == null &&
          reviewFields.isEmpty) ...[
        FilledButton(
          onPressed: _busy || (state['studio_url'] != null && !_studioLoaded)
              ? null
              : () => _run(
                  () => widget.api.approve(
                    id,
                    state['revision'] as int,
                    studioReviewed: _studioLoaded,
                  ),
                ),
          child: Text(
            t(
              'Approve & save locally',
              'पुष्टि करके सहेजें',
              'पुष्टी करून जतन करा',
            ),
          ),
        ),
        Text(
          t(
            'Nothing will be submitted to a marketplace.',
            'कुछ भी बाज़ार में नहीं भेजा जाएगा।',
            'काहीही बाजारात पाठवले जाणार नाही.',
          ),
        ),
      ],
      if (_editGroup == null)
        Wrap(
          spacing: 8,
          children: [
            OutlinedButton(
              onPressed: _busy
                  ? null
                  : () => setState(() => _editGroup = 'identity'),
              child: Text(t('Edit details', 'जानकारी बदलें', 'माहिती बदला')),
            ),
            OutlinedButton(
              onPressed: _busy
                  ? null
                  : () => setState(() => _editGroup = 'money'),
              child: Text(
                t(
                  'Edit price & quantity',
                  'कीमत और मात्रा बदलें',
                  'किंमत व संख्या बदला',
                ),
              ),
            ),
            OutlinedButton(
              onPressed: _busy
                  ? null
                  : () => setState(() => _editGroup = 'material'),
              child: Text(t('Edit material', 'सामग्री बदलें', 'साहित्य बदला')),
            ),
          ],
        )
      else
        TextButton(
          onPressed: _busy ? null : () => setState(() => _editGroup = null),
          child: Text(t('Cancel edit', 'बदलाव रद्द करें', 'बदल रद्द करा')),
        ),
    ];
  }

  Widget _summary(Map<String, dynamic> data) => _card([
    Text(
      '${data['product_name'] ?? ''}',
      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
    ),
    if (data['description_en'] != null) Text('${data['description_en']}'),
    if (data['category'] != null) Text('${data['category']}'),
    if ((data['materials'] as List? ?? []).isNotEmpty)
      Text((data['materials'] as List).join(', ')),
    if (data['dimensions'] != null) Text('${data['dimensions']}'),
    if (data['final_price_inr'] != null) Text('₹${data['final_price_inr']}'),
    if (data['stock_count'] != null)
      Text('${data['stock_count']} ${t('items', 'वस्तुएँ', 'वस्तू')}'),
  ]);

  @override
  Widget build(BuildContext context) => PopScope(
    // Do not let the parent edit or save the old draft while its receipt is
    // being committed. Ordinary processing remains resumable and escapable.
    canPop: !(_busy && _state?['status'] == 'APPROVED_LOCAL'),
    child: Scaffold(
      backgroundColor: cream,
      appBar: AppBar(
        backgroundColor: cream,
        foregroundColor: ink,
        title: Text(t('Product listing', 'उत्पाद सूची', 'उत्पादन नोंद')),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: ListView(
              key: ValueKey((
                _state?['revision'],
                _state?['status'],
                _editGroup,
              )),
              padding: const EdgeInsets.all(18),
              children: [
                if (_error != null)
                  _card([
                    Text(_error!, style: const TextStyle(color: Colors.red)),
                    if (!_consentWithdrawn &&
                        _state?['status'] != 'APPROVED_LOCAL')
                      TextButton(
                        onPressed: _busy
                            ? null
                            : () => _run(
                                () => widget.api.startOrResume(
                                  widget.draft,
                                  widget.copy.language,
                                  intakeConfirmed: widget.intakeConfirmed,
                                ),
                              ),
                        child: Text(
                          t('Refresh / reconnect', 'फिर जोड़ें', 'पुन्हा जोडा'),
                        ),
                      ),
                  ]),
                if (_busy && _state != null) const LinearProgressIndicator(),
                if (!_consentWithdrawn) ..._body(),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class _IdentityForm extends StatefulWidget {
  const _IdentityForm({
    super.key,
    required this.data,
    this.categoryOptions,
    this.domainOptions,
    required this.copy,
    required this.busy,
    required this.onSubmit,
  });
  final Map<String, dynamic> data;
  final Map? categoryOptions;
  final List? domainOptions;
  final QuickCopy copy;
  final bool busy;
  final Future<void> Function(Map<String, dynamic>) onSubmit;
  @override
  State<_IdentityForm> createState() => _IdentityFormState();
}

class _IdentityFormState extends State<_IdentityForm> {
  late final name = TextEditingController(
    text: widget.data['product_name'] as String? ?? '',
  );
  late final category = TextEditingController(
    text: widget.data['category'] as String? ?? '',
  );
  late final description = TextEditingController(
    text: widget.data['description_en'] as String? ?? '',
  );
  Map<String, String> get domains {
    final options = widget.domainOptions;
    if (options != null) {
      return _options(options).map(
        (code, label) => MapEntry(
          code,
          listingDomainLabel(code, widget.copy, fallback: label),
        ),
      );
    }
    return Map.fromIterables(pilotDomainCodes, pilotDomainNames(widget.copy));
  }

  late String? domain = domains.containsKey(widget.data['domain_code'])
      ? widget.data['domain_code'] as String
      : null;
  Map<String, String> get categories =>
      _options(widget.categoryOptions?[domain] as List? ?? []);
  bool get validCategory =>
      widget.categoryOptions == null || categories.containsKey(category.text);

  Map<String, String> _options(List options) => {
    for (final option in options.whereType<Map>())
      if (option['value'] is String && option['label'] is String)
        option['value'] as String: option['label'] as String,
  };
  String t(String en, String hi, String mr) => widget.copy.t(en, hi, mr);

  @override
  void dispose() {
    name.dispose();
    category.dispose();
    description.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _input(
        name,
        t('Product name', 'उत्पाद का नाम', 'उत्पादनाचे नाव'),
        widget.busy,
      ),
      DropdownButtonFormField<String>(
        initialValue: domain,
        isExpanded: true,
        decoration: InputDecoration(
          labelText: t('Product group', 'उत्पाद समूह', 'उत्पादन गट'),
          border: const OutlineInputBorder(),
        ),
        items: [
          for (final option in domains.entries)
            DropdownMenuItem(value: option.key, child: Text(option.value)),
        ],
        onChanged: widget.busy
            ? null
            : (value) => setState(() {
                if (domain != value && widget.categoryOptions != null) {
                  category.clear();
                }
                domain = value;
              }),
      ),
      const SizedBox(height: 12),
      if (widget.categoryOptions == null)
        _input(
          category,
          t('Product type', 'उत्पाद का प्रकार', 'उत्पादनाचा प्रकार'),
          widget.busy,
        )
      else ...[
        DropdownButtonFormField<String>(
          // Changing group resets the form field's retained selection.
          key: ValueKey(domain),
          initialValue: validCategory ? category.text : null,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: t(
              'Product type',
              'उत्पाद का प्रकार',
              'उत्पादनाचा प्रकार',
            ),
            border: const OutlineInputBorder(),
          ),
          items: [
            for (final option in categories.entries)
              DropdownMenuItem(value: option.key, child: Text(option.value)),
          ],
          onChanged: widget.busy || domain == null || categories.isEmpty
              ? null
              : (value) => setState(() => category.text = value ?? ''),
        ),
        const SizedBox(height: 12),
      ],
      _input(
        description,
        t('Customer description', 'ग्राहक के लिए विवरण', 'ग्राहकासाठी वर्णन'),
        widget.busy,
        lines: 3,
      ),
      if (description.text.trim().isEmpty)
        TextButton(
          onPressed: widget.busy
              ? null
              : () => setState(() => description.text = name.text),
          child: Text(
            t(
              'Use only the product name',
              'केवल उत्पाद का नाम उपयोग करें',
              'फक्त उत्पादनाचे नाव वापरा',
            ),
          ),
        ),
      FilledButton(
        onPressed: widget.busy || domain == null || !validCategory
            ? null
            : () {
                FocusScope.of(context).unfocus();
                unawaited(
                  widget.onSubmit({
                    'product_name': name.text,
                    'category': category.text,
                    'domain_code': domain,
                    'description_en': description.text,
                  }),
                );
              },
        child: Text(
          t(
            'Confirm these details',
            'इस जानकारी की पुष्टि करें',
            'या माहितीची पुष्टी करा',
          ),
        ),
      ),
    ],
  );
}

Widget _input(
  TextEditingController controller,
  String label,
  bool busy, {
  int lines = 1,
  bool numeric = false,
}) => Padding(
  padding: const EdgeInsets.only(bottom: 12),
  child: TextField(
    controller: controller,
    enabled: !busy,
    maxLines: lines,
    keyboardType: numeric
        ? const TextInputType.numberWithOptions(decimal: true)
        : TextInputType.text,
    decoration: InputDecoration(
      labelText: label,
      border: const OutlineInputBorder(),
    ),
  ),
);

class _PriceForm extends StatefulWidget {
  const _PriceForm({
    super.key,
    required this.data,
    this.stock,
    this.costPaise,
    this.suggestedPrice,
    required this.copy,
    required this.busy,
    required this.onSubmit,
  });
  final Map<String, dynamic> data;
  final dynamic stock;
  final dynamic costPaise;
  final dynamic suggestedPrice;
  final QuickCopy copy;
  final bool busy;
  final Future<void> Function(Map<String, dynamic>) onSubmit;
  @override
  State<_PriceForm> createState() => _PriceFormState();
}

class _PriceFormState extends State<_PriceForm> {
  bool get hasSuggestion =>
      widget.data['final_price_inr'] == null && widget.suggestedPrice != null;
  late final price = TextEditingController(
    text:
        (widget.data['final_price_inr'] ?? widget.suggestedPrice)?.toString() ??
        '',
  );
  late final stock = TextEditingController(
    text: widget.stock?.toString() ?? '',
  );
  late final cost = TextEditingController(
    text: widget.costPaise is num ? '${widget.costPaise / 100}' : '',
  );
  String t(String en, String hi, String mr) => widget.copy.t(en, hi, mr);
  @override
  void dispose() {
    price.dispose();
    stock.dispose();
    cost.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (hasSuggestion)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Text(
            t(
              'Suggested price from your story. Check or change it before confirming.',
              'आपकी बात से सुझाई गई कीमत। पुष्टि से पहले जाँचें या बदलें।',
              'तुमच्या गोष्टीवरून सुचवलेली किंमत. पुष्टीपूर्वी तपासा किंवा बदला.',
            ),
          ),
        ),
      _input(
        price,
        t('Selling price (₹)', 'बिक्री मूल्य (₹)', 'विक्री किंमत (₹)'),
        widget.busy,
        numeric: true,
      ),
      _input(
        stock,
        t('Available quantity', 'उपलब्ध मात्रा', 'उपलब्ध संख्या'),
        widget.busy,
        numeric: true,
      ),
      _input(
        cost,
        t(
          'Your total cost (optional)',
          'आपकी लागत (वैकल्पिक)',
          'तुमचा खर्च (ऐच्छिक)',
        ),
        widget.busy,
        numeric: true,
      ),
      FilledButton(
        onPressed: widget.busy
            ? null
            : () {
                final enteredPrice = ListingDraft.normalizeDigits(price.text)
                    .trim();
                final enteredStock = ListingDraft.normalizeDigits(stock.text)
                    .trim();
                final enteredCost = ListingDraft.normalizeDigits(cost.text)
                    .trim();
                final paise = ListingDraft.paise(enteredPrice);
                final validStock =
                    RegExp(r'^\d{1,6}$').hasMatch(enteredStock) &&
                    (int.tryParse(enteredStock) ?? 0) > 0;
                if (paise == null ||
                    paise <= 0 ||
                    !validStock ||
                    (enteredCost.isNotEmpty &&
                        ListingDraft.paise(enteredCost) == null)) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        t(
                          'Enter a valid price and positive quantity before confirming.',
                          'पुष्टि से पहले सही कीमत और मात्रा भरें।',
                          'पुष्टीपूर्वी योग्य किंमत आणि संख्या भरा.',
                        ),
                      ),
                    ),
                  );
                  return;
                }
                FocusScope.of(context).unfocus();
                unawaited(
                  widget.onSubmit({
                    'final_price_inr': enteredPrice,
                    'stock_count': enteredStock,
                    'cost_inr': enteredCost,
                  }),
                );
              },
        child: Text(
          t(
            'Confirm price & quantity',
            'कीमत और मात्रा पुष्टि करें',
            'किंमत व संख्या पुष्टी करा',
          ),
        ),
      ),
    ],
  );
}

class _QuestionForm extends StatefulWidget {
  const _QuestionForm({
    super.key,
    required this.question,
    required this.copy,
    required this.busy,
    required this.onSubmit,
  });
  final Map<String, dynamic> question;
  final QuickCopy copy;
  final bool busy;
  final Future<void> Function(Map<String, dynamic>) onSubmit;
  @override
  State<_QuestionForm> createState() => _QuestionFormState();
}

class _QuestionFormState extends State<_QuestionForm> {
  late final input = TextEditingController(
    text: switch (widget.question['value']) {
      List values => values.join(', '),
      Map value => value['raw_text']?.toString() ?? '',
      Object value => value.toString(),
      null => '',
    },
  );
  String get field => widget.question['field'] as String;
  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        '${widget.question['prompt']}',
        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
      ),
      const SizedBox(height: 8),
      for (final option in widget.question['options'] as List? ?? [])
        OutlinedButton(
          onPressed: widget.busy
              ? null
              : () => widget.onSubmit({field: option['value']}),
          child: Text('${option['label']}'),
        ),
      if (field != 'certification_seals') ...[
        _input(
          input,
          widget.copy.t('Your answer', 'आपका उत्तर', 'तुमचे उत्तर'),
          widget.busy,
        ),
        FilledButton(
          onPressed: widget.busy
              ? null
              : () => widget.onSubmit({field: input.text}),
          child: Text(widget.copy.t('Confirm', 'पुष्टि करें', 'पुष्टी करा')),
        ),
        if (widget.question['optional'] == true &&
            (widget.question['options'] as List? ?? []).isEmpty)
          TextButton(
            onPressed: widget.busy
                ? null
                : () => widget.onSubmit({field: null}),
            child: Text(widget.copy.t('Omit detail', 'छोड़ें', 'वगळा')),
          ),
      ],
    ],
  );
}
