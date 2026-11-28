import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lecteur/device/mini.dart';

void main() {
  test('pochette tramée : le noir devient encre, le blanc reste fond, entre les deux un mélange', () {
    const n = 8, light = Color(0xFFFFFFFF), dark = Color(0xFF000000);
    // Du noir (à gauche) au blanc (à droite).
    final rgba = Uint8List(n * n * 4);
    for (var i = 0; i < n * n; i++) {
      final v = (i % n) * 255 ~/ (n - 1);
      rgba.setAll(i * 4, [v, v, v, 255]);
    }
    final out = lcdDither(rgba, n, light, dark);
    int at(int x, int y) => out[(y * n + x) * 4];
    for (var y = 0; y < n; y++) {
      expect(at(0, y), 0, reason: 'noir');
      expect(at(n - 1, y), 255, reason: 'blanc');
    }
    // Plus clair en moyenne vers la droite, en quatre teintes au plus.
    double column(int x) => [for (var y = 0; y < n; y++) at(x, y)].reduce((a, b) => a + b) / n;
    for (var x = 1; x < n; x++) {
      expect(column(x), greaterThanOrEqualTo(column(x - 1)));
    }
    expect({for (var i = 0; i < n * n; i++) out[i * 4]}.length, lessThanOrEqualTo(4));
  });

  test('pochette unie : elle garde sa teinte au lieu de virer au noir', () {
    final rgba = Uint8List.fromList([for (var i = 0; i < 16; i++) ...[230, 230, 230, 255]]);
    final out = lcdDither(rgba, 4, const Color(0xFFFFFFFF), const Color(0xFF000000));
    expect([for (var i = 0; i < 16; i++) out[i * 4]].where((v) => v == 255).length, greaterThan(8));
  });
}
