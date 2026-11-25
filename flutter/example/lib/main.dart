import 'package:flutter/material.dart';
import 'package:pokechat/pokechat.dart';

void main() => runApp(const DemoApp());

class DemoApp extends StatelessWidget {
  const DemoApp({super.key});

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
      builder: (context, child) => PokeChatHost(
        store: PokeStore(dataDir: PokeStore.resolveDefaultDataDir()),
        routeNameProvider: () => '示例页',
        child: child!,
      ),
      home: const DemoHome(),
    );
  }
}

class DemoHome extends StatefulWidget {
  const DemoHome({super.key});

  @override
  State<DemoHome> createState() => _DemoHomeState();
}

class _DemoHomeState extends State<DemoHome> {
  bool _sync = true;
  bool _notify = false;
  int _count = 3;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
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
          Text('组件点选示例', style: Theme.of(context).textTheme.headlineSmall),
          const SizedBox(height: 8),
          Text(
            '点右下角 🎯（或 Ctrl+Shift+F），把鼠标移到下面任意一个控件上：'
            '出现虚线框后单击，就会弹出备注浮卡。',
            style: TextStyle(color: colors.onSurfaceVariant),
          ),
          const SizedBox(height: 24),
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
                  Text('反馈落到哪里', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 6),
                  Text(
                    'flutter/data/inbox/<id>.json；截图在 shots/；对话记录在 threads/。'
                    '运行 python flutter/watch.py 就能把新反馈打印给 AI。',
                    style: TextStyle(color: colors.onSurfaceVariant, height: 1.5),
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
