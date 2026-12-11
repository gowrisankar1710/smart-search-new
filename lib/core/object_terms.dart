/// Turns what people type ("woman wearing saree", "birds on stones") into the object /
/// scene labels the on-device image classifier produces ("sari", "people", "bird", "rocks").
library;

import 'indexed_file.dart';

/// Words that don't name a thing in the picture.
const _stopWords = <String>{
  'a', 'an', 'the', 'in', 'on', 'at', 'of', 'with', 'and', 'or', 'by', 'for', 'to', 'near',
  'under', 'over', 'inside', 'my', 'some', 'is', 'are', 'like', 'look', 'looks', 'looking',
  'wear', 'wears', 'wearing', 'worn', 'showing', 'shows', 'having', 'has', 'full',
  'photo', 'photos', 'image', 'images', 'picture', 'pictures', 'pic', 'pics', 'img', 'jpg',
};

/// Everyday words → label words. Plurals are handled by [_singular] first.
const _aliases = <String, List<String>>{
  // clothing
  'saree': ['sari'], 'saris': ['sari'], 'sari': ['sari'],
  // "dress" covers dress-like garments; plain "clothes" covers anything worn.
  'dress': ['dress', 'gown', 'sari', 'kimono'], 'gown': ['gown', 'dress'],
  'clothe': ['clothing'], 'clothes': ['clothing'], 'clothing': ['clothing'], 'outfit': ['clothing'],
  'cloth': ['textile', 'clothing'], 'fabric': ['textile'], 'silk': ['textile'],
  'jewellery': ['jewelry'], 'jewelry': ['jewelry'], 'jewel': ['jewelry'],
  // Kinds of jewellery: the classifiers know "jewelry" (and Windows "necklace"), not
  // each piece. "Ornaments" is how jewellery is often called in India.
  'necklace': ['jewelry'], 'ornament': ['jewelry'], 'ring': ['jewelry'], 'earring': ['jewelry'],
  'bracelet': ['jewelry'], 'bangle': ['jewelry'], 'pendant': ['jewelry'], 'chain': ['jewelry'],
  'anklet': ['jewelry'], 'jhumka': ['jewelry'], 'diamond': ['jewelry'],
  'tie': ['necktie'],
  // accessories
  'watch': ['watch'], 'wristwatch': ['watch'], 'clock': ['clock'],
  'shoe': ['shoes', 'footwear'], 'footwear': ['footwear'], 'sneaker': ['sneaker', 'shoes'],
  'sandal': ['sandal', 'footwear'], 'slipper': ['footwear'], 'chappal': ['sandal', 'footwear'], 'boot': ['boot', 'footwear'],
  'bag': ['bag', 'purse', 'backpack'], 'handbag': ['purse', 'bag'], 'purse': ['purse', 'bag'],
  'backpack': ['backpack'], 'wallet': ['wallet'], 'luggage': ['luggage'], 'suitcase': ['luggage'],
  'glasses': ['eyeglasses', 'sunglasses'], 'spectacles': ['eyeglasses'], 'specs': ['eyeglasses'],
  'eyeglasses': ['eyeglasses'], 'sunglasses': ['sunglasses'], 'goggles': ['sunglasses'],
  'hat': ['hat', 'headgear'], 'cap': ['hat', 'headgear'], 'helmet': ['helmet'],
  'makeup': ['cosmetic_tool'], 'cosmetic': ['cosmetic_tool'], 'lipstick': ['cosmetic_tool'],
  // home
  'furniture': ['furniture'], 'chair': ['chair'], 'table': ['table'], 'desk': ['desk'],
  'sofa': ['sofa'], 'couch': ['sofa'], 'bed': ['bed'],
  'bottle': ['bottle'], 'cup': ['cup', 'mug'], 'mug': ['mug', 'cup'], 'kettle': ['teapot'], 'teapot': ['teapot'],
  'utensil': ['utensil', 'cookware'], 'cookware': ['cookware'], 'pan': ['pan', 'cookware'], 'kitchen': ['kitchen'],
  'tv': ['television'], 'television': ['television'], 'monitor': ['computer_monitor'],
  'keyboard': ['computer_keyboard'], 'camera': ['camera'], 'headphone': ['headphones'], 'microphone': ['microphone'],
  'instrument': ['musical_instrument'], 'music': ['musical_instrument'], 'guitar': ['guitar'],
  'piano': ['piano'], 'violin': ['violin'], 'drum': ['drum'],
  'ball': ['ball'], 'football': ['football'], 'book': ['book'], 'toy': ['toy'], 'umbrella': ['umbrella'],
  'tool': ['tool'], 'hammer': ['hammer'],
  // people
  'person': ['people'], 'people': ['people'], 'human': ['people'],
  // Neither classifier tells men from women, and no extra model is used (all offline,
  // nothing bundled): see [pictureWords] – pictures of people, minus those whose
  // clothing says otherwise; clothing that agrees ranks first.
  'woman': ['woman'], 'women': ['woman'], 'lady': ['woman'], 'ladies': ['woman'],
  'girl': ['woman'], 'female': ['woman'], 'bride': ['woman'],
  'man': ['man'], 'men': ['man'], 'boy': ['man'], 'male': ['man'], 'gent': ['man'],
  'gents': ['man'], 'guy': ['man'], 'groom': ['man'],
  'adult': ['adult'],
  'kid': ['child'], 'children': ['child'], 'child': ['child'], 'baby': ['baby'], 'babies': ['baby'],
  'crowd': ['crowd'], 'selfie': ['people'], 'portrait': ['people'], 'family': ['people'],
  // nature
  'stone': ['rocks'], 'rock': ['rocks'], 'rocks': ['rocks'], 'pebble': ['rocks'], 'boulder': ['rocks'],
  'bird': ['bird'], 'birdie': ['bird'],
  'tree': ['tree'], 'forest': ['forest'], 'flower': ['flower', 'blossom'], 'blossom': ['blossom', 'flower'],
  'sea': ['ocean'], 'ocean': ['ocean'], 'lake': ['lake'], 'river': ['river'],
  'waterfall': ['waterfall'], 'beach': ['beach'], 'sand': ['sand'], 'sky': ['sky'],
  'cloud': ['cloudy'], 'sunset': ['sunset_sunrise'], 'sunrise': ['sunset_sunrise'],
  'mountain': ['mountain'], 'hill': ['hill'], 'snow': ['snow'],
  // animals
  'dog': ['dog'], 'puppy': ['dog'], 'cat': ['cat'], 'kitten': ['kitten', 'cat'],
  'cow': ['cow'], 'horse': ['horse'], 'elephant': ['elephant'], 'fish': ['fish'],
  // things & places
  'car': ['car'], 'vehicle': ['vehicle'], 'bike': ['bicycle', 'motorcycle'], 'bicycle': ['bicycle'],
  'motorbike': ['motorcycle'], 'bus': ['bus'], 'train': ['train'], 'plane': ['aircraft'],
  'aeroplane': ['aircraft'], 'airplane': ['aircraft'], 'boat': ['boat'], 'ship': ['ship'],
  'phone': ['phone'], 'mobile': ['phone'], 'laptop': ['computer'], 'computer': ['computer'],
  'food': ['food'], 'cake': ['cake'], 'fruit': ['fruit'], 'building': ['building'],
  'house': ['house'], 'road': ['road'], 'wedding': ['wedding'], 'party': ['celebration'], 'celebration': ['celebration'],
  'document': ['document'], 'receipt': ['receipt'], 'screenshot': ['screenshot'],
};

String _singular(String w) {
  if (w.length > 4 && w.endsWith('ies')) return '${w.substring(0, w.length - 3)}y';
  if (w.length > 4 && (w.endsWith('sses') || w.endsWith('ches') || w.endsWith('shes') || w.endsWith('xes'))) {
    return w.substring(0, w.length - 2);
  }
  if (w.length > 3 && w.endsWith('s') && !w.endsWith('ss')) return w.substring(0, w.length - 1);
  return w;
}

/// The words of a typed query that should name something in the picture.
List<String> objectQueryWords(Iterable<String> typed) => [
      for (final w in typed.map((w) => w.toLowerCase()))
        if (w.length >= 2 && !_stopWords.contains(w)) w,
    ];

/// Label words a typed word can match: its alias targets, else the word itself
/// (singular and as typed), so any label the classifier knows can be searched.
Set<String> objectKeys(String typed) {
  final w = typed.toLowerCase();
  final one = _singular(w);
  final alias = _aliases[w] ?? _aliases[one];
  return {...?alias, if (alias == null) ...{w, one}};
}

/// Labels of clothing worn by women (macOS Vision's and the Windows classes' names) –
/// "woman", "girl", "female" match pictures labelled with one of them.
const _womanLabels = {
  'sari', 'gown', 'wedding_dress', 'bride', 'kimono', 'high_heel', 'dress',
  'abaya', 'miniskirt', 'hoopskirt', 'overskirt', 'sarong', 'brassiere', 'maillot',
};

/// Labels of clothing worn by men – "man", "boy", "male" match pictures labelled so.
const _manLabels = {'suit', 'tuxedo', 'necktie', 'bow_tie', 'windsor_tie', 'groom', 'swimming_trunks'};

/// Labels that mean someone is in the picture.
const _peopleLabels = {'people', 'adult', 'child', 'baby', 'teen', 'person', 'crowd'};

/// A picture of people, gender not shown: at most 0.5, so below every picture whose
/// clothing agrees (those get 0.5 and up – see [matchedLabels]).
const _anyGenderShare = 0.5;

/// The words a picture is indexed under. A picture of people also counts as "man"
/// unless its clothing is women's, and as "woman" unless it is men's: the classifiers
/// can't tell men from women, so "boys" finds the people pictures without a saree or
/// gown, and "girls" those without a suit or tie.
Set<String> pictureWords(Iterable<String> labelIds) {
  final ids = labelIds.toList();
  final words = {for (final id in ids) ...labelWords(id)};
  if (ids.any(_peopleLabels.contains)) {
    if (!ids.any(_womanLabels.contains)) words.add('man');
    if (!ids.any(_manLabels.contains)) words.add('woman');
  }
  return words;
}

/// The labels of [labels] that answer [keys] – shown on the result and ranking it.
/// "man" / "woman": clothing that says so counts 0.5 + half its confidence (a suit at
/// 0.34 is still surer than any face without one); found only through [pictureWords]'
/// people rule, the people label at [_anyGenderShare] of its confidence.
List<ImageLabel> matchedLabels(List<ImageLabel> labels, Set<String> keys) {
  final asked = keys.where((k) => k == 'man' || k == 'woman').toSet();
  final out = [
    for (final l in labels)
      if (labelWords(l.id).any(keys.contains))
        labelWords(l.id).any(asked.contains) ? ImageLabel(l.id, 0.5 + l.confidence / 2) : l,
  ];
  if (asked.isEmpty) return out;
  final covered = {for (final l in out) ...labelWords(l.id)};
  if (asked.every(covered.contains)) return out;
  final words = pictureWords(labels.map((l) => l.id));
  if (!asked.any(words.contains)) return out;
  final people = labels.where((l) => l.id == 'people').firstOrNull ??
      labels.where((l) => _peopleLabels.contains(l.id)).firstOrNull;
  if (people == null) return out;
  return [...out, ImageLabel(people.id, people.confidence * _anyGenderShare)];
}

/// The words a label is indexed under: "wedding_dress" → wedding_dress, wedding, dress,
/// woman ([_womanLabels], [_manLabels]).
List<String> labelWords(String label) {
  final parts = label.split('_');
  return {
    label,
    ...parts.where((p) => p.length >= 2),
    if (_womanLabels.contains(label)) 'woman',
    if (_manLabels.contains(label)) 'man',
  }.toList();
}

/// "wedding_dress" → "wedding dress".
String labelName(String label) => label.replaceAll('_', ' ');

/// Every label word the alias table points to – checked against the classifier's list in tests.
Iterable<String> get aliasTargets => _aliases.values.expand((v) => v);
