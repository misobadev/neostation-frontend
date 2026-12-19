import 'package:neostation/utils/comment_links.dart';
import 'package:test/test.dart';

void main() {
  List<String> links(String text) =>
      commentLinks(text).map((uri) => uri.toString()).toList();

  test('plain text has no links', () {
    expect(splitCommentLinks('Use the hammer on the third bell.'), [
      const CommentTextPart('Use the hammer on the third bell.'),
    ]);
  });

  test('splits text around a link', () {
    expect(splitCommentLinks('Map: https://example.org/map.png here'), [
      const CommentTextPart('Map: '),
      CommentTextPart(
        'https://example.org/map.png',
        Uri.parse('https://example.org/map.png'),
      ),
      const CommentTextPart(' here'),
    ]);
  });

  test('a YouTube link keeps its query', () {
    expect(links('Video https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s'), [
      'https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s',
    ]);
  });

  test('www. links open over https', () {
    expect(links('see www.gamefaqs.com/guide'), [
      'https://www.gamefaqs.com/guide',
    ]);
  });

  test('sentence punctuation is not part of the link', () {
    expect(links('Guide here: https://example.org/guide.'), [
      'https://example.org/guide',
    ]);
    expect(links('https://a.org/x, then https://b.org/y!'), [
      'https://a.org/x',
      'https://b.org/y',
    ]);
  });

  test('a bracket the link did not open is left out', () {
    expect(links('(map at https://example.org/map)'), [
      'https://example.org/map',
    ]);
  });

  test('a bracket the link opened is kept', () {
    expect(links('https://en.wikipedia.org/wiki/Spyro_(series)'), [
      'https://en.wikipedia.org/wiki/Spyro_(series)',
    ]);
  });

  test('the split text joins back to the comment', () {
    const text = 'a https://x.org/1. b www.y.org c';
    expect(splitCommentLinks(text).map((p) => p.text).join(), text);
  });

  test('ignores things that only look like links', () {
    expect(links('https:// nothing'), isEmpty);
    expect(links('ftp://example.org'), isEmpty);
    expect(links('www.'), isEmpty);
    expect(links('awww.Thanks'), isEmpty);
    expect(links('xhttps://a.org'), isEmpty);
  });
}
