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

  /// A record stored under [date] is the sleep from the night before into
  /// that morning ("前日夜から当日朝"). The sheet labels a row with the date
  /// the night began, so this record goes in the row for the previous day.
  DateTime get nightDate => DateTime(date.year, date.month, date.day - 1);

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

/// Compact label for a duration category in minutes ('16-30', '61-' → '61〜').
String _catShort(String v) => v == '61-' ? '61〜' : v;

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
  static const double _dateColW    = 44.0;
  static const double _summaryColW = 64.0;
  static const double _headerH     = 11.0;
  static const double _upperH      = 24.0; // sleep band
  static const double _lowerH      = 14.0; // times and minutes, as on the sheet

  // Palette taken from the NCNP sheet
  static final _colHeader   = PdfColor.fromHex('#3F4D63'); // axis header
  static final _colInk      = PdfColor.fromHex('#26344F'); // band, text
  static final _colRule     = PdfColor.fromHex('#7E96C0'); // grid lines
  static final _colLowerBg  = PdfColor.fromHex('#E3ECE9'); // lower row tint
  static final _colArrow    = PdfColor.fromHex('#1A1A1A');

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

  /// Renders the sheet. One row per night from [startDate] to [endDate]
  /// (inclusive), keyed by [SleepDayRecord.nightDate]; nights without a
  /// record are left blank, as on the paper sheet, so gaps stay visible.
  static Future<Uint8List> buildPdf({
    required List<SleepDayRecord> records,
    required DateTime startDate,
    required DateTime endDate,
    required pw.Font font,
  }) async {
    final days = daysInRange(startDate, endDate);
    final byDay = {for (final r in records) _dayKey(r.nightDate): r};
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

    // The night of day D is stored under D + 1 (the morning it ended).
    final days  = daysInRange(
      DateTime(startDate.year, startDate.month, startDate.day + 1),
      DateTime(endDate.year, endDate.month, endDate.day + 1),
    );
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
      crossAxisAlignment: pw.CrossAxisAlignment.stretch,
      children: [
        if (isFirst) ...[
          _buildTitle(font, startDate, endDate),
          pw.SizedBox(height: 10),
        ],
        for (var i = 0; i < days.length; i++)
          _buildDayBlock(days[i], byDay[_dayKey(days[i])], font, gridW,
              withLabels: i == 0),
        pw.Spacer(),
        _buildLegend(font),
      ],
    );
  }

  static pw.Widget _buildTitle(
    pw.Font font,
    DateTime start,
    DateTime end,
  ) {
    return pw.Column(
      children: [
        pw.Text('SELF MONITORING',
            style: pw.TextStyle(
                font: font, fontSize: 8, letterSpacing: 4, color: _colInk)),
        pw.SizedBox(height: 2),
        pw.Text('睡眠記録シート',
            style: pw.TextStyle(
                font: font,
                fontSize: 18,
                letterSpacing: 4,
                fontWeight: pw.FontWeight.bold,
                color: _colInk)),
        pw.SizedBox(height: 2),
        pw.Text(
          '${DateFormat('yyyy年M月d日').format(start)}  〜  ${DateFormat('yyyy年M月d日').format(end)}',
          style: pw.TextStyle(font: font, fontSize: 9, color: _colInk),
        ),
      ],
    );
  }

  static pw.Widget _buildLegend(pw.Font font) {
    final small = pw.TextStyle(font: font, fontSize: 5.5, color: PdfColors.grey700);
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.stretch,
      children: [
        pw.Text(
      '日付は布団に入った夜の日付です（12/1の夜に寝て12/2の朝に起きた睡眠は12/1の行）。'
      '↓は布団に入った時刻、↑は布団から出た時刻です。時刻のあとの数字は、寝つくまで／目が覚めてから布団を出るまでにかかった時間（分）です。'
      '斜線は寝ついてから目が覚めるまでの目安で、アプリで選んだ時間の幅の中央の値から描いています（夜中に目が覚めていた時間も含みます）。'
      '中途覚醒は時刻を記録していないため、回数と1回あたりの時間を下の段に記しています。右の睡眠時間は、中途覚醒の合計（回数×1回あたり）も差し引いた値です。',
      style: small,
        ),
        pw.SizedBox(height: 3),
        pw.Text(
          '様式: 睡眠記録シート（国立研究開発法人国立精神・神経医療研究センター 認知行動療法センター）',
          style: small,
          textAlign: pw.TextAlign.center,
        ),
      ],
    );
  }

  /// One day: the axis header, then the band row and the times row, with the
  /// date on the left and sleep / time-in-bed on the right, as on the sheet.
  static pw.Widget _buildDayBlock(
    DateTime date,
    SleepDayRecord? r,
    pw.Font font,
    double gridW, {
    required bool withLabels,
  }) {
    final ink = pw.TextStyle(font: font, fontSize: 7, color: _colInk);
    final rule = pw.BorderSide(color: _colRule, width: 0.5);

    return pw.Column(children: [
      _buildAxisRow(font, gridW, withLabels: withLabels),
      pw.Container(
        decoration: pw.BoxDecoration(border: pw.Border(bottom: rule)),
        child: pw.Row(children: [
          // Date
          pw.Container(
            width: _dateColW,
            height: _upperH + _lowerH,
            color: PdfColors.white,
            alignment: pw.Alignment.center,
            child: pw.Text(
              '${DateFormat('M/d').format(date)}\n(${_weekday(date)})',
              style: ink.copyWith(fontSize: 8),
              textAlign: pw.TextAlign.center,
            ),
          ),
          // Band row + times row
          pw.Container(
            width: gridW,
            decoration: pw.BoxDecoration(
                border: pw.Border(left: rule, right: rule)),
            child: pw.Column(children: [
              pw.SizedBox(
                width: gridW,
                height: _upperH,
                child: pw.CustomPaint(
                  size: PdfPoint(gridW, _upperH),
                  painter: (canvas, size) => _paintUpper(canvas, size, r),
                ),
              ),
              pw.Container(
                width: gridW,
                height: _lowerH,
                color: _colLowerBg,
                child: r == null ? null : _buildTimes(r, font, gridW),
              ),
            ]),
          ),
          // Sleep time / time in bed
          pw.Container(
            width: _summaryColW,
            height: _upperH + _lowerH,
            color: PdfColors.white,
            padding: const pw.EdgeInsets.only(right: 4),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.end,
              mainAxisAlignment: pw.MainAxisAlignment.spaceEvenly,
              children: [
                pw.Text(r == null ? '' : _fmtDuration(r.sleepTimeMinutes),
                    style: ink),
                pw.Text(r == null ? '' : _fmtDuration(r.timeInBedMinutes),
                    style: ink),
              ],
            ),
          ),
        ]),
      ),
    ]);
  }

  static const _labelW = 12.0;

  // Time axis header (15→24→1→14→15). Each label is centred on its hour line
  // (x = i/24 × gridW) so it lines up with the grid below. The first row of a
  // page also carries the column titles, like the top row of the sheet.
  static pw.Widget _buildAxisRow(pw.Font font, double gridW,
      {required bool withLabels}) {
    const hours = [15,16,17,18,19,20,21,22,23,24,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15];
    const half = _labelW / 2;
    final white = pw.TextStyle(font: font, color: PdfColors.white);
    return pw.Container(
      height: withLabels ? _headerH + 8 : _headerH,
      color: _colHeader,
      child: pw.Row(children: [
        pw.SizedBox(
          width: _dateColW - half,
          child: withLabels
              ? pw.Center(child: pw.Text('日付', style: white.copyWith(fontSize: 6)))
              : null,
        ),
        pw.SizedBox(
          width: gridW + _labelW,
          child: pw.Stack(
            children: [
              for (var i = 0; i < hours.length; i++)
                pw.Positioned(
                  left: i / 24.0 * gridW,
                  top: 0,
                  bottom: 0,
                  child: pw.SizedBox(
                    width: _labelW,
                    child: pw.Center(
                      child: pw.Text('${hours[i]}',
                          style: white.copyWith(fontSize: withLabels ? 7 : 6)),
                    ),
                  ),
                ),
            ],
          ),
        ),
        pw.SizedBox(
          width: _summaryColW - half,
          child: withLabels
              ? pw.Column(
                  mainAxisAlignment: pw.MainAxisAlignment.center,
                  children: [
                    pw.Text('睡眠時間', style: white.copyWith(fontSize: 5.5)),
                    pw.Text('布団時間', style: white.copyWith(fontSize: 5.5)),
                  ],
                )
              : null,
        ),
      ]),
    );
  }

  // ─── Times row: "23:00(16-30)" under ↓, "7:00(0-15)" under ↑ ─────────────────

  static const _timeFontSize = 6.5;
  static const _labelGap = 3.0;

  /// Rough text width for the bundled Noto Sans JP: Latin digits and
  /// punctuation are about half an em, kana/kanji a full em. Only used to keep
  /// labels apart, so it errs on the wide side.
  static double _textW(String t) =>
      t.runes.fold(0.0, (w, c) => w + (c < 0x80 ? 0.58 : 1.0)) * _timeFontSize + 2;

  static pw.Widget _buildTimes(SleepDayRecord r, pw.Font font, double gridW) {
    final style = pw.TextStyle(font: font, fontSize: _timeFontSize, color: _colInk);
    final bedX = _axisX(_axisMinutes(r.bedTime), gridW);
    final upX  = _axisX(_getUpAxis(r), gridW);

    final bedText = '${DateFormat('H:mm').format(r.bedTime)}${_paren(r.sleepOnsetField)}';
    var upText    = '${DateFormat('H:mm').format(r.getUpTime)}${_paren(r.wakeToRiseField)}';
    final waso    = _wasoText(r);

    // A box [left, left + width) kept inside the grid.
    (double, double) box(double left, double w) => (left.clamp(0.0, gridW - w), w);
    (double, double) centred(double x, String t) => box(x - _textW(t) / 2, _textW(t));
    bool apart((double, double) a, (double, double) b) =>
        a.$1 + a.$2 + _labelGap <= b.$1 || b.$1 + b.$2 + _labelGap <= a.$1;

    // Like the sheet, each time sits centred under its arrow. When the two
    // would touch (nights of a few hours), each moves outward instead: the
    // left arrow's time to its left, the right arrow's time to its right.
    // ↑ is usually right of ↓, but a long stay in bed can wrap it to the left.
    final bedLeft = bedX <= upX;
    var bedBox = centred(bedX, bedText);
    var upBox  = centred(upX, upText);
    if (!apart(bedBox, upBox)) {
      bedBox = bedLeft
          ? box(bedX - _textW(bedText), _textW(bedText))
          : box(bedX, _textW(bedText));
      upBox = bedLeft
          ? box(upX, _textW(upText))
          : box(upX - _textW(upText), _textW(upText));
    }
    // Near the grid edges the clamping (or a widened label, below) can still
    // push them together. Then move them apart as little as possible, keeping
    // the left-right order: first slide the left label further left, and only
    // if it has hit the grid edge push the right label right.
    void separate() {
      if (apart(bedBox, upBox)) return;
      var (l, r) = bedLeft ? (bedBox, upBox) : (upBox, bedBox);
      final lLeft = (r.$1 - _labelGap - l.$2).clamp(0.0, l.$1);
      l = (lLeft, l.$2);
      if (!apart(l, r)) {
        r = ((l.$1 + l.$2 + _labelGap).clamp(0.0, gridW - r.$2), r.$2);
      }
      if (bedLeft) {
        bedBox = l;
        upBox = r;
      } else {
        upBox = l;
        bedBox = r;
      }
    }
    separate();

    // The awakening note takes the first free spot: midway between the
    // arrows, after the get-up time, before the bed time, or outside the
    // pair. The times themselves never move for it.
    String? middle;
    (double, double)? middleBox;
    if (waso != null) {
      final w = _textW(waso);
      final (lBox, rBox) = bedLeft ? (bedBox, upBox) : (upBox, bedBox);
      final candidates = [
        if (upX > bedX) ((bedX + upX) / 2 - w / 2, w),
        (upBox.$1 + upBox.$2 + _labelGap * 2, w),
        (bedBox.$1 - _labelGap * 2 - w, w),
        // When ↑ has wrapped left of ↓ the two spots above lie between the
        // labels, so also try outside the pair on either side.
        if (!bedLeft) (rBox.$1 + rBox.$2 + _labelGap * 2, w),
        if (!bedLeft) (lBox.$1 - _labelGap * 2 - w, w),
      ];
      for (final c in candidates) {
        final fits = c.$1 >= 0 && c.$1 + c.$2 <= gridW;
        if (fits && apart(c, bedBox) && apart(c, upBox)) {
          middle = waso;
          middleBox = c;
          break;
        }
      }
      if (middle == null) {
        upText = '$upText  $waso';
        upBox = box(upBox.$1, _textW(upText));
        separate();
      }
    }

    pw.Widget label(String text, (double, double) bx) => pw.Positioned(
          left: bx.$1,
          top: 0,
          bottom: 0,
          child: pw.Container(
            width: bx.$2,
            alignment: pw.Alignment.center,
            child: pw.Text(text, style: style, maxLines: 1, softWrap: false),
          ),
        );

    return pw.Stack(children: [
      label(bedText, bedBox),
      if (middle != null) label(middle, middleBox!),
      label(upText, upBox),
    ]);
  }

  /// '(16-30)' for a picked duration category, '' when none was picked.
  static String _paren(String field) =>
      _catToMin(field) > 0 ? '(${_catShort(field)})' : '';

  static String? _wasoText(SleepDayRecord r) {
    if (r.noa <= 0) return null;
    return r.wasoAverageMinutes > 0
        ? '中途覚醒${r.noa}回(1回${_catShort(r.wasoField)})'
        : '中途覚醒${r.noa}回';
  }

  // ─── Custom paint: grid, sleep band, arrows ─────────────────────────────────

  /// Draws the band row. Axis minutes may run past 24h (e.g. bed 06:00 →
  /// get up 15:30); anything past the right edge wraps to the left edge, so
  /// the band never disappears. PDF coordinates: y grows upwards.
  static void _paintUpper(PdfGraphics g, PdfPoint size, SleepDayRecord? r) {
    final w = size.x;
    final h = size.y;

    g.setFillColor(PdfColors.white);
    g.drawRect(0, 0, w, h);
    g.fillPath();
    _paintGrid(g, size);
    if (r == null) return;

    final bedStart   = _axisMinutes(r.bedTime);
    final bedEnd     = bedStart + r.timeInBedMinutes;
    final sleepStart = bedStart + r.sleepOnsetMinutes;
    final sleepEnd   = bedEnd - r.wakeToRiseMinutes;

    // Sleep: outlined box with diagonal hatching, as drawn on the sheet.
    const top = 3.5, bottom = 3.5;
    final bandH = h - top - bottom;
    for (final (sx, ex) in _axisSegments(sleepStart, sleepEnd, w)) {
      final sw = ex - sx;
      g.setFillColor(PdfColors.white);
      g.drawRect(sx, bottom, sw, bandH);
      g.fillPath();

      g.setStrokeColor(_colInk);
      g.setLineWidth(0.6);
      const spacing = 2.6;
      for (var d = -bandH; d <= sw; d += spacing) {
        final seg = _clipLine(
          sx + d, bottom, sx + d + bandH, bottom + bandH,
          sx, bottom, sx + sw, bottom + bandH,
        );
        if (seg != null) {
          g.moveTo(seg[0], seg[1]);
          g.lineTo(seg[2], seg[3]);
          g.strokePath();
        }
      }
      g.setLineWidth(0.9);
      g.drawRect(sx, bottom, sw, bandH);
      g.strokePath();
    }

    // ↓ at bed time, ↑ at get-up time.
    _paintArrow(g, _axisX(bedStart % _dayMinutes, w), h, down: true);
    _paintArrow(g, _axisX(_getUpAxis(r), w), h, down: false);
  }

  static void _paintArrow(PdfGraphics g, double x, double h, {required bool down}) {
    const head = 2.2;
    final tip  = down ? 2.5 : h - 2.5;
    final tail = down ? h - 2.5 : 2.5;
    g.setStrokeColor(_colArrow);
    g.setLineWidth(0.9);
    g.moveTo(x, tail);
    g.lineTo(x, tip + (down ? head : -head));
    g.strokePath();
    g.setFillColor(_colArrow);
    final back = down ? tip + head * 1.6 : tip - head * 1.6;
    g.moveTo(x, tip);
    g.lineTo(x - head, back);
    g.lineTo(x + head, back);
    g.closePath();
    g.fillPath();
  }

  static const _dayMinutes = 24 * 60;

  /// Get-up position on the axis (0–1440). A get-up landing exactly on 15:00
  /// stays at the right edge where its band ends (1440), not at the left edge.
  static int _getUpAxis(SleepDayRecord r) {
    final end = (_axisMinutes(r.bedTime) + r.timeInBedMinutes) % _dayMinutes;
    return end == 0 && r.timeInBedMinutes > 0 ? _dayMinutes : end;
  }

  static double _axisX(int minutes, double w) => minutes / _dayMinutes * w;

  /// Splits [start, end) (axis minutes) into at most two x-ranges inside the
  /// grid, wrapping whatever runs past the right edge. start may itself be
  /// past 24h (bed 14:50 + 23 min onset), so both ends shift back a day first.
  static List<(double, double)> _axisSegments(int start, int end, double w) {
    if (end <= start) return const [];
    if (start >= _dayMinutes) {
      start -= _dayMinutes;
      end -= _dayMinutes;
    }
    final clampedEnd = end.clamp(start, start + _dayMinutes);
    if (clampedEnd <= _dayMinutes) {
      return [(_axisX(start, w), _axisX(clampedEnd, w))];
    }
    return [
      (_axisX(start, w), w),
      (0.0, _axisX(clampedEnd - _dayMinutes, w)),
    ];
  }

  /// Hour lines, dashed half-hour lines, and a heavier line at midnight.
  static void _paintGrid(PdfGraphics g, PdfPoint size) {
    g.setStrokeColor(_colRule);
    for (var i = 1; i < 48; i++) {
      final x = i / 48.0 * size.x;
      if (i.isOdd) {
        g.setLineWidth(0.3);
        g.setLineDashPattern([1, 1]);
      } else {
        g.setLineWidth(i == 18 ? 1.0 : 0.5); // i == 18 → 24:00
        g.setLineDashPattern();
      }
      g.moveTo(x, 0);
      g.lineTo(x, size.y);
      g.strokePath();
    }
    g.setLineDashPattern();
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
    // A static Regular instance: the pdf package ignores variable-font axes,
    // and the variable font's default instance is Thin (wght 100).
    final data = await rootBundle.load('assets/NotoSansJP-Regular.ttf');
    return pw.Font.ttf(data.buffer.asByteData());
  }
}
