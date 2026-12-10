import 'dart:typed_data';

/// AES-128-CBC 解密（纯 Dart 自研实现，2.2.69）：加密配置
/// （2423 形态）解密用。S 盒运行时由 GF(2^8) 求逆+仿射变换生成，
/// 不抄表防笔误。NoPadding：填充由调用方按末字节处理。
abstract final class AesCbc {
  static final Uint8List _invSBox = _buildInvSBox();
  static final Uint8List _sBox = _buildSBox(_invSBox);
  static const _rcon = [1, 2, 4, 8, 16, 32, 64, 128, 27, 54];

  static int _gfMul(int a, int b) {
    var r = 0;
    var x = a;
    var y = b;
    while (y != 0) {
      if (y & 1 != 0) r ^= x;
      x = (x << 1) ^ ((x & 0x80) != 0 ? 0x1b : 0);
      x &= 0xff;
      y >>= 1;
    }
    return r;
  }

  static int _gfInv(int a) {
    if (a == 0) return 0;
    var r = 1;
    var base = a;
    var exp = 254;
    while (exp != 0) {
      if (exp & 1 != 0) r = _gfMul(r, base);
      base = _gfMul(base, base);
      exp >>= 1;
    }
    return r;
  }

  static Uint8List _buildInvSBox() {
    final sBox = Uint8List(256);
    for (var i = 0; i < 256; i++) {
      final inv = _gfInv(i);
      var s = inv;
      s ^= ((inv << 1) | (inv >> 7)) & 0xff;
      s ^= ((inv << 2) | (inv >> 6)) & 0xff;
      s ^= ((inv << 3) | (inv >> 5)) & 0xff;
      s ^= ((inv << 4) | (inv >> 4)) & 0xff;
      sBox[i] = (s ^ 0x63) & 0xff;
    }
    final invSBox = Uint8List(256);
    for (var i = 0; i < 256; i++) {
      invSBox[sBox[i]] = i;
    }
    return invSBox;
  }

  static Uint8List _buildSBox(Uint8List invSBox) {
    final sBox = Uint8List(256);
    for (var i = 0; i < 256; i++) {
      sBox[invSBox[i]] = i;
    }
    return sBox;
  }

  /// key 16 字节、iv 16 字节、cipher 长度为 16 的倍数。失败抛错。
  static Uint8List decrypt(Uint8List key, Uint8List iv, Uint8List cipher) {
    if (key.length != 16 || iv.length != 16 || cipher.length % 16 != 0) {
      throw ArgumentError('aes-cbc: bad key/iv/cipher length');
    }
    final roundKeys = _expandKey(key);
    final out = Uint8List(cipher.length);
    var prev = iv;
    for (var off = 0; off < cipher.length; off += 16) {
      final block = Uint8List.fromList(cipher.sublist(off, off + 16));
      _decryptBlock(block, roundKeys);
      for (var i = 0; i < 16; i++) {
        out[off + i] = block[i] ^ prev[i];
      }
      prev = cipher.sublist(off, off + 16);
    }
    return out;
  }

  static List<Uint8List> _expandKey(Uint8List key) {
    final w = <Uint8List>[
      for (var i = 0; i < 4; i++) Uint8List.fromList(key.sublist(i * 4, i * 4 + 4)),
    ];
    for (var i = 4; i < 44; i++) {
      var temp = Uint8List.fromList(w[i - 1]);
      if (i % 4 == 0) {
        temp = Uint8List.fromList([
          _sBox[temp[1]] ^ _rcon[i ~/ 4 - 1],
          _sBox[temp[2]],
          _sBox[temp[3]],
          _sBox[temp[0]],
        ]);
      }
      w.add(Uint8List.fromList([
        for (var j = 0; j < 4; j++) w[i - 4][j] ^ temp[j],
      ]));
    }
    return [
      for (var r = 0; r <= 10; r++)
        Uint8List.fromList([
          for (var c = 0; c < 4; c++) ...w[r * 4 + c],
        ]),
    ];
  }

  static void _addRoundKey(Uint8List s, Uint8List rk) {
    for (var i = 0; i < 16; i++) {
      s[i] ^= rk[i];
    }
  }

  static void _invShiftRows(Uint8List s) {
    final t = Uint8List.fromList(s);
    for (var r = 0; r < 4; r++) {
      for (var c = 0; c < 4; c++) {
        s[c * 4 + r] = t[((c - r) % 4) * 4 + r];
      }
    }
  }

  static void _invSubBytes(Uint8List s) {
    for (var i = 0; i < 16; i++) {
      s[i] = _invSBox[s[i]];
    }
  }

  static void _invMixColumns(Uint8List s) {
    for (var c = 0; c < 4; c++) {
      final i = c * 4;
      final a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3];
      s[i] = _gfMul(a0, 14) ^ _gfMul(a1, 11) ^ _gfMul(a2, 13) ^ _gfMul(a3, 9);
      s[i + 1] = _gfMul(a0, 9) ^ _gfMul(a1, 14) ^ _gfMul(a2, 11) ^ _gfMul(a3, 13);
      s[i + 2] = _gfMul(a0, 13) ^ _gfMul(a1, 9) ^ _gfMul(a2, 14) ^ _gfMul(a3, 11);
      s[i + 3] = _gfMul(a0, 11) ^ _gfMul(a1, 13) ^ _gfMul(a2, 9) ^ _gfMul(a3, 14);
    }
  }

  static void _decryptBlock(Uint8List s, List<Uint8List> roundKeys) {
    _addRoundKey(s, roundKeys[10]);
    for (var round = 9; round >= 1; round--) {
      _invShiftRows(s);
      _invSubBytes(s);
      _addRoundKey(s, roundKeys[round]);
      _invMixColumns(s);
    }
    _invShiftRows(s);
    _invSubBytes(s);
    _addRoundKey(s, roundKeys[0]);
  }
}
