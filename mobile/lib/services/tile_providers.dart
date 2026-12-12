/// @file tile_providers.dart
/// @brief Offline tile sources for `flutter_map`: local `.mbtiles` and a fallback grid.
/// @details An `.mbtiles` file is just SQLite with a `tiles` table, so we read it
///          with the same sqflite/FFI stack as the app DB: no extra native
///          plugin and identical behaviour on all six targets. When no archive
///          is configured we paint a labelled grid so the map still gives a
///          sense of scale and the pins/markers remain usable.
/// @warning Only raster archives (png/jpg/webp) are supported. Vector (`pbf`)
///          `.mbtiles` files need a style renderer and will show the grid.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

/// @brief Read-only accessor for a raster `.mbtiles` archive.
class MbtilesReader {
  MbtilesReader._(this._db, this.format, this.minZoom, this.maxZoom);

  final Database _db;

  /// Tile image format from metadata (`png`, `jpg`, `webp`, ...).
  final String format;

  /// Lowest zoom the archive claims to contain.
  final int minZoom;

  /// Highest zoom the archive claims to contain.
  final int maxZoom;

  /// @brief Open an archive.
  /// @param path Absolute path to the `.mbtiles` file.
  /// @return Reader.
  /// @throws Exception if the file is missing, not SQLite, or not a raster archive.
  static Future<MbtilesReader> open(String path) async {
    if (!File(path).existsSync()) throw Exception('MBTiles file not found: $path');
    final desktop = Platform.isLinux || Platform.isWindows || Platform.isMacOS;
    DatabaseFactory f = databaseFactory;
    if (desktop) {
      ffi.sqfliteFfiInit();
      f = ffi.databaseFactoryFfi;
    }
    final db = await f.openDatabase(path, options: OpenDatabaseOptions(readOnly: true));
    try {
      final meta = <String, String>{};
      for (final r in await db.query('metadata')) {
        meta['${r['name']}'] = '${r['value']}';
      }
      final fmt = (meta['format'] ?? 'png').toLowerCase();
      if (fmt == 'pbf') throw Exception('Vector (pbf) MBTiles are not supported; use a raster archive');
      return MbtilesReader._(db, fmt, int.tryParse(meta['minzoom'] ?? '') ?? 0, int.tryParse(meta['maxzoom'] ?? '') ?? 22);
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  /// @brief Fetch one tile.
  /// @param z Zoom.
  /// @param x Column.
  /// @param y XYZ row (top-left origin, what flutter_map uses).
  /// @return Encoded image bytes, or null if absent.
  /// @note MBTiles stores rows in TMS order (bottom-left origin), hence the flip.
  Future<Uint8List?> tile(int z, int x, int y) async {
    final tmsRow = (1 << z) - 1 - y;
    final rows = await _db.rawQuery(
        'SELECT tile_data FROM tiles WHERE zoom_level=? AND tile_column=? AND tile_row=?', [z, x, tmsRow]);
    if (rows.isEmpty) return null;
    return rows.first['tile_data'] as Uint8List?;
  }

  /// @brief Close the archive.
  Future<void> close() => _db.close();
}

/// 1x1 transparent PNG used when an archive has no tile at a coordinate.
final Uint8List kTransparentPng = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

/// @brief ImageProvider that decodes bytes produced asynchronously.
class _AsyncTileImage extends ImageProvider<_AsyncTileImage> {
  const _AsyncTileImage(this.cacheKey, this.loader);

  /// Identity for the image cache.
  final String cacheKey;

  /// Produces encoded image bytes.
  final Future<Uint8List> Function() loader;

  @override
  Future<_AsyncTileImage> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(_AsyncTileImage key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(codec: _decodeTile(decode), scale: 1);

  Future<ui.Codec> _decodeTile(ImageDecoderCallback decode) async {
    final bytes = await loader();
    return decode(await ui.ImmutableBuffer.fromUint8List(bytes));
  }

  @override
  bool operator ==(Object other) => other is _AsyncTileImage && other.cacheKey == cacheKey;

  @override
  int get hashCode => cacheKey.hashCode;
}

/// @brief flutter_map provider backed by an `.mbtiles` archive.
class MbtilesTileProvider extends TileProvider {
  /// @param reader Open archive.
  MbtilesTileProvider(this.reader);

  /// Archive reader.
  final MbtilesReader reader;

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    final c = coordinates;
    return _AsyncTileImage('mbt:${reader.hashCode}:${c.z}/${c.x}/${c.y}', () async {
      try {
        return await reader.tile(c.z, c.x, c.y) ?? kTransparentPng;
      } catch (_) {
        return kTransparentPng;
      }
    });
  }
}

/// @brief Fallback provider that paints a labelled tactical grid per tile.
class GridTileProvider extends TileProvider {
  /// Colour of grid lines (swapped for dim red in night-vision mode).
  final Color line;

  /// Tile background colour.
  final Color background;

  /// @param line Grid line colour.
  /// @param background Fill colour.
  GridTileProvider({this.line = const Color(0xFF2E5A4C), this.background = const Color(0xFF0B1210)});

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    final c = coordinates;
    return _AsyncTileImage('grid:${line.toARGB32()}:${c.z}/${c.x}/${c.y}', () async {
      const size = 256.0;
      final rec = ui.PictureRecorder();
      final canvas = Canvas(rec, const Rect.fromLTWH(0, 0, size, size));
      canvas.drawRect(const Rect.fromLTWH(0, 0, size, size), Paint()..color = background);
      final p = Paint()
        ..color = line
        ..strokeWidth = 1;
      for (var i = 0.0; i <= size; i += 64) {
        canvas.drawLine(Offset(i, 0), Offset(i, size), p);
        canvas.drawLine(Offset(0, i), Offset(size, i), p);
      }
      final tp = TextPainter(
        text: TextSpan(text: '${c.z}/${c.x}/${c.y}', style: TextStyle(color: line, fontSize: 10)),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, const Offset(4, 4));
      final img = await rec.endRecording().toImage(256, 256);
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      return data!.buffer.asUint8List();
    });
  }
}
