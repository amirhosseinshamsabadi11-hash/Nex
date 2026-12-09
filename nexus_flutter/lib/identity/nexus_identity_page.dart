import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../services/nexus_identity_service.dart';

class NexusIdentityPage extends StatefulWidget {
  const NexusIdentityPage({super.key});

  @override
  State<NexusIdentityPage> createState() => _NexusIdentityPageState();
}

class _NexusIdentityPageState extends State<NexusIdentityPage> {
  static const _workerUrl = String.fromEnvironment('NEXUS_SIGNALING_URL');
  NexusIdentityService? _service;
  Map<String, String>? _identity;
  Map<String, dynamic>? _status;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  bool get _configured => _workerUrl.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    if (_configured) {
      _service = NexusIdentityService(baseUrl: _workerUrl);
      _load();
    } else {
      _loading = false;
      _error = 'Worker URL is not configured. Run with --dart-define=NEXUS_SIGNALING_URL=https://YOUR-WORKER.workers.dev';
    }
  }

  Future<void> _load() async {
    if (!_configured || _service == null) return;
    setState(() { _loading = true; _error = null; });
    try {
      final identity = await _service!.loadIdentity();
      Map<String, dynamic>? status;
      if (identity != null) {
        status = await _service!.getIdentityStatus();
      }
      if (!mounted) return;
      setState(() {
        _identity = identity;
        _status = status;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() { _loading = false; _error = e.toString(); });
    }
  }

  Future<void> _create() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Create Nexus identity'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 40,
          decoration: const InputDecoration(labelText: 'Display name'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || name.trim().isEmpty || !mounted) return;

    setState(() { _busy = true; _error = null; });
    try {
      await _service!.createIdentity(name);
      await _load();
    } catch (e) {
      if (mounted) setState(() { _busy = false; _error = e.toString(); });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _revoke() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Revoke this identity?'),
        content: const Text(
          'This permanently disables this Nexus identity on the server. '
          'The profile link will no longer identify this account. You can create a new identity afterward.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Revoke identity'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    setState(() { _busy = true; _error = null; });
    try {
      await _service!.revokeIdentity();
      if (!mounted) return;
      setState(() { _identity = null; _status = null; });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copyLink() async {
    final link = _identity?['profileLink'];
    if (link == null) return;
    await Clipboard.setData(ClipboardData(text: link));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Profile link copied')),
      );
    }
  }

  Future<void> _shareLink() async {
    final link = _identity?['profileLink'];
    if (link == null) return;
    await Share.share(link, subject: 'My Nexus profile');
  }

  @override
  void dispose() {
    _service?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final identity = _identity;
    final online = _status?['online'] == true ||
        ((_status?['onlineDevices'] is num) && (_status!['onlineDevices'] as num) > 0);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Nexus identity'),
        actions: [
          IconButton(
            tooltip: 'Refresh status',
            onPressed: _loading || _busy || !_configured ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(20),
              children: [
                if (_error != null)
                  Card(
                    color: Theme.of(context).colorScheme.errorContainer,
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: SelectableText(_error!),
                    ),
                  ),
                if (!_configured)
                  const Text('Configure the Worker URL before creating or loading an identity.')
                else if (identity == null) ...[
                  const Icon(Icons.fingerprint, size: 76),
                  const SizedBox(height: 16),
                  const Text(
                    'Your Nexus identity is not created on this device.',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 20),
                  FilledButton.icon(
                    onPressed: _busy ? null : _create,
                    icon: const Icon(Icons.add),
                    label: const Text('Create identity'),
                  ),
                ] else ...[
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const CircleAvatar(child: Icon(Icons.person)),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  identity['displayName'] ?? 'Nexus User',
                                  style: Theme.of(context).textTheme.titleLarge,
                                ),
                              ),
                              Icon(
                                online ? Icons.circle : Icons.circle_outlined,
                                color: online ? Colors.green : Colors.grey,
                                size: 13,
                              ),
                              const SizedBox(width: 6),
                              Text(online ? 'Online' : 'Offline'),
                            ],
                          ),
                          const Divider(height: 28),
                          const Text('Identity ID'),
                          const SizedBox(height: 5),
                          SelectableText(identity['id'] ?? ''),
                          const SizedBox(height: 18),
                          const Text('Permanent profile link'),
                          const SizedBox(height: 5),
                          SelectableText(identity['profileLink'] ?? ''),
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 8,
                            children: [
                              OutlinedButton.icon(
                                onPressed: _copyLink,
                                icon: const Icon(Icons.copy),
                                label: const Text('Copy'),
                              ),
                              OutlinedButton.icon(
                                onPressed: _shareLink,
                                icon: const Icon(Icons.share),
                                label: const Text('Share'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _revoke,
                    icon: const Icon(Icons.delete_outline, color: Colors.red),
                    label: const Text('Revoke identity', style: TextStyle(color: Colors.red)),
                  ),
                ],
                if (_busy) const Padding(
                  padding: EdgeInsets.all(18),
                  child: Center(child: CircularProgressIndicator()),
                ),
              ],
            ),
    );
  }
}
