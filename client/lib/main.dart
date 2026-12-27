import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'brand.dart';
import 'connect_screen.dart';
import 'core.dart';
import 'drive_screen.dart';
import 'files_bridge.dart';

const profileVariable = 'PERIMETR_QA_PROFILE';

typedef ClientFactory = CloudClient Function(CloudProfile, DeviceCredentials);

void main() => runApp(const PerimetrApp());

CloudClient _createClient(
  CloudProfile profile,
  DeviceCredentials credentials,
) => DavClient(profile, credentials);

String? _readEnvironment(String name) => Platform.environment[name];

class _Session {
  const _Session(this.client, this.listing, this.org, this.isQa);

  final CloudClient client;
  final CloudListing listing;
  final String org;
  final bool isQa;
}

class PerimetrApp extends StatefulWidget {
  const PerimetrApp({
    super.key,
    this.files = const NativeFilesBridge(),
    this.clientFactory = _createClient,
    this.readEnv = _readEnvironment,
    this.readPair = readPairFromPipe,
  });

  final FilesBridge files;
  final ClientFactory clientFactory;
  final String? Function(String name) readEnv;

  /// Вызывается только по нажатию кнопки демо и при заданном QA-профиле.
  final Future<String> Function() readPair;

  @override
  State<PerimetrApp> createState() => _PerimetrAppState();
}

class _PerimetrAppState extends State<PerimetrApp> {
  final _navigator = GlobalKey<NavigatorState>();
  late final bool _hasDemo;
  _Session? _session;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _hasDemo = widget.readEnv(profileVariable)?.isNotEmpty ?? false;
  }

  @override
  void dispose() {
    _session?.client.close();
    super.dispose();
  }

  Future<void> _connect(
    CloudProfile profile,
    DeviceCredentials credentials, {
    bool demo = false,
  }) async {
    final client = widget.clientFactory(profile, credentials);
    try {
      late final CloudListing listing;
      try {
        listing = await client.list(const []);
      } on CloudException catch (error) {
        // Retry only the read-only initial listing, never a failed trust check.
        if (error.kind != CloudErrorKind.network) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 850));
        if (!mounted) { client.close(); return; }
        listing = await client.list(const []);
      }
      if (!mounted) {
        client.close();
        return;
      }
      setState(() {
        _notice = null;
        // Данные демо-профиля, включая организацию, на экран не выводятся.
        _session = _Session(
          client,
          listing,
          demo ? 'Проверочный контур' : profile.org,
          demo || profile.isLoopback,
        );
      });
    } catch (_) {
      client.close();
      rethrow;
    }
  }

  Future<void> _connectDemo() async {
    // Сначала профиль: при ошибке в нём канал остаётся непрочитанным.
    final profile = CloudProfile.parse(widget.readEnv(profileVariable) ?? '');
    final credentials = readLaunch(await widget.readPair(),profile);
    if (!mounted) return;
    await _connect(profile, credentials, demo: true);
  }

  void _endSession([String? notice]) {
    final session = _session;
    if (session == null) return;
    session.client.close();
    _navigator.currentState?.popUntil((route) => route.isFirst);
    setState(() {
      _session = null;
      _notice = notice;
    });
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    return MaterialApp(
      title: 'Периметр Облако',
      debugShowCheckedModeBanner: false,
      navigatorKey: _navigator,
      theme: Brand.theme(),
      home: session == null
          ? ConnectScreen(
              notice: _notice,
              onConnect: _connect,
              onDemo: _hasDemo ? _connectDemo : null,
            )
          : DriveScreen(
              key: ObjectKey(session),
              client: session.client,
              files: widget.files,
              initial: session.listing,
              org: session.org,
              isQa: session.isQa,
              onLogout: _endSession,
              onRevoked: () => _endSession(
                'Доступ этого устройства отозван. Сеанс завершён. '
                'Обратитесь к администратору.',
              ),
            ),
    );
  }
}