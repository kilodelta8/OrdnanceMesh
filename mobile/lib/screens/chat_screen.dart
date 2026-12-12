/// @file chat_screen.dart
/// @brief Unified mesh chat ([MT], [MC], [APP]) with canned quick-reply chips.
/// @details History comes from SQLite via [AppController], so the screen is
///          populated instantly after a restart and doesn't care which
///          transport delivered a line.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'package:material_ui/material_ui.dart';

import '../services/app_controller.dart';

/// @brief Chat tab.
class ChatScreen extends StatefulWidget {
  /// @param app Shared controller.
  const ChatScreen({super.key, required this.app});

  /// Shared controller.
  final AppController app;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _msgCtrl = TextEditingController();
  String _filter = 'ALL';

  @override
  void dispose() {
    _msgCtrl.dispose();
    super.dispose();
  }

  Future<void> _send([String? quick]) async {
    final text = (quick ?? _msgCtrl.text).trim();
    if (text.isEmpty) return;
    if (quick == null) _msgCtrl.clear();
    await widget.app.sendChat(text);
  }

  Color _netColor(String net) => switch (net) {
        'MT' => Colors.greenAccent,
        'MC' => Colors.orangeAccent,
        _ => Colors.lightBlueAccent,
      };

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final msgs = app.messages.where((m) => _filter == 'ALL' || m.net == _filter).toList();
    return Column(children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(children: [
          for (final f in const ['ALL', 'MT', 'MC', 'APP'])
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: ChoiceChip(label: Text(f), selected: _filter == f, onSelected: (_) => setState(() => _filter = f)),
            ),
          const Spacer(),
          if (app.pendingCount > 0)
            Chip(avatar: const Icon(Icons.schedule, size: 16), label: Text('${app.pendingCount} queued')),
        ]),
      ),
      Expanded(
        child: msgs.isEmpty
            ? const Center(child: Text('No traffic yet. Connect a link and say something.'))
            : ListView.builder(
                reverse: true,
                itemCount: msgs.length,
                itemBuilder: (_, i) {
                  final m = msgs[i];
                  return ListTile(
                    dense: true,
                    leading: Text('[${m.net}]', style: TextStyle(color: _netColor(m.net), fontWeight: FontWeight.bold)),
                    title: Text(m.text),
                    subtitle: Text('${m.sender} · ${m.ts.length >= 19 ? m.ts.substring(11, 19) : m.ts}Z'),
                  );
                },
              ),
      ),
      SizedBox(
        height: 52,
        child: ListView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          children: [
            for (final c in app.settings.quickReplies)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                // Big hit targets: operators are usually wearing gloves.
                child: ActionChip(
                  label: Text(c, style: const TextStyle(fontSize: 16)),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  onPressed: () => _send(c),
                ),
              ),
          ],
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
        child: Row(children: [
          Expanded(
            child: TextField(
              controller: _msgCtrl,
              maxLength: 200, // Meshtastic payloads cap near 228 bytes; stay safely under.
              decoration: const InputDecoration(hintText: 'Message', counterText: '', border: OutlineInputBorder()),
              onSubmitted: (_) => _send(),
            ),
          ),
          const SizedBox(width: 8),
          IconButton.filled(iconSize: 30, onPressed: _send, icon: const Icon(Icons.send)),
        ]),
      ),
    ]);
  }
}
