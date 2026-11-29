import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pokechat/pokechat.dart';

void main() => runApp(const DemoApp());

/// 控制面端口：默认 8123；可用环境变量 `POKECHAT_PORT` 覆盖。
/// （同一台机器可能已有别的 PokeChat 实例占着 8123，例如其它项目的 devtools/pokechat）
int _resolveBackendPort() {
  final raw = Platform.environment['POKECHAT_PORT'];
  return int.tryParse((raw ?? '').trim()) ?? 8123;
}

class DemoApp extends StatefulWidget {
  const DemoApp({super.key});

  @override
  State<DemoApp> createState() => _DemoAppState();
}

class _DemoAppState extends State<DemoApp> {
  late final PokeStore _store;
  late final int _backendPort = _resolveBackendPort();
  PokeWindowsWebViewPort? _webViewPort;
  String _uiSource = '初始化中…';
  bool _online = false;
  bool _connecting = true;

  /// 控制面提供的「宿主专用页」：不自动 init，等宿主注入 attachHost；
  /// 有它就能把**原版 pokechat.js UI** 直接装进 WebView。
  String get _embedUrl => 'http://127.0.0.1:$_backendPort/embed.html';

  /// 仅 Windows WebView 容器形态；其他平台（移动端/macOS）尚未接 WebView 后端，
  /// 保持 Flutter 原生内容（PokeChat 浮窗不挂载）。
  bool get _useWebViewUi =>
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.windows &&
      PokeOverlay.defaultEnabled;

  @override
  void initState() {
    super.initState();
    _store = PokeStore(dataDir: PokeStore.resolveDefaultDataDir());
    if (_useWebViewUi) {
      _prepareWebUi();
    } else {
      _connecting = false;
      _uiSource = '未启用（仅 Windows debug 构建 + PokeOverlay.defaultEnabled 时加载原版 UI）';
    }
  }

  /// 加载控制面提供的原版 `pokechat.js` UI（surface 模式）。
  ///
  /// 连不上控制面时**不再退回手写 PoC UI**：只显示提示，等用户起好控制面后
  /// 点「重新连接」再加载原版 UI（保证 UI 始终只有 JS 这一份）。
  Future<void> _prepareWebUi() async {
    if (mounted) {
      setState(() {
        _connecting = true;
        _uiSource = '正在连接控制面…';
      });
    }
    final online = await _daemonOnline();
    if (!mounted) return;
    setState(() {
      _connecting = false;
      _online = online;
      if (online) {
        _webViewPort = PokeWindowsWebViewPort(
          page: PokeUrlPage(Uri.parse(_embedUrl)),
        );
        _uiSource = '原版 pokechat.js（$_embedUrl，surface 模式）';
      } else {
        _webViewPort = null;
        _uiSource =
            '未连接控制面：先在仓库根目录运行 python pokechat.py up --port $_backendPort，再点「重新连接」';
      }
    });
  }

  Future<bool> _daemonOnline() async {
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 500);
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$_backendPort/api/feedback/health'),
      );
      final response = await request.close().timeout(const Duration(seconds: 2));
      await response.drain<void>();
      client.close(force: true);
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'pokechat demo',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorSchemeSeed: const Color(0xFF0A84FF),
        scaffoldBackgroundColor: const Color(0xFF111114),
      ),
      builder: (context, child) {
        final content = child!;
        final port = _webViewPort;
        // 离线/未启用：不挂任何 PokeChat 宿主 UI，避免出现第二套“手写 UI”。
        if (port == null) return content;
        return PokeOverlay.shared(
          port: port,
          store: _store,
          routeNameProvider: () => '示例页',
          child: content,
        );
      },
      home: DemoHome(
        uiSource: _uiSource,
        backendPort: _backendPort,
        connecting: _connecting,
        online: _online,
        onRetry: _useWebViewUi ? _prepareWebUi : null,
      ),
    );
  }
}

class DemoHome extends StatefulWidget {
  const DemoHome({
    super.key,
    required this.uiSource,
    required this.backendPort,
    required this.connecting,
    required this.online,
    this.onRetry,
  });

  final String uiSource;
  final int backendPort;
  final bool connecting;
  final bool online;
  final Future<void> Function()? onRetry;

  @override
  State<DemoHome> createState() => _DemoHomeState();
}

class _DemoHomeState extends State<DemoHome> {
  bool _sync = true;
  bool _notify = false;
  int _count = 3;

  Widget _connectionBanner(ThemeData theme) {
    final colors = theme.colorScheme;
    if (widget.connecting) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const LinearProgressIndicator(),
            const SizedBox(height: 8),
            Text(
              '正在连接控制面…',
              style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
            ),
          ],
        ),
      );
    }
    if (widget.onRetry == null || widget.online) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Card(
        color: colors.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.wifi_off, color: colors.onErrorContainer),
                  const SizedBox(width: 8),
                  Text(
                    '未连接控制面',
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: colors.onErrorContainer,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '在仓库根目录运行（也可用 POKECHAT_PORT 换端口）：',
                style: TextStyle(color: colors.onErrorContainer),
              ),
              const SizedBox(height: 4),
              SelectableText(
                'python pokechat.py up --port ${widget.backendPort}',
                style: TextStyle(
                  color: colors.onErrorContainer,
                  fontFamily: 'monospace',
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.icon(
                  onPressed: widget.onRetry,
                  icon: const Icon(Icons.refresh),
                  label: const Text('重新连接'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('pokechat demo'),
        actions: [
          IconButton(
            tooltip: '新增一项',
            onPressed: () => setState(() => _count++),
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text('组件点选示例', style: theme.textTheme.headlineSmall),
          const SizedBox(height: 8),
          Text(
            '右下角是 WebView 里的 JS 浮钮（UI 只有 JS 这一份）：'
            '点 🎯 进入原生拾取，点上面的控件；选中后 JS 弹备注卡，'
            '发送会把反馈写进本地收件箱。也可以按 Ctrl+Shift+F 直接进入拾取。',
            style: TextStyle(color: colors.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          Text(
            '当前 WebView UI：${widget.uiSource}',
            style: TextStyle(
              color: colors.primary,
              fontSize: 12,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 16),
          _connectionBanner(theme),
          Card(
            child: Column(
              children: [
                SwitchListTile(
                  title: const Text('同步草稿'),
                  subtitle: const Text('在移动端和电脑端之间双向同步'),
                  value: _sync,
                  onChanged: (value) => setState(() => _sync = value),
                ),
                SwitchListTile(
                  title: const Text('消息通知'),
                  subtitle: const Text('收到新消息时弹通知'),
                  value: _notify,
                  onChanged: (value) => setState(() => _notify = value),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            children: [
              FilledButton(
                onPressed: () => setState(() => _count++),
                child: Text('保存 $_count'),
              ),
              OutlinedButton(
                onPressed: () => setState(() => _count = 0),
                child: const Text('重置'),
              ),
              TextButton(onPressed: () {}, child: const Text('了解更多')),
            ],
          ),
          const SizedBox(height: 24),
          Card(
            child: ListTile(
              leading: const CircleAvatar(child: Text(' A ')),
              title: const Text('这条行的字号可能偏小'),
              subtitle: const Text('点我试试：备注会带上组件链与行文案'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () {},
            ),
          ),
          const SizedBox(height: 8),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '反馈落到哪里',
                    style: theme.textTheme.titleMedium,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'PokeStore.resolveDefaultDataDir()：显式参数 > POKECHAT_DIR > '
                    '向上找 .pokechat.json 的 dataDir > 旧/本仓库标记 > <cwd>/.pokechat；'
                    'flutter/watch.py 同样优先读 .pokechat.json，也可以用 --dir 指定。'
                    '说明：WebView UI 是**原版 pokechat.js**（由 python pokechat.py up '
                    '提供 /embed.html，surface 模式）；连不上控制面时只显示提示，'
                    '不会再退回手写 PoC UI。',
                    style: TextStyle(
                      color: colors.onSurfaceVariant,
                      height: 1.5,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
