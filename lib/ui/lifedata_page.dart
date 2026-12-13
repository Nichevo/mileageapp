import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app.dart';
import '../settings.dart';
import '../sync/dropbox_client.dart';
import '../sync/lifedata_sync.dart';
import 'format.dart';

/// More > LifeData sync: trips written to a Dropbox folder for LifeData.
class LifeDataPage extends StatefulWidget {
  const LifeDataPage({super.key});
  @override
  State<LifeDataPage> createState() => _LifeDataPageState();
}

class _LifeDataPageState extends State<LifeDataPage> {
  bool _busy = false;
  String? _message;

  Settings get _s => AppScope.of(context).settings;

  Future<void> _openUrl(String url) async {
    try {
      await const MethodChannel('mileagelog/trips').invokeMethod('openUrl', {'url': url});
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: url));
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Link copied. Open it in your browser.')));
    }
  }

  Future<String?> _ask({required String title, required String intro, String initial = '', String label = ''}) async {
    final ctl = TextEditingController(text: initial);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(intro),
            const SizedBox(height: 12),
            TextField(controller: ctl, autofocus: true, decoration: InputDecoration(labelText: label, border: const OutlineInputBorder())),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('OK')),
        ],
      ),
    );
    return ok == true ? ctl.text.trim() : null;
  }

  Future<void> _editKey() async {
    final k = await _ask(
      title: 'Dropbox app key',
      label: 'App key',
      initial: _s.dropboxAppKey ?? '',
      intro: 'MileageLog writes to Dropbox through a Dropbox app of your own. One-off setup, on a computer is easiest:\n'
          '1. Go to dropbox.com/developers/apps and choose Create app.\n'
          '2. Pick Scoped access, then Full Dropbox, and give it any unused name (for example "MileageLog sync <your initials>").\n'
          '3. On its Permissions tab tick files.content.write and press Submit.\n'
          '4. Copy the App key from its Settings tab and paste it here.\n\n'
          'No app secret is needed. The key is kept on this phone only.',
    );
    if (k == null) return;
    if (k != _s.dropboxAppKey) {
      await _s.setDropboxAppKey(k);
      await _s.setDropboxTokens();
      await _s.setDropboxAccount(null);
    }
    setState(() {});
  }

  Future<void> _connect() async {
    if (_s.dropboxAppKey == null) {
      await _editKey();
      if (_s.dropboxAppKey == null || !mounted) return;
    }
    final pkce = Pkce.generate();
    await _s.setDropboxVerifier(pkce.verifier);
    await _openUrl(dropboxAuthorizeUrl(_s.dropboxAppKey!, pkce.challenge).toString());
    if (!mounted) return;
    final code = await _ask(
      title: 'Paste the Dropbox code',
      label: 'Code',
      intro: 'Dropbox opened in your browser. Sign in, press Allow, then copy the code it shows and paste it here.',
    );
    if (code == null || code.isEmpty || !mounted) return;
    await _run(() async {
      final c = DropboxClient(_s.dropboxAppKey!);
      final t = await c.finishSignIn(code, _s.dropboxVerifier ?? pkce.verifier);
      await _s.setDropboxTokens(access: t.accessToken, expires: t.expiresAt, refresh: t.refreshToken);
      await _s.setDropboxVerifier(null);
      String? name;
      try {
        name = await (LifeDataSync.client(_s)!).accountName();
      } catch (_) {}
      await _s.setDropboxAccount(name ?? 'Dropbox');
      await _s.setLifeDataEnabled(true);
      return 'Connected. Sending your trips…';
    });
    if (_s.dropboxRefreshToken != null) await _syncNow();
  }

  Future<void> _disconnect() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Disconnect Dropbox?'),
        content: const Text('Trips stop going to LifeData. Files already in Dropbox stay there.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Disconnect')),
        ],
      ),
    );
    if (ok != true) return;
    await LifeDataSync.client(_s)?.revoke();
    await _s.setDropboxTokens();
    await _s.setDropboxAccount(null);
    await _s.setLifeDataEnabled(false);
    setState(() => _message = null);
  }

  Future<void> _editFolder() async {
    final f = await _ask(
      title: 'Dropbox folder',
      label: 'Folder',
      initial: _s.lifeDataFolder,
      intro: 'Where the trip files go, from the top of your Dropbox. LifeData reads the same folder. '
          'Changing it sends every trip again to the new folder.',
    );
    if (f == null || f.isEmpty || f == _s.lifeDataFolder) return;
    await _s.setLifeDataFolder(f.startsWith('/') ? f : '/$f');
    await LifeDataSync.resendAll(_s);
    setState(() {});
  }

  Future<void> _run(Future<String> Function() job) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final m = await job();
      if (mounted) setState(() => _message = m);
    } catch (e) {
      if (mounted) setState(() => _message = e.toString().replaceFirst('Bad state: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _syncNow() async {
    final scope = AppScope.of(context);
    await _run(() async => (await LifeDataSync.syncNow(scope.repo, scope.settings)).toString());
  }

  Future<void> _resend() async {
    await LifeDataSync.resendAll(_s);
    await _syncNow();
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    final t = Theme.of(context).textTheme;
    final connected = s.dropboxAppKey != null && s.dropboxRefreshToken != null;
    final last = s.lifeDataLastSync, err = s.lifeDataLastError;
    return Scaffold(
      appBar: AppBar(title: const Text('LifeData sync')),
      body: ListView(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(
              'Each finished trip is written to a Dropbox folder for the LifeData app: when and where it started and ended, '
              'named places, stops, distance and driving stats, and the GPS route. Edits, merges and deletions are sent too. '
              'Trips go once MileageLog has saved them, which happens when you next open the app after a drive.',
              style: t.bodyMedium,
            ),
          ),
          ListTile(
            leading: const Icon(Icons.key_outlined),
            title: const Text('Dropbox app key'),
            subtitle: Text(s.dropboxAppKey == null ? 'Not set. Tap for how to get one' : 'Set'),
            onTap: _editKey,
          ),
          ListTile(
            leading: Icon(connected ? Icons.cloud_done_outlined : Icons.cloud_off_outlined),
            title: Text(connected ? 'Connected to Dropbox' : 'Not connected'),
            subtitle: connected ? Text(s.dropboxAccount ?? '') : null,
            trailing: connected
                ? TextButton(onPressed: _busy ? null : _disconnect, child: const Text('Disconnect'))
                : FilledButton(onPressed: _busy ? null : _connect, child: const Text('Connect')),
          ),
          ListTile(
            leading: const Icon(Icons.folder_outlined),
            title: const Text('Folder'),
            subtitle: Text(s.lifeDataFolder),
            onTap: _editFolder,
          ),
          SwitchListTile(
            secondary: const Icon(Icons.sync),
            title: const Text('Send trips automatically'),
            subtitle: const Text('After each trip is saved, and when the app opens'),
            value: s.lifeDataEnabled,
            onChanged: connected
                ? (v) async {
                    final repo = AppScope.of(context).repo;
                    await s.setLifeDataEnabled(v);
                    setState(() {});
                    if (v) LifeDataSync.schedule(repo, s, delay: const Duration(seconds: 1));
                  }
                : null,
          ),
          SwitchListTile(
            secondary: const Icon(Icons.route_outlined),
            title: const Text('Include the GPS route'),
            subtitle: const Text('Off sends only the start, end and stops of each trip'),
            value: s.lifeDataTrack,
            onChanged: (v) async {
              await s.setLifeDataTrack(v);
              setState(() {});
            },
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.cloud_upload_outlined),
            title: const Text('Sync now'),
            subtitle: Text([
              if (last != null) 'Last sync ${fmtDate(last)} ${TimeOfDay.fromDateTime(last).format(context)}' else 'Not synced yet',
              if (err != null) 'Last problem: $err',
            ].join('\n')),
            enabled: connected && !_busy,
            onTap: _syncNow,
            trailing: _busy ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2)) : null,
          ),
          ListTile(
            leading: const Icon(Icons.restart_alt),
            title: const Text('Send all trips again'),
            subtitle: const Text('Rewrites every trip file, for example after LifeData lost its copy'),
            enabled: connected && !_busy,
            onTap: _resend,
          ),
          if (_message != null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(_message!, style: t.bodyLarge),
            ),
        ],
      ),
    );
  }
}
