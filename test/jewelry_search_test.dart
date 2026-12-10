import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/core/imagenet_labels.dart';
import 'package:smart_file_search/core/indexed_file.dart';
import 'package:smart_file_search/services/search_engine.dart';

IndexedFile picture(String path, List<ImageLabel> labels) => IndexedFile(path: path, size: 1, modifiedMs: 0)
  ..labels = labels
  ..source = ContentSource.ocr
  ..status = IndexStatus.indexed;

void main() {
  // macOS: Apple Vision's labels, as read from real photos on this Mac.
  final rings = picture('/p/rings.jpeg', const [ImageLabel('art', .97), ImageLabel('jewelry', .97)]);
  final model = picture('/p/onboard.png', const [ImageLabel('people', .87), ImageLabel('jewelry', .68)]);
  // Windows: MobileNet classes mapped to the same words (679 necklace, 531 digital watch,
  // 770 running shoe, 748 purse, 837 sunglasses).
  final necklace = picture(r'C:\p\necklace.png', labelsFromImagenet([(679, .62), (488, .1)]));
  final watch = picture(r'C:\p\watch.jpg', labelsFromImagenet([(531, .7)]));
  final shoe = picture(r'C:\p\shoe.jpg', labelsFromImagenet([(770, .8)]));
  final purse = picture(r'C:\p\purse.png', labelsFromImagenet([(748, .55)]));
  final shades = picture(r'C:\p\shades.png', labelsFromImagenet([(837, .9)]));
  final cat = picture('/p/cat.jpg', const [ImageLabel('cat', .95)]);
  final e = SearchEngine();
  for (final f in [rings, model, necklace, watch, shoe, purse, shades, cat]) {
    e.upsert(f);
  }
  Set<String> found(String q) => e.find(q).hits.map((h) => h.file.path).toSet();

  test('"Jewelry" finds every picture of jewellery, macOS and Windows labels alike', () {
    final all = {rings.path, model.path, necklace.path};
    for (final q in ['Jewelry', 'jewellery', 'jewels', 'ornaments', 'necklace', 'gold ring'.split(' ').last]) {
      expect(found(q), all, reason: q);
    }
  });

  test('Windows labels reach the everyday words', () {
    expect(found('watch'), {watch.path});
    expect(found('shoes'), {shoe.path});
    expect(found('bag'), {purse.path});
    expect(found('handbag'), {purse.path});
    expect(found('glasses'), {shades.path});
    expect(found('sunglasses'), {shades.path});
  });

  test('a chain alone is only half a necklace: not jewellery unless the model is sure', () {
    expect(labelsFromImagenet([(488, .4)]).any((l) => l.id == 'jewelry'), isFalse);
    expect(labelsFromImagenet([(488, .6)]).any((l) => l.id == 'jewelry'), isTrue);
  });
}
