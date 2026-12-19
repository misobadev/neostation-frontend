import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/logger_service.dart';
import '../utils/comment_links.dart';

final _log = LoggerService.instance;

/// Opens a comment link in the system browser.
Future<void> openCommentLink(Uri uri) async {
  try {
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      _log.w('CommentText: no app opened $uri');
    }
  } catch (e) {
    _log.w('CommentText: failed to open $uri: $e');
  }
}

/// A plain-text comment whose `http(s)://` and `www.` links can be tapped.
///
/// [focusedLink] (an index into the comment's links) draws that link as
/// selected, for a controller cursor driven by the parent.
class CommentText extends StatefulWidget {
  const CommentText(
    this.text, {
    super.key,
    this.style,
    this.focusedLink,
    this.onOpenLink = openCommentLink,
  });

  final String text;
  final TextStyle? style;
  final int? focusedLink;

  /// Opens a tapped link. The secondary display's engine has no Activity for
  /// `url_launcher`, so it passes its own.
  final Future<void> Function(Uri uri) onOpenLink;

  @override
  State<CommentText> createState() => _CommentTextState();
}

class _CommentTextState extends State<CommentText> {
  List<CommentTextPart> _parts = const [];
  final List<TapGestureRecognizer> _recognizers = [];

  @override
  void initState() {
    super.initState();
    _split();
  }

  @override
  void didUpdateWidget(CommentText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _split();
  }

  void _split() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
    _parts = splitCommentLinks(widget.text);
    for (final part in _parts) {
      if (part.link != null) {
        _recognizers.add(
          TapGestureRecognizer()..onTap = () => widget.onOpenLink(part.link!),
        );
      }
    }
  }

  @override
  void dispose() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final linkStyle = TextStyle(
      color: scheme.primary,
      decoration: TextDecoration.underline,
      decorationColor: scheme.primary,
    );
    final focusedStyle = linkStyle.copyWith(
      color: scheme.onPrimary,
      backgroundColor: scheme.primary,
      decorationColor: scheme.onPrimary,
    );
    var link = 0;
    return Text.rich(
      TextSpan(
        style: widget.style,
        children: [
          for (final part in _parts)
            if (part.link == null)
              TextSpan(text: part.text)
            else
              TextSpan(
                text: part.text,
                style: widget.focusedLink == link ? focusedStyle : linkStyle,
                recognizer: _recognizers[link++],
                mouseCursor: SystemMouseCursors.click,
              ),
        ],
      ),
    );
  }
}
