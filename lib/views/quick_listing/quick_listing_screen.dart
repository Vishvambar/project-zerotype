import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:uuid/uuid.dart';

import '../../services/audio_service.dart';
import 'listing_draft.dart';
import 'listing_store.dart';
import 'listing_session_api.dart';
import 'connected_listing_screen.dart';
import 'quick_listing_copy.dart';

const cream = Color(0xFFF8F4E9);
const ink = Color(0xFF182B2C);
const teal = Color(0xFF175B53);
const clay = Color(0xFFA3442E);

/// Capture, optional artisan story, review and explicit local approval.
/// Default offline preview; an explicitly configured private pilot can connect.
class QuickListingScreen extends StatefulWidget {
  const QuickListingScreen({
    super.key,
    required this.draft,
    required this.store,
    required this.copy,
    this.audio,
    this.connectedApi,
    this.endpoint = listingApiEndpoint,
    this.startAtCapture = false,
    this.pickPhoto,
  });
  final ListingDraft draft;
  final ListingStore store;
  final QuickCopy copy;
  final AudioService? audio;
  final ListingSessionApi? connectedApi;
  final String endpoint;
  final bool startAtCapture;
  final Future<XFile?> Function(ImageSource)? pickPhoto;
  @override
  State<QuickListingScreen> createState() => _QuickListingScreenState();
}

class _QuickListingScreenState extends State<QuickListingScreen> {
  late final ListingDraft draft = widget.draft;
  QuickCopy get copy => widget.copy;
  String t(String en, String hi, String mr) => copy.t(en, hi, mr);
  late final _audio = widget.audio ?? AudioService();
  late final TextEditingController _description = TextEditingController(
    text: draft.artisanDescription,
  );
  final _picker = ImagePicker();
  late final TextEditingController _name = TextEditingController(
    text: draft.name,
  );
  late final TextEditingController _material = TextEditingController(
    text: draft.material,
  );
  late final TextEditingController _size = TextEditingController(
    text: draft.size,
  );
  late final TextEditingController _price = TextEditingController(
    text: draft.price,
  );
  late final TextEditingController _cost = TextEditingController(
    text: draft.cost,
  );
  late final TextEditingController _stock = TextEditingController(
    text: draft.stock,
  );
  int _step = 0;
  int? _reviewedRevision;
  bool _busy = false;
  bool _recording = false;
  bool _playing = false;
  bool _saved = false;
  String? _error;
  Timer? _recordingLimit;
  bool _manualOnly = false;
  bool _cameraSettingsNeeded = false;
  bool get _canConnect =>
      !kIsWeb &&
      !draft.demo &&
      (widget.connectedApi != null || widget.endpoint.isNotEmpty);

  @override
  void initState() {
    super.initState();
    if (draft.connectedSessionId != null) {
      _step = 2;
    } else if (draft.approved) {
      _step = 3;
      _reviewedRevision = draft.revision;
      _saved = true;
    } else if (!widget.startAtCapture &&
        (draft.photos.isNotEmpty || draft.demo)) {
      _step = draft.storyStepCompleted ? 2 : 1;
    }
  }

  @override
  void dispose() {
    _recordingLimit?.cancel();
    unawaited(_audio.dispose());
    for (final controller in [
      _description,
      _name,
      _material,
      _size,
      _price,
      _cost,
      _stock,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  /// Save each field edit to a stable draft ID; report rather than hide storage failure.
  Future<bool> _persist() async {
    try {
      await widget.store.save(draft);
      return true;
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = t(
            'Could not save on this device. Try again.',
            'इस डिवाइस पर सहेज नहीं पाए। फिर कोशिश करें।',
            'या डिव्हाइसवर जतन झाले नाही. पुन्हा प्रयत्न करा.',
          ),
        );
      }
      return false;
    }
  }

  void _edit(VoidCallback change) {
    setState(() {
      change();
      if (_step <= 1) draft.connectedSessionId = null;
      draft.changed();
      _saved = false;
      _error = null;
    });
    unawaited(_persist());
  }

  Future<void> _pick(ImageSource source) async {
    if (draft.demo || _busy || _recording || draft.photos.length >= 3) return;
    setState(() {
      _busy = true;
      _error = null;
      _cameraSettingsNeeded = false;
    });
    final store = widget.store;
    var journaled = false;
    try {
      if (source == ImageSource.camera &&
          !kIsWeb &&
          defaultTargetPlatform == TargetPlatform.android &&
          widget.pickPhoto == null) {
        final permission = await Permission.camera.request();
        if (!mounted) return;
        if (!permission.isGranted) {
          setState(() {
            _cameraSettingsNeeded = permission.isPermanentlyDenied;
            _error = t(
              'Allow camera access, or choose a photo from Gallery.',
              'कैमरे की अनुमति दें या गैलरी से फोटो चुनें।',
              'कॅमेऱ्याला परवानगी द्या किंवा गॅलरीतून फोटो निवडा.',
            );
          });
          return;
        }
      }
      await store.beginPhotoPick(draft);
      journaled = true;
      final file =
          await (widget.pickPhoto?.call(source) ??
              _picker.pickImage(source: source));
      if (!mounted) return; // Home restores a lost photo against the journal.
      if (file == null) {
        setState(
          () => _error = t(
            'No photo was returned. Try again or choose from Gallery.',
            'फोटो वापस नहीं आई। फिर कोशिश करें या गैलरी से चुनें।',
            'फोटो मिळाला नाही. पुन्हा प्रयत्न करा किंवा गॅलरीतून निवडा.',
          ),
        );
        return;
      }
      await store.finishPhotoPick(draft, file);
      if (mounted) {
        setState(() {
          _saved = false;
          _error = null;
        });
      }
    } on FormatException {
      if (mounted) {
        setState(
          () => _error = t(
            'Use a readable JPEG, PNG or WebP photo under 20 MB.',
            '20 MB से छोटी JPEG, PNG या WebP फोटो चुनें।',
            '20 MB पेक्षा लहान JPEG, PNG किंवा WebP फोटो निवडा.',
          ),
        );
      }
    } on PlatformException {
      if (mounted) {
        setState(
          () => _error = t(
            'Camera or gallery could not return the photo. Check permissions and try again.',
            'कैमरा या गैलरी फोटो नहीं दे सकी। अनुमति जाँचें और फिर कोशिश करें।',
            'कॅमेरा किंवा गॅलरीने फोटो दिला नाही. परवानगी तपासून पुन्हा प्रयत्न करा.',
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = t(
            'Could not import or save the photo. Try again.',
            'फोटो खोल या सहेज नहीं पाए। फिर कोशिश करें।',
            'फोटो उघडता किंवा जतन करता आला नाही. पुन्हा प्रयत्न करा.',
          ),
        );
      }
    } finally {
      if (mounted) {
        // If Android destroyed this activity, leave the journal for the new one.
        if (journaled) {
          try {
            await store.clearPhotoPick(draft.id);
          } catch (_) {
            // A saved newer draft prevents duplicate import during recovery.
          }
        }
        if (mounted) setState(() => _busy = false);
      }
    }
  }

  Future<void> _toggleRecording() async {
    if (draft.demo || _busy || _playing) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_recording) {
        _recordingLimit?.cancel();
        final path = await _audio.stopRecording();
        if (path != null && path.isNotEmpty) {
          final retained = await widget.store.retainVoice(draft.id, path);
          if (mounted) _edit(() => draft.voicePath = retained);
        } else {
          throw StateError('No recording was produced');
        }
        if (mounted) setState(() => _recording = false);
      } else {
        await _audio.startRecording();
        if (mounted) {
          setState(() => _recording = true);
          _recordingLimit = Timer(const Duration(minutes: 2), () {
            if (mounted && _recording) unawaited(_toggleRecording());
          });
        }
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _recording = false;
          _error = t(
            'Could not record voice. Try again or write your description.',
            'रिकॉर्डिंग नहीं हुई। फिर कोशिश करें या विवरण लिखें।',
            'आवाज रेकॉर्ड झाला नाही. पुन्हा प्रयत्न करा किंवा वर्णन लिहा.',
          );
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _playVoice() async {
    if (_playing || draft.voicePath == null || _recording) return;
    setState(() => _playing = true);
    try {
      await _audio.playFile(draft.voicePath!);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = t(
            'Recording could not be played.',
            'रिकॉर्डिंग नहीं चल पाई।',
            'रेकॉर्डिंग वाजवता आली नाही.',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _playing = false);
    }
  }

  /// Require a real photo unless in the explicitly labelled example.
  Future<void> _next() async {
    if (_busy || _recording || _playing) return;
    if (_step == 0 && draft.photos.isEmpty && !draft.demo) {
      setState(() => _error = _issueText(ListingIssue.photo));
      return;
    }
    if ((_step == 1 && _canConnect && !_manualOnly) ||
        (_step == 2 && draft.connectedSessionId != null)) {
      await _openConnected();
      return;
    }
    if (_step == 2 && draft.issues.isNotEmpty) {
      setState(() => _error = _issueText(draft.issues.first));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    if (_step == 1 && !draft.storyStepCompleted) {
      draft.storyStepCompleted = true;
      draft.changed();
    }
    FocusScope.of(context).unfocus();
    final stored = await _persist();
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (stored) {
        _step++;
        if (_step == 3) _reviewedRevision = draft.revision;
      }
    });
  }

  Future<void> _openConnected() async {
    if (!_canConnect || _busy || _recording || _playing) {
      if (!_canConnect) {
        setState(
          () => _error = t(
            'Reconnect to your private server to resume this listing.',
            'इस सूची को जारी रखने के लिए अपने निजी सर्वर से जुड़ें।',
            'ही नोंद सुरू ठेवण्यासाठी खाजगी सर्व्हरशी जोडा.',
          ),
        );
      }
      return;
    }
    // Explicit opt-in before a single byte of original media is sent.
    ListingSessionApi? api = widget.connectedApi;
    bool intakeConfirmed = false;
    if (api?.isMerchant == true) {
      final allowed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text(
            t(
              'Send to AI for review?',
              'जाँच के लिए AI को भेजें?',
              'तपासणीसाठी AI कडे पाठवायचे?',
            ),
          ),
          content: Text(
            api?.isSupabaseMerchant == true
                ? t(
                    'Your original photos, written story and any recording will be stored privately in BazaarSetu’s cloud storage and sent to the AI listing service. Audio may be processed by a transcription provider. Avoid faces, addresses and personal documents. Nothing is published until you approve and request publishing. Cancel to keep the draft only on this device.',
                    'आपकी मूल तस्वीरें, लिखी कहानी और रिकॉर्डिंग BazaarSetu के निजी क्लाउड स्टोरेज में रखी जाएँगी और AI सूची सेवा को भेजी जाएँगी। आवाज़ लिप्यंतरण प्रदाता द्वारा संसाधित हो सकती है। चेहरे, पते और निजी दस्तावेज़ न भेजें। आपकी पुष्टि और अनुरोध के बिना कुछ प्रकाशित नहीं होगा। रद्द करके ड्राफ्ट इस डिवाइस पर रखें।',
                    'मूळ फोटो, लिखित कथा आणि ध्वनिमुद्रण BazaarSetu च्या खाजगी क्लाउड स्टोरेजमध्ये साठवले जातील आणि AI नोंदणी सेवेकडे पाठवले जातील. आवाजासाठी लिप्यंतरण सेवा वापरली जाऊ शकते. चेहरे, पत्ते आणि वैयक्तिक कागदपत्रे पाठवू नका. तुमच्या पुष्टी आणि विनंतीशिवाय काहीही प्रसिद्ध होणार नाही. रद्द करून मसुदा या डिव्हाइसवर ठेवा.',
                  )
                : t(
                    'Your product photos, written story and any recording will go to the secure listing service to prepare your product details and image. The voice recording may be processed by its transcription provider. Avoid faces, addresses and personal documents. Nothing is published until you approve and request publishing. You can cancel and keep your draft on this device.',
                    'उत्पाद की तस्वीरें, आपकी लिखी बात और रिकॉर्डिंग उत्पाद की जानकारी और फोटो तैयार करने के लिए सुरक्षित सूची सेवा को भेजी जाएँगी। आवाज़ लिप्यंतरण प्रदाता द्वारा संसाधित हो सकती है। चेहरे, पते और निजी दस्तावेज़ न भेजें। आपकी पुष्टि और प्रकाशन अनुरोध के बिना कुछ प्रकाशित नहीं होगा। आप रद्द करके ड्राफ्ट इस डिवाइस पर रख सकते हैं।',
                    'उत्पादनाचे फोटो, तुमची लिखित कथा आणि ध्वनिमुद्रण उत्पादनाची माहिती व फोटो तयार करण्यासाठी सुरक्षित नोंदणी सेवेकडे पाठवले जातील. आवाजासाठी लिप्यंतरण सेवा वापरली जाऊ शकते. चेहरे, पत्ते व वैयक्तिक कागदपत्रे पाठवू नका. तुमची पुष्टी व प्रसिद्धीची विनंती केल्याशिवाय काहीही प्रसिद्ध होणार नाही. रद्द करून मसुदा या डिव्हाइसवर ठेवू शकता.',
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(
                t('Keep draft here', 'ड्राफ्ट यहीं रखें', 'मसुदा इथे ठेवा'),
              ),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(t('Send to AI', 'AI को भेजें', 'AI कडे पाठवा')),
            ),
          ],
        ),
      );
      if (allowed != true || !mounted) return;
      intakeConfirmed = true;
    }
    if (api == null) {
      final controller = TextEditingController();
      final key = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text(
            t(
              'Connect to private AI server',
              'निजी AI सर्वर से जुड़ें',
              'खाजगी AI सर्व्हरशी जोडा',
            ),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                t(
                  'Your original photos and description go to the configured development server. Voice may use its configured transcription provider. Nothing is published. Use test data only.',
                  'मूल फोटो और विवरण निजी विकास सर्वर पर जाएँगे। आवाज़ उसके ट्रांसक्रिप्शन प्रदाता का उपयोग कर सकती है। कुछ भी प्रकाशित नहीं होगा। केवल परीक्षण डेटा उपयोग करें।',
                  'मूळ फोटो व वर्णन खाजगी विकास सर्व्हरवर जातील. आवाजासाठी त्याचा लिप्यंतरण प्रदाता वापरला जाऊ शकतो. काहीही प्रकाशित होणार नाही. फक्त चाचणी डेटा वापरा.',
                ),
              ),
              const SizedBox(height: 10),
              Text(
                widget.endpoint,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: controller,
                obscureText: true,
                decoration: InputDecoration(
                  labelText: t(
                    'Server key (if required)',
                    'सर्वर कुंजी',
                    'सर्व्हर की',
                  ),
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
              onPressed: () => Navigator.pop(context, controller.text),
              child: Text(t('Connect', 'जोड़ें', 'जोडा')),
            ),
          ],
        ),
      );
      // The controller is released after the dialog transition; no secret is persisted.
      unawaited(
        Future<void>.delayed(
          const Duration(milliseconds: 350),
          controller.dispose,
        ),
      );
      if (key == null || !mounted) return;
      try {
        api = ListingSessionApi(widget.endpoint, apiKey: key.trim());
      } catch (_) {
        setState(() => _error = 'Invalid private server configuration.');
        return;
      }
    }
    final activeApi = api;
    if (!mounted) {
      if (widget.connectedApi == null) activeApi.close();
      return;
    }
    if (draft.connectedSessionId == null) {
      draft.changed();
      draft.connectedSessionId = const Uuid().v4();
      draft.storyStepCompleted = true;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final stored = await _persist();
    if (!mounted) {
      if (widget.connectedApi == null) activeApi.close();
      return;
    }
    setState(() => _busy = false);
    if (!stored) {
      if (widget.connectedApi == null) activeApi.close();
      return;
    }
    final retake = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => ConnectedListingScreen(
          api: activeApi,
          draft: draft,
          store: widget.store,
          copy: copy,
          intakeConfirmed: intakeConfirmed,
        ),
      ),
    );
    if (widget.connectedApi == null) activeApi.close();
    if (!mounted) return;
    if (retake == true) {
      _edit(() => draft.connectedSessionId = null);
      setState(() => _step = 0);
    } else if (draft.connectedReceipt != null) {
      // Server approval was cached locally; leave the existing catalog screen
      // to display the saved receipt rather than invoking offline approval.
      await _saveAndExit();
    } else {
      setState(() => _step = 2);
    }
  }

  /// Store only the exact confirmed local version. Never invoke legacy publish.
  Future<void> _approve() async {
    if (_busy || _saved || _playing) return;
    if (_reviewedRevision == null || !draft.approve(_reviewedRevision!)) {
      setState(() {
        _step = 2;
        _error = t(
          'Details changed. Review them again.',
          'जानकारी बदली है। दोबारा जाँचें।',
          'माहिती बदलली आहे. पुन्हा तपासा.',
        );
      });
      return;
    }
    setState(() => _busy = true);
    final stored = await _persist();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _saved = stored;
      if (!stored) draft.approvedRevision = null;
    });
  }

  Future<void> _saveAndExit() async {
    if (_busy || _recording || _playing) return;
    setState(() => _busy = true);
    final stored = await _persist();
    if (!mounted) return;
    setState(() => _busy = false);
    if (stored) Navigator.of(context).pop();
  }

  String _issueText(ListingIssue issue) {
    switch (issue) {
      case ListingIssue.photo:
        return t(
          'Add a photo of this product.',
          'इस उत्पाद की फोटो जोड़ें।',
          'या उत्पादनाचा फोटो जोडा.',
        );
      case ListingIssue.materialConflict:
        return t(
          'Two possible materials. Choose the correct one or save without guessing.',
          'दो संभावित सामग्री हैं। सही चुनें या बिना अनुमान के सहेजें।',
          'दोन शक्य साहित्य. योग्य निवडा किंवा अंदाज न लावता जतन करा.',
        );
      case ListingIssue.name:
        return t(
          'What is this product called?',
          'इस उत्पाद का नाम क्या है?',
          'या उत्पादनाचे नाव काय आहे?',
        );
      case ListingIssue.price:
        return t(
          'Enter a selling price greater than ₹0.',
          '₹0 से अधिक बिक्री मूल्य भरें।',
          '₹0 पेक्षा जास्त विक्री किंमत भरा.',
        );
      case ListingIssue.cost:
        return t(
          'Enter a valid cost, or leave it blank.',
          'सही लागत भरें या खाली छोड़ें।',
          'योग्य खर्च भरा किंवा रिकामा ठेवा.',
        );
      case ListingIssue.belowCost:
        return t(
          'Price is below the cost you entered. Check both amounts.',
          'कीमत आपकी लागत से कम है। दोनों राशियाँ जाँचें।',
          'किंमत तुमच्या खर्चापेक्षा कमी आहे. दोन्ही रकमा तपासा.',
        );
      case ListingIssue.stock:
        return t(
          'How many items are ready to sell?',
          'कितनी वस्तुएँ बिक्री के लिए तैयार हैं?',
          'विक्रीसाठी किती वस्तू तयार आहेत?',
        );
      case ListingIssue.zeroStock:
        return t(
          'No stock available. Save as a draft until stock is ready.',
          'स्टॉक नहीं है। स्टॉक तैयार होने तक ड्राफ्ट सहेजें।',
          'साठा उपलब्ध नाही. साठा येईपर्यंत मसुदा जतन करा.',
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final titles = [
      t('Capture', 'फोटो', 'फोटो'),
      t('Story', 'कहानी', 'कथा'),
      t('Review', 'जाँचें', 'तपासा'),
      t('Confirm', 'पुष्टि', 'पुष्टी'),
    ];
    return PopScope(
      canPop: !_busy && !_recording && !_playing,
      child: Scaffold(
        backgroundColor: cream,
        appBar: AppBar(
          backgroundColor: cream,
          foregroundColor: ink,
          elevation: 0,
          leading: BackButton(
            onPressed: _busy || _recording || _playing
                ? null
                : () {
                    if (_step > 0 && !_saved) {
                      setState(() {
                        _step--;
                        _reviewedRevision = null;
                        _error = null;
                      });
                    } else {
                      unawaited(_saveAndExit());
                    }
                  },
          ),
          title: Text(t('New product', 'नया उत्पाद', 'नवीन उत्पादन')),
          actions: [
            TextButton(
              onPressed: _busy || _recording || _playing ? null : _saveAndExit,
              child: Text(t('Save & exit', 'सहेजें', 'जतन करा')),
            ),
          ],
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 600),
              child: ListView(
                key: ValueKey(_step),
                padding: const EdgeInsets.fromLTRB(18, 8, 18, 24),
                children: [
                  Row(
                    children: List.generate(
                      titles.length,
                      (index) => Expanded(
                        child: Column(
                          children: [
                            Container(
                              height: 5,
                              margin: const EdgeInsets.symmetric(horizontal: 3),
                              decoration: BoxDecoration(
                                color: index <= _step
                                    ? teal
                                    : const Color(0xFFDAD8CC),
                                borderRadius: BorderRadius.circular(5),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              '${index + 1}. ${titles[index]}',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: ink,
                                fontWeight: index == _step
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 22),
                  if (draft.demo)
                    _notice(
                      t(
                        'Example only • no real product or marketplace activity',
                        'सिर्फ उदाहरण • असली उत्पाद नहीं',
                        'फक्त उदाहरण • खरे उत्पादन नाही',
                      ),
                      Icons.science_outlined,
                    ),
                  if (_error != null)
                    _notice(_error!, Icons.error_outline, warning: true),
                  if (_step == 0) ..._capture(),
                  if (_step == 1) ..._story(),
                  if (_step == 2 && draft.connectedSessionId != null)
                    ..._connectedResume()
                  else if (_step == 2)
                    ..._review(),
                  if (_step == 3) ..._confirm(),
                ],
              ),
            ),
          ),
        ),
        bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
            child: Center(
              heightFactor: 1,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 600),
                child: SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: teal,
                      foregroundColor: Colors.white,
                    ),
                    onPressed: _busy || _recording || _playing
                        ? null
                        : _saved
                        ? _saveAndExit
                        : _step == 3
                        ? _approve
                        : _next,
                    child: _busy
                        ? const SizedBox.square(
                            dimension: 24,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : Text(_nextLabel()),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool get _hasStory =>
      draft.voicePath != null || draft.artisanDescription.trim().isNotEmpty;

  String _nextLabel() {
    if (_saved) return t('Back to home', 'होम पर जाएँ', 'मुख्य पानावर जा');
    if (_step == 0) {
      return t('Tell your story', 'अपनी बात बताएँ', 'तुमची गोष्ट सांगा');
    }
    if (_step == 1) {
      if (_canConnect && !_manualOnly) {
        return t('Prepare with AI', 'AI से तैयार करें', 'AI ने तयार करा');
      }
      return _hasStory
          ? t('Review details', 'जानकारी जाँचें', 'माहिती तपासा')
          : t('Skip for now', 'अभी छोड़ें', 'आत्ता वगळा');
    }
    if (_step == 2) {
      if (draft.connectedSessionId != null) {
        return t('Resume AI listing', 'AI सूची जारी रखें', 'AI नोंद सुरू ठेवा');
      }
      return t('See final product', 'अंतिम उत्पाद देखें', 'अंतिम उत्पादन पहा');
    }
    return t(
      'Approve & save locally',
      'पुष्टि करके सहेजें',
      'पुष्टी करून जतन करा',
    );
  }

  Widget _heading(String title, String subtitle) => Padding(
    padding: const EdgeInsets.only(bottom: 18),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(
            fontSize: 28,
            height: 1.15,
            fontWeight: FontWeight.w800,
            color: ink,
          ),
        ),
        const SizedBox(height: 8),
        Text(subtitle, style: const TextStyle(fontSize: 15, color: ink)),
      ],
    ),
  );

  Widget _notice(String value, IconData icon, {bool warning = false}) =>
      Container(
        margin: const EdgeInsets.only(bottom: 14),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: warning ? const Color(0xFFFFEADD) : const Color(0xFFE5EEE5),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: warning ? clay : teal),
            const SizedBox(width: 10),
            Expanded(
              child: Text(value, style: const TextStyle(color: ink)),
            ),
          ],
        ),
      );

  Widget _card(List<Widget> children) => Container(
    padding: const EdgeInsets.all(16),
    margin: const EdgeInsets.only(bottom: 16),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(20),
      border: Border.all(color: const Color(0xFFE4DFD0)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    ),
  );

  Widget _photo(ListingPhoto photo, {double height = 150}) => ClipRRect(
    borderRadius: BorderRadius.circular(12),
    child: Image.memory(
      photo.bytes,
      height: height,
      fit: BoxFit.contain,
      errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
    ),
  );

  List<Widget> _capture() => [
    _heading(
      t('Show your product', 'अपना उत्पाद दिखाएँ', 'तुमचे उत्पादन दाखवा'),
      t(
        'One clear photo is enough to start. Next, tell us about your product.',
        'शुरू करने के लिए एक साफ़ फोटो काफी है। फिर अपने उत्पाद के बारे में बताएँ।',
        'सुरुवातीला एक स्पष्ट फोटो पुरेसा आहे. नंतर उत्पादनाबद्दल सांगा.',
      ),
    ),
    _card([
      if (draft.photos.isEmpty)
        Container(
          height: 160,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: cream,
            borderRadius: BorderRadius.circular(16),
          ),
          child: const Icon(Icons.add_a_photo_outlined, size: 72, color: teal),
        ),
      for (final photo in draft.photos) ...[
        _photo(photo),
        if (photo.small)
          _notice(
            t(
              'Small image; a clearer photo may help.',
              'छोटी फोटो है; स्पष्ट फोटो चुनें।',
              'छोटा फोटो आहे; स्पष्ट फोटो निवडा.',
            ),
            Icons.info_outline,
            warning: true,
          ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: _busy || _recording || _playing
                ? null
                : () => _edit(() => draft.photos.remove(photo)),
            icon: const Icon(Icons.remove_circle_outline),
            label: Text(
              t('Remove from draft', 'ड्राफ्ट से हटाएँ', 'मसुद्यातून काढा'),
            ),
          ),
        ),
      ],
      const SizedBox(height: 10),
      Text(
        t(
          '${draft.photos.length}/3 photos • originals stay local',
          '${draft.photos.length}/3 फोटो • डिवाइस पर',
          '${draft.photos.length}/3 फोटो • डिव्हाइसवर',
        ),
        style: const TextStyle(color: ink),
      ),
      const SizedBox(height: 10),
      OutlinedButton.icon(
        onPressed: draft.demo || _busy || _recording || draft.photos.length >= 3
            ? null
            : () => _pick(ImageSource.camera),
        icon: const Icon(Icons.camera_alt_outlined),
        label: Text(t('Take photo', 'फोटो लें', 'फोटो घ्या')),
        style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
      ),
      if (_cameraSettingsNeeded)
        TextButton(
          onPressed: () => openAppSettings(),
          child: Text(
            t(
              'Open camera permission settings',
              'कैमरा अनुमति सेटिंग खोलें',
              'कॅमेरा परवानगी सेटिंग उघडा',
            ),
          ),
        ),
      OutlinedButton.icon(
        onPressed: draft.demo || _busy || _recording || draft.photos.length >= 3
            ? null
            : () => _pick(ImageSource.gallery),
        icon: const Icon(Icons.photo_library_outlined),
        label: Text(
          t('Choose from gallery', 'गैलरी से चुनें', 'गॅलरीमधून निवडा'),
        ),
        style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
      ),
      if (kIsWeb)
        Text(
          t(
            'Browser saves review thumbnails only, not full original images.',
            'ब्राउज़र केवल छोटी समीक्षा फोटो सहेजता है।',
            'ब्राउझर फक्त लहान समीक्षा फोटो जतन करतो.',
          ),
        ),
    ]),
  ];

  // The artisan's own account is encouraged, never a mandatory interview.
  List<Widget> _story() => [
    _heading(
      t(
        'Tell us about your product',
        'अपने उत्पाद के बारे में बताएँ',
        'तुमच्या उत्पादनाबद्दल सांगा',
      ),
      t(
        'Your words make your craft unique. Speak naturally in your own language.',
        'आपके शब्द आपकी कला को खास बनाते हैं। अपनी भाषा में सहजता से बोलें।',
        'तुमचे शब्द तुमची कला खास बनवतात. तुमच्या भाषेत सहज बोला.',
      ),
    ),
    _card([
      FilledButton.icon(
        key: const ValueKey('story-record'),
        onPressed: draft.demo || _busy || _playing ? null : _toggleRecording,
        icon: Icon(
          _recording ? Icons.stop_circle_outlined : Icons.mic_none,
          size: 30,
        ),
        label: Text(
          _recording
              ? t('Stop recording', 'रिकॉर्डिंग रोकें', 'रेकॉर्डिंग थांबवा')
              : draft.voicePath == null
              ? t(
                  'Record my story',
                  'अपनी बात रिकॉर्ड करें',
                  'माझी गोष्ट रेकॉर्ड करा',
                )
              : t('Record again', 'फिर रिकॉर्ड करें', 'पुन्हा रेकॉर्ड करा'),
        ),
        style: FilledButton.styleFrom(
          backgroundColor: _recording ? clay : teal,
          foregroundColor: Colors.white,
          minimumSize: const Size.fromHeight(64),
        ),
      ),
      if (_recording)
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Text(
            t(
              'Recording • up to 2 minutes',
              'रिकॉर्डिंग • 2 मिनट तक',
              'रेकॉर्डिंग • २ मिनिटांपर्यंत',
            ),
          ),
        ),
      if (draft.voicePath != null && !_recording) ...[
        const SizedBox(height: 8),
        _voicePlayback(),
        TextButton(
          onPressed: _busy || _playing
              ? null
              : () => _edit(() => draft.voicePath = null),
          child: Text(
            t('Remove recording', 'रिकॉर्डिंग हटाएँ', 'रेकॉर्डिंग काढा'),
          ),
        ),
      ],
      const SizedBox(height: 16),
      Text(
        t(
          'What would you tell a customer?',
          'ग्राहक को क्या बताएँगे?',
          'ग्राहकाला काय सांगाल?',
        ),
        style: const TextStyle(
          fontSize: 19,
          fontWeight: FontWeight.bold,
          color: ink,
        ),
      ),
      const SizedBox(height: 8),
      Text(
        t(
          'You can talk about how you made it, what makes it special, its materials or price. Share only what you know.',
          'कैसे बनाया, क्या खास है, सामग्री या कीमत बताएँ। केवल वही बताएँ जो जानते हैं।',
          'कसे बनवले, काय खास आहे, साहित्य किंवा किंमत सांगा. जे माहीत आहे तेच सांगा.',
        ),
      ),

      const SizedBox(height: 8),
      Text(
        _canConnect
            ? t(
                'Your recording stays private until you choose connected processing.',
                'निजी सर्वर से जुड़ने तक रिकॉर्डिंग आपके डिवाइस पर है।',
                'खाजगी सर्व्हरशी जोडण्यापर्यंत रेकॉर्डिंग तुमच्या डिव्हाइसवर आहे.',
              )
            : t(
                'Your recording is kept as source evidence. Automatic transcription is not connected yet.',
                'रिकॉर्डिंग मूल जानकारी के रूप में रखी जाती है। अभी अपने-आप लिखने की सुविधा नहीं जुड़ी है।',
                'रेकॉर्डिंग मूळ माहिती म्हणून ठेवली जाते. स्वयंचलित लिप्यंतरण अजून जोडलेले नाही.',
              ),
      ),
      if (kIsWeb)
        Text(
          t(
            'Browser recordings are available only in this session.',
            'ब्राउज़र की रिकॉर्डिंग केवल इस सत्र में है।',
            'ब्राउझर रेकॉर्डिंग फक्त या सत्रात उपलब्ध आहे.',
          ),
        ),
      if (draft.demo)
        Text(
          t(
            'Example: try writing a story below.',
            'उदाहरण: नीचे लिखकर देखें।',
            'नमुना: खाली लिहून पहा.',
          ),
        ),
    ]),
    _card([
      Text(
        t(
          'Or write in your own words',
          'या अपने शब्दों में लिखें',
          'किंवा तुमच्या शब्दांत लिहा',
        ),
        style: const TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.bold,
          color: ink,
        ),
      ),
      const SizedBox(height: 12),
      TextField(
        key: const ValueKey('artisan-description'),
        controller: _description,
        enabled: !_busy && !_recording && !_playing,
        minLines: 3,
        maxLines: 5,
        maxLength: 2000,
        keyboardType: TextInputType.multiline,
        decoration: InputDecoration(
          hintText: t(
            'Tell your story here…',
            'अपनी बात यहाँ लिखें…',
            'तुमची गोष्ट इथे लिहा…',
          ),
          border: const OutlineInputBorder(),
        ),
        onChanged: (value) => _edit(() => draft.artisanDescription = value),
      ),
      Text(
        t(
          'Optional. You can continue without a recording or description.',
          'वैकल्पिक। बिना रिकॉर्डिंग या विवरण के भी आगे बढ़ सकते हैं।',
          'ऐच्छिक. रेकॉर्डिंग किंवा वर्णनाशिवायही पुढे जाऊ शकता.',
        ),
      ),
    ]),
    if (_canConnect && draft.connectedSessionId == null && !_manualOnly)
      OutlinedButton(
        onPressed: _busy || _recording || _playing
            ? null
            : () {
                setState(() => _manualOnly = true);
                unawaited(_next());
              },
        child: Text(
          t(
            'Continue manually offline',
            'बिना AI खुद जारी रखें',
            'AI शिवाय स्वतः पुढे जा',
          ),
        ),
      ),
  ];

  Widget _voicePlayback() => OutlinedButton.icon(
    onPressed: _busy || _recording
        ? null
        : _playing
        ? () => _audio.stopPlayback()
        : _playVoice,
    icon: Icon(_playing ? Icons.stop : Icons.play_arrow),
    label: Text(
      _playing
          ? t('Stop playback', 'सुनना रोकें', 'ऐकणे थांबवा')
          : t(
              'Listen to my recording',
              'अपनी रिकॉर्डिंग सुनें',
              'माझे रेकॉर्डिंग ऐका',
            ),
    ),
    style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
  );

  Widget _storySummary({bool editable = false}) => _card([
    Text(
      t('Your own description', 'आपका अपना विवरण', 'तुमचे स्वतःचे वर्णन'),
      style: const TextStyle(
        fontSize: 19,
        fontWeight: FontWeight.bold,
        color: ink,
      ),
    ),
    const SizedBox(height: 8),
    if (draft.artisanDescription.trim().isNotEmpty)
      Text(draft.artisanDescription),
    if (draft.voicePath != null) ...[
      Text(
        t(
          'Original voice recording • not transcribed',
          'मूल रिकॉर्डिंग • लिखी नहीं गई',
          'मूळ रेकॉर्डिंग • लिप्यंतरण झालेले नाही',
        ),
      ),
      _voicePlayback(),
    ],
    if (!_hasStory)
      Text(
        t(
          'No description added.',
          'विवरण नहीं जोड़ा गया।',
          'वर्णन जोडलेले नाही.',
        ),
      ),
    if (editable)
      OutlinedButton.icon(
        onPressed: _busy || _playing
            ? null
            : () {
                setState(() {
                  _step = 1;
                  _reviewedRevision = null;
                  _error = null;
                });
              },
        icon: const Icon(Icons.edit_outlined),
        label: Text(t('Edit my story', 'अपनी बात बदलें', 'माझी गोष्ट बदला')),
      ),
  ]);

  Widget _field(
    TextEditingController controller,
    String label,
    ValueChanged<String> update, {
    bool numeric = false,
    bool decimal = false,
    String? prefix,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      controller: controller,
      onChanged: (value) => _edit(() => update(value)),
      keyboardType: numeric
          ? TextInputType.numberWithOptions(decimal: decimal)
          : TextInputType.text,
      decoration: InputDecoration(
        labelText: label,
        prefixText: prefix,
        border: const OutlineInputBorder(),
      ),
    ),
  );

  List<Widget> _connectedResume() => [
    _heading(
      t(
        'Resume your AI listing',
        'अपनी AI सूची जारी रखें',
        'तुमची AI नोंद सुरू ठेवा',
      ),
      t(
        'The private server retains its progress. No local preview approval can replace its review.',
        'निजी सर्वर प्रगति सहेजता है। ऑफलाइन पुष्टि इसकी जगह नहीं ले सकती।',
        'खाजगी सर्व्हर प्रगती जतन करतो. ऑफलाइन पुष्टी त्याची जागा घेऊ शकत नाही.',
      ),
    ),
    _storySummary(),
    if (!_canConnect)
      _notice(
        t(
          'A private development endpoint is not configured.',
          'निजी सर्वर कॉन्फ़िगर नहीं है।',
          'खाजगी सर्व्हर कॉन्फिगर केलेला नाही.',
        ),
        Icons.info_outline,
      ),
    if (draft.connectedReceipt == null && _canConnect)
      OutlinedButton(
        onPressed: _busy
            ? null
            : () {
                _edit(() => draft.connectedSessionId = null);
                setState(() => _step = 0);
              },
        child: Text(
          t(
            'Change photos and start a new session',
            'फोटो बदलकर नया सत्र शुरू करें',
            'फोटो बदलून नवीन सत्र सुरू करा',
          ),
        ),
      ),
  ];

  List<Widget> _review() => [
    _heading(
      t('Check the details', 'जानकारी जाँचें', 'माहिती तपासा'),
      t(
        'Only the information you enter is used. You can edit anything.',
        'सिर्फ आपकी दी जानकारी उपयोग होगी। कुछ भी बदल सकते हैं।',
        'फक्त तुम्ही दिलेली माहिती वापरली जाते. काहीही बदलू शकता.',
      ),
    ),
    _notice(
      t(
        'Local preview • AI suggestions and verified fees are not connected.',
        'स्थानीय संस्करण • AI सुझाव और शुल्क अभी नहीं जुड़े हैं।',
        'स्थानिक आवृत्ती • AI सूचना व शुल्क जोडलेले नाहीत.',
      ),
      Icons.info_outline,
    ),
    if (draft.issues.isNotEmpty)
      _notice(
        _issueText(draft.issues.first),
        Icons.question_answer_outlined,
        warning: true,
      ),
    _storySummary(editable: true),
    _card([
      if (draft.photos.isNotEmpty) _photo(draft.photos.first),
      const SizedBox(height: 10),
      _field(
        _name,
        t('Product name *', 'उत्पाद का नाम *', 'उत्पादनाचे नाव *'),
        (v) => draft.name = v,
      ),
      if (draft.materialCandidates.isNotEmpty) ...[
        Text(
          t(
            'Material needs your confirmation',
            'सामग्री की पुष्टि करें',
            'साहित्याची पुष्टी करा',
          ),
        ),
        if (draft.demo)
          Text(
            t(
              'Fictional image and voice evidence disagree.',
              'काल्पनिक फोटो और आवाज़ में अंतर है।',
              'काल्पनिक फोटो व आवाजात फरक आहे.',
            ),
          ),
        Wrap(
          spacing: 8,
          children: draft.materialCandidates
              .map(
                (value) => OutlinedButton(
                  onPressed: () {
                    _material.text = value;
                    _edit(() {
                      draft.material = value;
                      draft.materialCandidates.clear();
                    });
                  },
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                  ),
                  child: Text(value),
                ),
              )
              .toList(),
        ),
        TextButton(
          onPressed: _saveAndExit,
          child: Text(
            t(
              'Not sure • save draft',
              'पता नहीं • ड्राफ्ट सहेजें',
              'माहित नाही • मसुदा जतन करा',
            ),
          ),
        ),
      ],
      _field(
        _material,
        t('Material (optional)', 'सामग्री (वैकल्पिक)', 'साहित्य (ऐच्छिक)'),
        (v) {
          draft.material = v;
          if (v.trim().isNotEmpty) draft.materialCandidates.clear();
        },
      ),
      _field(
        _size,
        t('Size or variant (optional)', 'आकार (वैकल्पिक)', 'आकार (ऐच्छिक)'),
        (v) => draft.size = v,
      ),
    ]),
    _card([
      Text(
        t('Price and quantity', 'कीमत और मात्रा', 'किंमत आणि संख्या'),
        style: const TextStyle(
          fontSize: 19,
          fontWeight: FontWeight.bold,
          color: ink,
        ),
      ),
      const SizedBox(height: 12),
      _field(
        _cost,
        t(
          'Cost per item (optional)',
          'प्रति वस्तु लागत (वैकल्पिक)',
          'प्रति वस्तू खर्च (ऐच्छिक)',
        ),
        (v) => draft.cost = v,
        numeric: true,
        decimal: true,
        prefix: '₹ ',
      ),
      _field(
        _price,
        t(
          'Selling price per item *',
          'प्रति वस्तु बिक्री मूल्य *',
          'प्रति वस्तू विक्री किंमत *',
        ),
        (v) => draft.price = v,
        numeric: true,
        decimal: true,
        prefix: '₹ ',
      ),
      _field(
        _stock,
        t('Available quantity *', 'उपलब्ध मात्रा *', 'उपलब्ध संख्या *'),
        (v) => draft.stock = v,
        numeric: true,
      ),
      Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [1, 2, 5, 10, 25, 50]
            .map(
              (count) => OutlinedButton(
                onPressed: () {
                  _stock.text = '$count';
                  _edit(() => draft.stock = '$count');
                },
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                ),
                child: Text('$count'),
              ),
            )
            .toList(),
      ),
      const SizedBox(height: 8),
      Text(
        t(
          'Market fees not available. Price is not an estimated payout.',
          'बाज़ार शुल्क उपलब्ध नहीं हैं। यह अनुमानित भुगतान नहीं है।',
          'बाजार शुल्क उपलब्ध नाही. ही अंदाजित मिळकत नाही.',
        ),
      ),
    ]),
  ];

  List<Widget> _confirm() => [
    _heading(
      _saved
          ? (draft.demo
                ? t('Sample complete', 'उदाहरण पूरा', 'नमुना पूर्ण')
                : t(
                    'Saved on this device',
                    'डिवाइस पर सहेजा गया',
                    'डिव्हाइसवर जतन झाले',
                  ))
          : t('One last check', 'अंतिम जाँच', 'शेवटची तपासणी'),
      _saved
          ? t(
              'Not submitted to any marketplace.',
              'किसी बाज़ार में भेजा नहीं गया।',
              'कोणत्याही बाजारात पाठवलेले नाही.',
            )
          : t(
              'Confirm the exact details below. Nothing will go live.',
              'नीचे की जानकारी पुष्टि करें। कुछ भी लाइव नहीं होगा।',
              'खालील माहितीची पुष्टी करा. काहीही लाइव्ह होणार नाही.',
            ),
    ),
    _card([
      if (draft.photos.isNotEmpty) _photo(draft.photos.first, height: 190),
      Text(
        draft.name,
        style: const TextStyle(
          fontSize: 23,
          fontWeight: FontWeight.bold,
          color: ink,
        ),
      ),
      if (draft.material.isNotEmpty) Text(draft.material),
      if (draft.size.isNotEmpty) Text(draft.size),
      const SizedBox(height: 16),
      Text(
        '₹${draft.price}  ·  ${draft.stock} ${t('items', 'वस्तुएँ', 'वस्तू')}',
        style: const TextStyle(
          fontSize: 22,
          fontWeight: FontWeight.bold,
          color: teal,
        ),
      ),
      if (draft.cost.isNotEmpty)
        Text(
          '${t('Entered cost', 'दर्ज लागत', 'नोंदवलेला खर्च')}: ₹${draft.cost}',
        ),
      const SizedBox(height: 10),
      Text(
        t(
          'Seller-entered details • marketplace status: not submitted',
          'विक्रेता की जानकारी • बाज़ार में नहीं भेजा',
          'विक्रेत्याची माहिती • बाजारात पाठवले नाही',
        ),
      ),
    ]),
    if (_hasStory) _storySummary(),
    if (_saved)
      _notice(
        draft.demo
            ? t(
                'Example completed. No real draft was saved.',
                'उदाहरण पूरा। असली ड्राफ्ट सहेजा नहीं गया।',
                'नमुना पूर्ण. खरा मसुदा जतन केला नाही.',
              )
            : t(
                'Local approval recorded. You are in control.',
                'स्थानीय पुष्टि दर्ज है। नियंत्रण आपके हाथ में है।',
                'स्थानिक पुष्टी नोंदवली. नियंत्रण तुमच्या हातात आहे.',
              ),
        Icons.check_circle_outline,
      ),
    OutlinedButton.icon(
      onPressed: _busy || _playing
          ? null
          : () {
              if (_saved) _edit(() {});
              setState(() {
                _step = 2;
                _reviewedRevision = null;
              });
            },
      icon: const Icon(Icons.edit_outlined),
      label: Text(t('Edit details', 'जानकारी बदलें', 'माहिती बदला')),
      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
    ),
    OutlinedButton.icon(
      onPressed: _playing
          ? null
          : () => _audio.speakText(
              '${draft.name}. ${t('Price', 'कीमत', 'किंमत')} ${draft.price}. ${t('Quantity', 'मात्रा', 'संख्या')} ${draft.stock}.',
              locale: copy.locale,
            ),
      icon: const Icon(Icons.volume_up_outlined),
      label: Text(t('Listen to summary', 'सारांश सुनें', 'सारांश ऐका')),
      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
    ),
  ];
}
