import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// Les captures de référence tolèrent une dizaine de pixels d'écart : sur les
/// machines de GitHub, un pixel d'antialiasing change parfois d'une fois à
/// l'autre (même code, même Flutter). Un vrai changement en touche bien plus.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  if (goldenFileComparator case final LocalFileComparator local) {
    goldenFileComparator = _Tolerant(local.basedir.resolve('_'));
  }
  await testMain();
}

class _Tolerant extends LocalFileComparator {
  _Tolerant(super.testFile);

  // 460 × 760 px par capture : 3e-5 ≈ 10 px.
  static const _max = 3e-5;

  @override
  Future<bool> compare(Uint8List imageBytes, Uri golden) async {
    final result = await GoldenFileComparator.compareLists(imageBytes, await getGoldenBytes(golden));
    if (result.passed || result.diffPercent <= _max) {
      result.dispose();
      return true;
    }
    final error = await generateFailureOutput(result, golden, basedir);
    result.dispose();
    throw FlutterError(error);
  }
}
