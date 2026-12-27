import 'package:material_ui/material_ui.dart';

abstract final class Brand {
  static const pine = Color(0xFF0D3B38);
  static const pineDeep = Color(0xFF082826);
  static const mint = Color(0xFF8FD6C0);
  static const coral = Color(0xFFE9683F);
  static const paper = Color(0xFFF5F6F3);
  static const line = Color(0xFFDDE2DD);
  static const ink = Color(0xFF16211F);
  static const muted = Color(0xFF5B6966);
  static const danger = Color(0xFFA8321A);

  static ThemeData theme() {
    final scheme = ColorScheme.fromSeed(
      seedColor: pine,
      primary: pine,
      error: danger,
      surface: Colors.white,
      onSurface: ink,
    );
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(8),
    );
    const buttonPadding = EdgeInsets.symmetric(horizontal: 18, vertical: 16);
    OutlineInputBorder border(Color color, [double width = 1]) =>
        OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: color, width: width),
        );
    return ThemeData(
      colorScheme: scheme,
      scaffoldBackgroundColor: paper,
      dividerColor: line,
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(shape: shape, padding: buttonPadding),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          shape: shape,
          padding: buttonPadding,
          side: const BorderSide(color: line),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: Colors.white,
        isDense: true,
        contentPadding: const EdgeInsets.all(14),
        errorMaxLines: 3,
        enabledBorder: border(line),
        focusedBorder: border(pine, 2),
        errorBorder: border(danger),
        focusedErrorBorder: border(danger, 2),
      ),
    );
  }
}

/// Знак: разомкнутый периметр с защищённым ядром.
class PerimetrMark extends StatelessWidget {
  const PerimetrMark({super.key, this.size = 40, this.color = Colors.white});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: CustomPaint(size: Size.square(size), painter: _MarkPainter(color)),
  );
}

class _MarkPainter extends CustomPainter {
  const _MarkPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 40;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5 * s
      ..strokeJoin = StrokeJoin.miter;
    canvas.drawPath(
      Path()
        ..moveTo(24 * s, 4.5 * s)
        ..lineTo(4.5 * s, 4.5 * s)
        ..lineTo(4.5 * s, 35.5 * s)
        ..lineTo(35.5 * s, 35.5 * s)
        ..lineTo(35.5 * s, 16 * s),
      stroke,
    );
    canvas.drawRect(
      Rect.fromLTWH(14 * s, 14 * s, 12 * s, 12 * s),
      Paint()..color = color,
    );
    canvas.drawRect(
      Rect.fromLTWH(30 * s, 2 * s, 8 * s, 8 * s),
      Paint()..color = Brand.coral,
    );
  }

  @override
  bool shouldRepaint(_MarkPainter oldDelegate) => oldDelegate.color != color;
}

class QaBadge extends StatelessWidget {
  const QaBadge({super.key});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(
      color: Brand.coral,
      borderRadius: BorderRadius.circular(5),
    ),
    child: const Text(
      'QA-режим',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: Brand.pineDeep,
        fontSize: 12,
        fontWeight: FontWeight.w700,
      ),
    ),
  );
}

/// Строка состояния с текстом, а не только цветом.
class Notice extends StatelessWidget {
  const Notice(this.text, {super.key, this.isError = false, this.onClose});

  final String text;
  final bool isError;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final color = isError ? Brand.danger : Brand.pine;
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
        decoration: BoxDecoration(
          color: Color.alphaBlend(color.withValues(alpha: .08), Colors.white),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Icon(
              isError ? Icons.error_outline : Icons.check_circle_outline,
              color: color,
              size: 20,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                text,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: color, height: 1.35),
              ),
            ),
            if (onClose != null)
              IconButton(
                onPressed: onClose,
                tooltip: 'Скрыть сообщение',
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.close, size: 18, color: color),
              ),
          ],
        ),
      ),
    );
  }
}
