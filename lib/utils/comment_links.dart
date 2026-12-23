/// One run of a comment's text: plain text, or a link with the [Uri] it opens.
class CommentTextPart {
  const CommentTextPart(this.text, [this.link]);

  final String text;

  /// Null for plain text.
  final Uri? link;

  @override
  bool operator ==(Object other) =>
      other is CommentTextPart && other.text == text && other.link == link;

  @override
  int get hashCode => Object.hash(text, link);

  @override
  String toString() => link == null ? 'text($text)' : 'link($text → $link)';
}

/// `http(s)://…` or `www.…` up to the next whitespace or angle bracket.
final RegExp _linkPattern = RegExp(
  r'''(?<![\w.])(?:https?://|www\.)[^\s<>"']+''',
  caseSensitive: false,
);

/// Characters that end a sentence more often than they end a URL.
const String _trailingPunctuation = '.,;:!?\'"';

/// Splits [text] into plain runs and links, in order.
///
/// RetroAchievements comments are plain text, so a link is whatever looks like
/// one: `https://…`, `http://…` or `www.…` (opened as `https://`). Punctuation
/// that closes the sentence is left out of the link (`see https://x.org.`), and
/// so is a closing bracket the link didn't open (`(https://x.org)`), while
/// `https://en.wikipedia.org/wiki/Foo_(bar)` keeps its own.
List<CommentTextPart> splitCommentLinks(String text) {
  final parts = <CommentTextPart>[];
  var plainStart = 0;
  for (final match in _linkPattern.allMatches(text)) {
    var raw = match.group(0)!;
    raw = _trimTrailing(raw);
    final uri = _toUri(raw);
    if (uri == null) continue;
    if (match.start > plainStart) {
      parts.add(CommentTextPart(text.substring(plainStart, match.start)));
    }
    parts.add(CommentTextPart(raw, uri));
    plainStart = match.start + raw.length;
  }
  if (plainStart < text.length) {
    parts.add(CommentTextPart(text.substring(plainStart)));
  }
  return parts;
}

/// The links in [text], in order.
List<Uri> commentLinks(String text) => [
  for (final part in splitCommentLinks(text))
    if (part.link != null) part.link!,
];

String _trimTrailing(String raw) {
  var end = raw.length;
  while (end > 0) {
    final last = raw[end - 1];
    if (_trailingPunctuation.contains(last)) {
      end--;
      continue;
    }
    if (last == ')' || last == ']') {
      final open = last == ')' ? '(' : '[';
      final body = raw.substring(0, end);
      final opens = open.allMatches(body).length;
      final closes = last.allMatches(body).length;
      if (closes > opens) {
        end--;
        continue;
      }
    }
    break;
  }
  return raw.substring(0, end);
}

Uri? _toUri(String raw) {
  final withScheme = raw.toLowerCase().startsWith('www.')
      ? 'https://$raw'
      : raw;
  final uri = Uri.tryParse(withScheme);
  if (uri == null || uri.host.isEmpty || !uri.host.contains('.')) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  return uri;
}
