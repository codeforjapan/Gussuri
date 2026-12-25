import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/services.dart';
import 'package:gussuri/helper/DeviceData.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

// ─── Data model ────────────────────────────────────────────────────────────────

class SleepDayRecord {
  final DateTime date;
  final DateTime bedTime;
  final DateTime getUpTime;
  // NOTE: DB field names SOL/TASAFA are semantically swapped in the existing data.
  //   DB 'TASAFA' → sleep onset latency (布団に入ってから眠りにつくまで)
  //   DB 'SOL'    → wake-to-rise time  (目覚めてから布団を出るまで)
  final String sleepOnsetField; // from DB 'TASAFA'
  final String wakeToRiseField; // from DB 'SOL'
  final String wasoField;       // from DB 'WASO'
  final int noa;
  final int dysfunction;

  const SleepDayRecord({
    required this.date,
    required this.bedTime,
    required this.getUpTime,
    required this.sleepOnsetField,
    required this.wakeToRiseField,
    required this.wasoField,
    required this.noa,
    required this.dysfunction,
  });

  int get sleepOnsetMinutes  => _catToMin(sleepOnsetField);
  int get wakeToRiseMinutes  => _catToMin(wakeToRiseField);

  /// WASO is entered as the *average* length of one awakening
  /// (the input asks "複数回の場合は平均を教えてください"), so the total
  /// time awake during the night is NOA × average.
  int get wasoAverageMinutes => _catToMin(wasoField);
  int get wasoTotalMinutes   => noa > 0 ? noa * wasoAverageMinutes : 0;

  /// The input screen stores bed/get-up times on the same calendar date, so a
  /// get-up time earlier than the bed time means the next morning (same rule
  /// as input.dart / edit.dart / calendar.dart). Taken modulo 24h so that
  /// records whose two dates drifted apart still give a 0–24h duration.
  int get timeInBedMinutes =>
      getUpTime.difference(bedTime).inMinutes % (24 * 60);

  int get sleepTimeMinutes =>
      (timeInBedMinutes - sleepOnsetMinutes - wakeToRiseMinutes - wasoTotalMinutes)
          .clamp(0, 24 * 60);
}

int _catToMin(String? v) => switch (v) {
  '0-15'  => 8,
  '16-30' => 23,
  '31-45' => 38,
  '46-60' => 53,
  '61-'   => 75,
  _       => 0,
};

/// Human-readable label for a duration category ('61-' → '61分以上').
String _catLabel(String v) => v == '61-' ? '61分以上' : '$v分';

// ─── Generator ─────────────────────────────────────────────────────────────────

class SleepLogPdfGenerator {
  static const _rowsPerPage = 14;

  /// Longest range one export may cover: 93 days, so any 3-month span such
  /// as Jul 15 – Oct 15 fits (7 pages). Every day gets a row, so an unbounded
  /// range (the picker goes back to 2010) would produce hundreds of pages.
  static const maxDays = 93;

  // Layout: A4 portrait with 20pt margins (availableWidth ≈ 555pt). The
  // margins must live in the page format itself — PdfPageFormat.a4 carries
  // 2cm defaults, and pw.Page(margin: …) does not change
  // ctx.page.pageFormat.availableWidth, which the grid width is derived from.
  static final _pageFormat = PdfPageFormat.a4.copyWith(
    marginTop: 20, marginBottom: 20, marginLeft: 20, marginRight: 20,
  );
  static const double _dateColW    = 50.0;
  static const double _summaryColW = 72.0;
  static const double _headerH     = 11.0;
  static const double _dataH       = 26.0;
  static const double _secondaryH  = 13.0;

  // Palette (mimics the blue NCNP sheet)
  static final _colDarkNavy   = PdfColor.fromHex('#2C3E6E');
  static final _colLightBlue  = PdfColor.fromHex('#C8DCEA');
  static final _colBedFill    = PdfColor.fromHex('#8BA3C8');
  static final _colSleepFill  = PdfColor.fromHex('#1E3A6E');
  static final _colMarker     = PdfColor.fromHex('#E91E8C');

  // ─── Public entry point ────────────────────────────────────────────────────

  static Future<File> generateAndSave({
    required DateTime startDate,
    required DateTime endDate,
  }) async {
    final dayCount = daysInRange(startDate, endDate).length;
    if (dayCount == 0 || dayCount > maxDays) {
      throw ArgumentError('PDF export range must be 1–$maxDays days, got $dayCount');
    }
    final records = await _fetchRecords(startDate, endDate);
    final font    = await _loadFont();
    final bytes   = await buildPdf(
      records: records,
      startDate: startDate,
      endDate: endDate,
      font: font,
    );

    final dir      = await getTemporaryDirectory();
    final fileName =
        'sleep_log_${DateFormat('yyyyMMdd').format(startDate)}-${DateFormat('yyyyMMdd').format(endDate)}.pdf';
    final file = File('${dir.path}/$fileName');
    await file.writeAsBytes(bytes);
    return file;
  }

  /// Renders the sheet. One row per calendar day from [startDate] to
  /// [endDate] (inclusive); days without a record are left blank, as on the
  /// paper sheet, so gaps in the log stay visible.
  static Future<Uint8List> buildPdf({
    required List<SleepDayRecord> records,
    required DateTime startDate,
    required DateTime endDate,
    required pw.Font font,
  }) async {
    final days = daysInRange(startDate, endDate);
    final byDay = {for (final r in records) _dayKey(r.date): r};
    final pdf = pw.Document();

    final pages = <List<DateTime>>[];
    for (var i = 0; i < days.length; i += _rowsPerPage) {
      pages.add(days.sublist(i, (i + _rowsPerPage).clamp(0, days.length)));
    }
    if (pages.isEmpty) pages.add([]);

    for (var i = 0; i < pages.length; i++) {
      pdf.addPage(pw.Page(
        pageFormat: _pageFormat,
        build: (ctx) => _buildPage(
          ctx, pages[i], byDay, font,
          isFirst: i == 0,
          startDate: startDate,
          endDate: endDate,
        ),
      ));
    }
    return pdf.save();
  }

  /// Calendar days from [start] to [end] inclusive, ignoring time of day.
  /// Built with DateTime(y, m, d + i) rather than adding 24h so DST shifts
  /// cannot skip or repeat a day.
  static List<DateTime> daysInRange(DateTime start, DateTime end) {
    final first = DateTime(start.year, start.month, start.day);
    final last  = DateTime(end.year, end.month, end.day);
    final days  = <DateTime>[];
    for (var i = 0;; i++) {
      final d = DateTime(first.year, first.month, first.day + i);
      if (d.isAfter(last)) break;
      days.add(d);
    }
    return days;
  }

  static String _dayKey(DateTime d) => '${d.year}-${d.month}-${d.day}';

  // ─── Firestore fetch ────────────────────────────────────────────────────────

  static Future<List<SleepDayRecord>> _fetchRecords(
    DateTime startDate,
    DateTime endDate,
  ) async {
    final deviceId = await DeviceData.getDeviceUniqueId();

    final days  = daysInRange(startDate, endDate);
    if (days.isEmpty) return [];
    final first = days.first;
    final last  = days.last;

    // 月単位でまとめて並列取得
    final monthKeys = <String, (String, String)>{};
    for (final date in days) {
      final key = '${date.year}-${date.month.toString().padLeft(2, '0')}';
      monthKeys[key] = (date.year.toString(), date.month.toString().padLeft(2, '0'));
    }
    final monthList = monthKeys.values.toList();
    final snaps = await Future.wait(
      monthList.map((ym) => FirebaseFirestore.instance
          .collection(deviceId)
          .doc(ym.$1)
          .collection(ym.$2)
          .get()),
    );

    DateTime parseTs(dynamic v) =>
        v is Timestamp ? v.toDate().toLocal() : DateTime.parse(v.toString());

    final records = <SleepDayRecord>[];
    for (var i = 0; i < snaps.length; i++) {
      final (yearStr, monthStr) = monthList[i];
      final year  = int.parse(yearStr);
      final month = int.parse(monthStr);
      for (final doc in snaps[i].docs) {
        final day = int.tryParse(doc.id);
        if (day == null) continue;
        final date = DateTime(year, month, day);
        if (date.isBefore(first) || date.isAfter(last)) continue;
        try {
          final d = doc.data();
          records.add(SleepDayRecord(
            date:            date,
            bedTime:         parseTs(d['bed_time']),
            getUpTime:       parseTs(d['get_up_time']),
            sleepOnsetField: (d['TASAFA'] ?? '') as String,
            wakeToRiseField: (d['SOL']    ?? '') as String,
            wasoField:       (d['WASO']   ?? '') as String,
            noa:             (d['NOA']    as int?) ?? 0,
            dysfunction:     (d['dysfunction'] as int?) ?? 0,
          ));
        } catch (e, st) {
          // Leave the day blank on the sheet, but report it so malformed
          // documents do not disappear unnoticed.
          FirebaseCrashlytics.instance.recordError(
            e, st,
            reason: 'PDF export: skipped unreadable sleep record',
          );
          continue;
        }
      }
    }
    return records;
  }

  // ─── Page layout ────────────────────────────────────────────────────────────

  static pw.Widget _buildPage(
    pw.Context ctx,
    List<DateTime> days,
    Map<String, SleepDayRecord> byDay,
    pw.Font font, {
    required bool isFirst,
    required DateTime startDate,
    required DateTime endDate,
  }) {
    final gridW = ctx.page.pageFormat.availableWidth - _dateColW - _summaryColW;

    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        if (isFirst) ...[
          _buildTitle(font, startDate, endDate),
          pw.SizedBox(height: 8),
        ],
        ...days.map((d) => _buildDayBlock(d, byDay[_dayKey(d)], font, gridW)),
      ],
    );
  }

  static pw.Widget _buildTitle(
    pw.Font font,
    DateTime start,
    DateTime end,
  ) {
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Text('SELF MONITORING',
            style: pw.TextStyle(font: font, fontSize: 8, color: PdfColors.grey600)),
        pw.Text('睡眠記録シート',
            style: pw.TextStyle(font: font, fontSize: 20, fontWeight: pw.FontWeight.bold)),
        pw.Text(
          '${DateFormat('yyyy年M月d日').format(start)}  〜  ${DateFormat('yyyy年M月d日').format(end)}',
          style: pw.TextStyle(font: font, fontSize: 9),
        ),
      ],
    );
  }

  static pw.Widget _buildDayBlock(
    DateTime date,
    SleepDayRecord? r,
    pw.Font font,
    double gridW,
  ) {
    return pw.Column(children: [
      _buildAxisRow(font, gridW),
      _buildDataRow(date, r, font, gridW),
      _buildSubRow(r, font, gridW),
    ]);
  }

  static const _labelW = 12.0;

  // Time axis header (dark navy, 15→24→1→14→15). Each label is centred on
  // its hour line (x = i/24 × gridW) so it lines up with the grid below.
  static pw.Widget _buildAxisRow(pw.Font font, double gridW) {
    const hours = [15,16,17,18,19,20,21,22,23,24,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15];
    const half = _labelW / 2;
    return pw.Container(
      height: _headerH,
      color: _colDarkNavy,
      child: pw.Row(children: [
        pw.SizedBox(width: _dateColW - half),
        pw.SizedBox(
          width: gridW + _labelW,
          height: _headerH,
          child: pw.Stack(
            children: [
              for (var i = 0; i < hours.length; i++)
                pw.Positioned(
                  left: i / 24.0 * gridW,
                  top: 0,
                  child: pw.SizedBox(
                    width: _labelW,
                    height: _headerH,
                    child: pw.Center(
                      child: pw.Text('${hours[i]}',
                          style: pw.TextStyle(
                              font: font, fontSize: 5.5, color: PdfColors.white)),
                    ),
                  ),
                ),
            ],
          ),
        ),
        pw.SizedBox(width: _summaryColW - half),
      ]),
    );
  }

  // Main data row: date + sleep grid + sleep time. A day without a record
  // keeps the date and an empty grid, like a blank line on the paper sheet.
  static pw.Widget _buildDataRow(
    DateTime date,
    SleepDayRecord? r,
    pw.Font font,
    double gridW,
  ) {
    // Axis minutes, unwrapped (may exceed 1440; _paintBand wraps them).
    var bedStart = 0, bedEnd = 0;
    if (r != null) {
      bedStart = _axisMinutes(r.bedTime);
      bedEnd   = bedStart + r.timeInBedMinutes;
    }
    final sleepStart = r == null ? 0 : bedStart + r.sleepOnsetMinutes;
    final sleepEnd   = r == null ? 0 : bedEnd - r.wakeToRiseMinutes;

    return pw.Container(
      height: _dataH,
      color: _colLightBlue,
      child: pw.Row(children: [
        // Date
        pw.Container(
          width: _dateColW,
          alignment: pw.Alignment.center,
          child: pw.Text(
            '${DateFormat('M/d').format(date)}\n(${_weekday(date)})',
            style: pw.TextStyle(font: font, fontSize: 7),
            textAlign: pw.TextAlign.center,
          ),
        ),
        // Sleep band grid
        pw.SizedBox(
          width: gridW,
          height: _dataH,
          child: pw.CustomPaint(
            size: PdfPoint(gridW, _dataH),
            painter: (canvas, size) => r == null
                ? _paintGrid(canvas, size)
                : _paintBand(
                    canvas, size,
                    bedStart: bedStart, bedEnd: bedEnd,
                    sleepStart: sleepStart, sleepEnd: sleepEnd,
                  ),
          ),
        ),
        // Sleep time
        pw.Container(
          width: _summaryColW,
          alignment: pw.Alignment.centerRight,
          padding: const pw.EdgeInsets.only(right: 4),
          child: pw.Text(
              r == null ? '' : '睡眠 ${_fmtDuration(r.sleepTimeMinutes)}',
              style: pw.TextStyle(font: font, fontSize: 6.5)),
        ),
      ]),
    );
  }

  // Secondary row: awakenings + time-in-bed
  static pw.Widget _buildSubRow(SleepDayRecord? r, pw.Font font, double gridW) {
    final String wasoText;
    if (r == null) {
      wasoText = '';
    } else if (r.noa > 0 && r.wasoAverageMinutes > 0) {
      // '0' (never picked) and '' both map to 0 min and are not shown.
      wasoText = '中途覚醒: ${r.noa}回（1回平均 ${_catLabel(r.wasoField)}）';
    } else {
      wasoText = '中途覚醒: ${r.noa}回';
    }

    return pw.Container(
      height: _secondaryH,
      child: pw.Row(children: [
        pw.SizedBox(width: _dateColW),
        pw.Expanded(
          child: pw.Container(
            color: PdfColors.white,
            padding: const pw.EdgeInsets.symmetric(horizontal: 4),
            alignment: pw.Alignment.centerLeft,
            child: pw.Text(
              wasoText,
              style: pw.TextStyle(font: font, fontSize: 6, color: PdfColors.grey700),
            ),
          ),
        ),
        pw.Container(
          width: _summaryColW,
          color: PdfColors.white,
          alignment: pw.Alignment.centerRight,
          padding: const pw.EdgeInsets.only(right: 4),
          child: pw.Text(
              r == null ? '' : '布団 ${_fmtDuration(r.timeInBedMinutes)}',
              style: pw.TextStyle(font: font, fontSize: 6.5)),
        ),
      ]),
    );
  }

  // ─── Custom paint: sleep band ───────────────────────────────────────────────

  /// Draws one night. All arguments are minutes on the 15:00-based axis and
  /// may run past 24h (e.g. bed 06:00 → get up 15:30); anything past the
  /// right edge wraps to the left edge, so the band never disappears.
  static void _paintBand(
    PdfGraphics g,
    PdfPoint size, {
    required int bedStart,
    required int bedEnd,
    required int sleepStart,
    required int sleepEnd,
  }) {
    final w = size.x;
    final h = size.y;

    // 1. Bed area (light blue fill)
    g.setFillColor(_colBedFill);
    for (final (x0, x1) in _axisSegments(bedStart, bedEnd, w)) {
      g.drawRect(x0, 1, x1 - x0, h - 2);
      g.fillPath();
    }

    // 2. Sleep band: dark fill + diagonal hatching
    for (final (sx, ex) in _axisSegments(sleepStart, sleepEnd, w)) {
      final sw = ex - sx;
      g.setFillColor(_colSleepFill);
      g.drawRect(sx, 1, sw, h - 2);
      g.fillPath();

      g.setStrokeColor(PdfColors.white);
      g.setLineWidth(0.5);
      const spacing = 4.0;
      final bandH = h - 2;
      for (var d = -bandH; d <= sw; d += spacing) {
        final seg = _clipLine(
          sx + d, 1.0, sx + d + bandH, h - 1.0,
          sx, 1.0, sx + sw, h - 1.0,
        );
        if (seg != null) {
          g.moveTo(seg[0], seg[1]);
          g.lineTo(seg[2], seg[3]);
          g.strokePath();
        }
      }
    }

    // 3. Hourly vertical grid lines
    _paintGrid(g, size);

    // 4. Bed-time / get-up-time markers
    g.setFillColor(_colMarker);
    for (final m in [bedStart, bedEnd]) {
      g.drawEllipse(_axisX(m % _dayMinutes, w), h / 2, 2.5, 2.5);
      g.fillPath();
    }
  }

  static const _dayMinutes = 24 * 60;

  static double _axisX(int minutes, double w) => minutes / _dayMinutes * w;

  /// Splits [start, end) (axis minutes, start in [0, 1440)) into at most two
  /// x-ranges inside the grid, wrapping whatever runs past the right edge.
  static List<(double, double)> _axisSegments(int start, int end, double w) {
    if (end <= start) return const [];
    final clampedEnd = end.clamp(start, start + _dayMinutes);
    if (clampedEnd <= _dayMinutes) {
      return [(_axisX(start, w), _axisX(clampedEnd, w))];
    }
    return [
      (_axisX(start, w), w),
      (0.0, _axisX(clampedEnd - _dayMinutes, w)),
    ];
  }

  static void _paintGrid(PdfGraphics g, PdfPoint size) {
    g.setStrokeColor(PdfColors.grey);
    g.setLineWidth(0.2);
    for (var i = 1; i < 24; i++) {
      final x = i / 24.0 * size.x;
      g.moveTo(x, 0);
      g.lineTo(x, size.y);
      g.strokePath();
    }
  }

  // ─── Helpers ────────────────────────────────────────────────────────────────

  // Minutes since 15:00 on the 24h axis (0–1439).
  static int _axisMinutes(DateTime t) => ((t.hour - 15 + 24) % 24) * 60 + t.minute;

  // Liang-Barsky line clipping to axis-aligned rectangle.
  static List<double>? _clipLine(
    double x1, double y1, double x2, double y2,
    double xMin, double yMin, double xMax, double yMax,
  ) {
    final dx = x2 - x1;
    final dy = y2 - y1;
    double t0 = 0, t1 = 1;
    final p = [-dx, dx, -dy, dy];
    final q = [x1 - xMin, xMax - x1, y1 - yMin, yMax - y1];
    for (var i = 0; i < 4; i++) {
      if (p[i] == 0) {
        if (q[i] < 0) return null;
      } else {
        final t = q[i] / p[i];
        if (p[i] < 0) {
          if (t > t0) t0 = t;
        } else {
          if (t < t1) t1 = t;
        }
      }
    }
    if (t0 > t1) return null;
    return [x1 + t0 * dx, y1 + t0 * dy, x1 + t1 * dx, y1 + t1 * dy];
  }

  static String _fmtDuration(int minutes) {
    final h = minutes ~/ 60;
    final m = minutes % 60;
    return '$h時間$m分';
  }

  static String _weekday(DateTime d) =>
      const ['月', '火', '水', '木', '金', '土', '日'][d.weekday - 1];

  static Future<pw.Font> _loadFont() async {
    final data = await rootBundle.load('assets/NotoSansJP-VariableFont_wght.ttf');
    return pw.Font.ttf(data.buffer.asByteData());
  }
}
