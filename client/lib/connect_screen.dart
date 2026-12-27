import 'package:material_ui/material_ui.dart';

import 'brand.dart';
import 'core.dart';

class ConnectScreen extends StatefulWidget {
  const ConnectScreen({
    super.key,
    required this.onConnect,
    this.onDemo,
    this.notice,
  });

  final Future<void> Function(CloudProfile, DeviceCredentials) onConnect;
  final Future<void> Function()? onDemo;
  final String? notice;

  @override
  State<ConnectScreen> createState() => _ConnectScreenState();
}

class _ConnectScreenState extends State<ConnectScreen> {
  final _form = GlobalKey<FormState>();
  final _profile = TextEditingController();
  final _device = TextEditingController();
  final _secret = TextEditingController();
  bool _busy = false;
  bool _showSecret = false;
  late String? _error = widget.notice;

  @override
  void dispose() {
    for (final controller in [_profile, _device, _secret]) {
      controller
        ..clear()
        ..dispose();
    }
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    String? message;
    try {
      await action();
    } on ProfileException catch (error) {
      message = error.message;
    } on CloudException catch (error) {
      message = error.message;
    } catch (_) {
      message = 'Не удалось подключиться. Повторите попытку.';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = message;
    });
  }

  void _submit() {
    if (!_form.currentState!.validate()) return;
    _run(
      () => widget.onConnect(
        CloudProfile.parse(_profile.text),
        DeviceCredentials.parse(_device.text.trim(), _secret.text.trim()),
      ),
    );
  }

  static String? _check(void Function() parse) {
    try {
      parse();
      return null;
    } on ProfileException catch (error) {
      return error.message;
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: LayoutBuilder(
      builder: (context, box) => Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (box.maxWidth >= 720)
            SizedBox(
              width: (box.maxWidth * .38).clamp(280, 520),
              child: const _BrandPanel(),
            ),
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 36,
                  vertical: 32,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: _buildForm(context, compact: box.maxWidth < 720),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _buildForm(BuildContext context, {required bool compact}) => Form(
    key: _form,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (compact) ...[
          const Row(
            children: [
              PerimetrMark(size: 32, color: Brand.pine),
              SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Периметр Облако',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
        ],
        const Text(
          'Подключение',
          style: TextStyle(fontSize: 26, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 6),
        const Text(
          'Профиль и данные устройства выдаёт администратор.',
          style: TextStyle(color: Brand.muted, height: 1.4),
        ),
        const SizedBox(height: 20),
        if (_error case final error?) ...[
          Notice(error, isError: true),
          const SizedBox(height: 16),
        ],
        if (widget.onDemo case final demo?) ...[
          _DemoCard(onPressed: _busy ? null : () => _run(demo)),
          const SizedBox(height: 24),
        ],
        _field(
          name: 'profile',
          label: 'Профиль подключения (JSON)',
          controller: _profile,
          lines: 4,
          hint: 'Вставьте текст из доверенного источника',
          validator: (text) => _check(() => CloudProfile.parse(text ?? '')),
        ),
        _field(
          name: 'device',
          label: 'ID устройства',
          controller: _device,
          hint: '32 символа',
          validator: (text) => _check(
            // Секрет-заглушка: здесь проверяется только идентификатор.
            () => DeviceCredentials.parse((text ?? '').trim(), 'A' * 43),
          ),
        ),
        _field(
          name: 'secret',
          label: 'Секрет устройства',
          controller: _secret,
          hint: '43 символа',
          obscure: !_showSecret,
          helper:
              'Не вводите пароль владельца. Секрет хранится только в '
              'памяти до выхода.',
          suffix: IconButton(
            onPressed: () => setState(() => _showSecret = !_showSecret),
            tooltip: _showSecret ? 'Скрыть секрет' : 'Показать секрет',
            icon: Icon(
              _showSecret
                  ? Icons.visibility_off_outlined
                  : Icons.visibility_outlined,
              size: 20,
            ),
          ),
          validator: (text) => _check(
            () => DeviceCredentials.parse('0' * 32, (text ?? '').trim()),
          ),
        ),
        FilledButton(
          key: const ValueKey('connect'),
          onPressed: _busy ? null : _submit,
          child: Text(_busy ? 'Проверяем соединение…' : 'Подключиться'),
        ),
      ],
    ),
  );

  Widget _field({
    required String name,
    required String label,
    required TextEditingController controller,
    required String hint,
    required FormFieldValidator<String> validator,
    int lines = 1,
    bool obscure = false,
    String? helper,
    Widget? suffix,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 18),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        Semantics(
          label: label,
          child: TextFormField(
            key: ValueKey(name),
            controller: controller,
            enabled: !_busy,
            maxLines: lines,
            obscureText: obscure,
            autocorrect: false,
            enableSuggestions: false,
            validator: validator,
            onFieldSubmitted: lines == 1 ? (_) => _submit() : null,
            style: const TextStyle(fontSize: 14),
            decoration: InputDecoration(
              hintText: hint,
              helperText: helper,
              helperMaxLines: 3,
              suffixIcon: suffix,
            ),
          ),
        ),
      ],
    ),
  );
}

class _DemoCard extends StatelessWidget {
  const _DemoCard({required this.onPressed});

  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: Color.alphaBlend(Brand.coral.withValues(alpha: .1), Colors.white),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const QaBadge(),
        const SizedBox(height: 10),
        const Text(
          'Вход на проверочный сервер с синтетическими данными. '
          'Рабочие файлы не используются.',
          style: TextStyle(height: 1.4),
        ),
        const SizedBox(height: 12),
        OutlinedButton(
          key: const ValueKey('demo'),
          onPressed: onPressed,
          child: const Text('Открыть демо'),
        ),
      ],
    ),
  );
}

class _BrandPanel extends StatelessWidget {
  const _BrandPanel();

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Brand.pine,
    child: ClipRect(
      child: Stack(
        children: [
          Positioned(
            right: -90,
            bottom: -90,
            child: PerimetrMark(
              size: 320,
              color: Colors.white.withValues(alpha: .05),
            ),
          ),
          const Positioned.fill(
            child: SingleChildScrollView(
              padding: EdgeInsets.all(36),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  PerimetrMark(size: 52),
                  SizedBox(height: 28),
                  Text(
                    'Периметр Облако',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 32,
                      height: 1.15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  SizedBox(height: 14),
                  Text(
                    'Файлы организации на её собственном сервере.',
                    style: TextStyle(
                      color: Brand.mint,
                      fontSize: 16,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
