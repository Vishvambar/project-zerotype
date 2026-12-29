/// Local strings, with explicit English fallback for languages not translated yet.
class QuickCopy {
  const QuickCopy(this.language);
  final String language;
  String t(String en, String hi, String mr) {
    if (language == 'hi') return hi;
    if (language == 'mr') return mr;
    return en;
  }

  String get locale => language == 'hi'
      ? 'hi-IN'
      : language == 'mr'
      ? 'mr-IN'
      : 'en-IN';
  bool get supported => const ['en', 'hi', 'mr'].contains(language);
}
